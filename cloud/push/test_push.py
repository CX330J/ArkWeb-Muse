import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import hmac
import io
import json
import os
from pathlib import Path
import secrets
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from huawei import HuaweiPush, NotificationBodyTooLarge, PushFailure
from index import PushApi, TITLE_ONLY, console_handler
from storage import PushStore, REPLY_TTL, LOCAL_RECEIPT_GRACE

ACCOUNT_A = "account-a"
ACCOUNT_B = "account-b"
INSTALL_A = "a" * 32
INSTALL_B = "b" * 32
SESSION_URL = "https://muse.ai/chat/side-123"
SECRET = b"test-only-account-event-secret-123456"
NOW = 1_790_000_000


class FakeHuawei:
    category = "FIXTURE_CATEGORY"

    def __init__(self):
        self.calls = []
        self.failure = None

    def send(self, token, binding, delivery, body, **options):
        self.calls.append((token, binding, delivery, body, options))
        if self.failure is not None:
            raise self.failure


class PushTests(unittest.TestCase):
    def setUp(self):
        dsn = os.environ.get("MUSE_PUSH_TEST_DATABASE_URL")
        if dsn:
            # Each test uses a generated schema in the isolated fixture database.
            import psycopg
            from psycopg import sql
            from psycopg.conninfo import make_conninfo
            schema = "push_fixture_" + secrets.token_hex(8)
            with psycopg.connect(dsn) as connection:
                connection.execute(sql.SQL("CREATE SCHEMA {}").format(sql.Identifier(schema)))

            def drop_schema():
                with psycopg.connect(dsn) as connection:
                    connection.execute(sql.SQL("DROP SCHEMA {} CASCADE").format(sql.Identifier(schema)))

            self.addCleanup(drop_schema)
            self.store = PushStore(make_conninfo(dsn, options="-c search_path=" + schema), bytes(32))
        else:
            fixture = TemporaryDirectory()
            self.addCleanup(fixture.cleanup)
            self.store = PushStore(str(Path(fixture.name) / "push.db"), bytes(32), sqlite_fixture=True)
        self.store.initialize()
        self.push = FakeHuawei()
        self.now = NOW
        self.api = PushApi(self.store, self.push, account_event_secret=SECRET, clock=lambda: self.now)

    def call(self, method, path, credential="", data=None, signed=False):
        body = json.dumps(data or {}, separators=(",", ":"), ensure_ascii=False)
        headers = {"Authorization": "Bearer " + credential} if credential else {}
        if signed:
            now = str(self.now)
            headers["X-Muse-Event-Time"] = now
            headers["X-Muse-Event-Signature"] = hmac.new(
                SECRET, now.encode() + b"." + body.encode(), hashlib.sha256
            ).hexdigest()
        response = self.api.handle({"httpMethod": method, "path": path, "body": body, "headers": headers})
        return response["statusCode"], json.loads(response["body"])

    def claim(self, account, installation, scope="account"):
        code = self.store.issue_pairing(account, scope, self.now)
        status, grant = self.call("POST", "/v1/push-pairings/claim",
                                  data={"code": code, "installationId": installation})
        self.assertEqual(status, 201)
        return "/v1/push-bindings/" + installation, grant["credential"], grant["pushProfileId"]

    def enable(self, path, credential, token="T" * 108, preview=False):
        return self.call("PUT", path, credential, {"enabled": True, "token": token, "previewEnabled": preview})

    def activate(self, account, installation, *, scope="account", preview=False, token="T" * 108):
        path, credential, binding = self.claim(account, installation, scope)
        self.assertEqual(self.enable(path, credential, token, preview)[1]["state"], "testing")
        self.assertEqual(self.call("POST", path + "/test", credential)[0], 202)
        link = self.open_path(self.push.calls[-1][2])
        _, verified = self.call("POST", link, credential)
        self.assertTrue(verified["test"])
        self.assertEqual(verified["state"], "active")
        self.assertEqual(verified["replyEnabled"], scope == "account")
        return path, credential, binding

    @staticmethod
    def open_path(delivery):
        return "/v1/push-links/" + delivery + "/open"

    def event(self, account=ACCOUNT_A, reply="reply-1", preview="实际的回复 🙂", **overrides):
        data = {"type": "reply.completed", "accountId": account, "conversationId": "side-123",
                "replyId": reply, "url": SESSION_URL, "preview": preview, "finishedAt": self.now}
        data.update(overrides)
        return self.call("POST", "/v1/muse-events", data=data, signed=True)

    def dispatch_ready(self, advance=LOCAL_RECEIPT_GRACE):
        self.now += advance
        self.api.send_jobs(self.store.due(self.now))

    def test_pairing_is_single_use_and_expiry_is_enforced(self):
        grant = self.store.issue_pairing(ACCOUNT_A, "test", self.now)

        def claim_again(installation):
            return self.call("POST", "/v1/push-pairings/claim",
                             data={"code": grant, "installationId": installation})[0]

        with ThreadPoolExecutor(max_workers=2) as executor:
            self.assertCountEqual(executor.map(claim_again, [INSTALL_A, INSTALL_B]), [201, 403])
        grant = self.store.issue_pairing(ACCOUNT_A, "test", self.now)
        self.now += 601
        self.assertEqual(claim_again(INSTALL_A), 403)

    def test_authorized_pairing_and_reply_verify_timestamp_signature(self):
        self.assertEqual(self.call("POST", "/v1/authorized-pairings", data={"accountId": ACCOUNT_A})[0], 401)
        status, body = self.call("POST", "/v1/authorized-pairings", data={"accountId": ACCOUNT_A}, signed=True)
        self.assertEqual(status, 201)
        self.assertEqual(len(body["code"]), 32)
        self.assertEqual(self.event(finishedAt=self.now - REPLY_TTL - 1)[0], 400)
        self.assertEqual(self.event(url="https://muse.ai@example.com/chat/1")[0], 400)
        self.assertEqual(self.event(type="reply.delta")[0], 400)
        self.assertEqual(self.call("POST", "/v1/muse-events", data={"accountId": ACCOUNT_A})[0], 401)
        invalid = self.api.handle({"httpMethod": "POST", "path": "/v1/muse-events", "body": "{}",
                                   "headers": {"x-muse-event-time": str(self.now),
                                               "x-muse-event-signature": "不是签名"}})
        self.assertEqual(invalid["statusCode"], 401)

    def test_private_test_activation_precedes_account_replies(self):
        path, credential, _ = self.claim(ACCOUNT_A, INSTALL_A)
        self.enable(path, credential)
        self.assertEqual(self.event()[1]["queued"], 0)
        self.assertEqual(self.call("POST", path + "/test", credential)[0], 202)
        self.assertEqual(self.call("POST", path + "/test", credential)[0], 409)
        status, opened = self.call("POST", self.open_path(self.push.calls[-1][2]), credential)
        self.assertEqual((status, opened["replyEnabled"]), (200, True))
        self.assertEqual(self.event()[1]["queued"], 1)

    def test_console_scope_can_test_but_does_not_claim_account_replies(self):
        _, _, binding = self.activate(ACCOUNT_A, INSTALL_A, scope="test")
        self.assertTrue(self.push.calls[-1][-1]["test"])
        self.assertEqual(self.push.calls[-1][1], binding)
        self.assertEqual(self.event()[1]["queued"], 0)

    def test_account_installation_and_click_links_are_isolated(self):
        _, first, first_id = self.activate(ACCOUNT_A, INSTALL_A, preview=True)
        _, second, second_id = self.activate(ACCOUNT_A, INSTALL_B)
        _, other, other_id = self.activate(ACCOUNT_B, INSTALL_A, preview=True)
        self.push.calls.clear()
        original = "回复原文\n保留 空格 👩‍💻"
        self.assertEqual(self.event(preview=original)[1]["queued"], 2)
        self.dispatch_ready()
        sends = {call[1]: call for call in self.push.calls}
        self.assertEqual(set(sends), {first_id, second_id})
        self.assertEqual(sends[first_id][3], original)
        self.assertEqual(sends[second_id][3], TITLE_ONLY)
        link = self.open_path(sends[first_id][2])
        self.assertEqual(self.call("POST", link, second)[0], 404)
        self.assertEqual(self.call("POST", link, other)[0], 404)
        self.assertEqual(self.call("GET", "/v1/push-bindings/" + INSTALL_B, first)[0], 404)
        _, opened = self.call("POST", link, first)
        self.assertEqual(opened["url"], SESSION_URL)
        self.assertEqual(opened["sessionId"], "side-123")
        self.assertEqual(self.event(account=ACCOUNT_B)[1]["queued"], 1)
        self.dispatch_ready()
        self.assertEqual(self.push.calls[-1][1], other_id)

    def test_duplicate_completion_uses_one_binding_and_one_job_per_installation(self):
        path, credential, binding = self.activate(ACCOUNT_A, INSTALL_A)
        code = self.store.issue_pairing(ACCOUNT_A, "account", self.now)
        self.assertEqual(self.call("POST", "/v1/push-pairings/claim",
                                  data={"code": code, "installationId": INSTALL_A})[0], 403)
        with ThreadPoolExecutor(max_workers=4) as executor:
            completed = list(executor.map(lambda _: self.event()[1]["queued"], range(6)))
        self.assertEqual(sum(completed), 1)
        self.dispatch_ready()
        self.assertEqual(sum(not call[-1]["test"] for call in self.push.calls), 1)
        self.assertEqual(self.push.calls[-1][1], binding)
        self.assertEqual(self.call("GET", path, credential)[1]["state"], "active")

    def test_revocation_blocks_stale_authority_and_rotation_reuses_installation_identity(self):
        path, credential, original = self.activate(ACCOUNT_A, INSTALL_A)
        self.event()
        self.dispatch_ready()
        delivery = self.push.calls[-1][2]
        stale = self.store.authenticate(credential)
        self.assertEqual(self.call("DELETE", path, credential)[1]["state"], "off")
        self.assertEqual(self.enable(path, credential)[0], 401)
        self.assertIsNone(self.store.set_binding(stale, "X" * 100, True, True))
        self.assertIsNone(self.store.open_delivery(stale, delivery, self.now))
        self.assertEqual(self.event(reply="future")[1]["queued"], 0)
        _, replacement, binding = self.claim(ACCOUNT_A, INSTALL_A)
        self.assertEqual(binding, original)
        self.assertNotEqual(replacement, credential)
        self.assertEqual(self.call("POST", self.open_path(delivery), replacement)[0], 404)

    def test_disable_wins_when_a_delivery_is_in_flight(self):
        path, credential, _ = self.activate(ACCOUNT_A, INSTALL_A, preview=True)
        began, released = threading.Event(), threading.Event()
        original_send = self.push.send

        def blocked_send(*args, **options):
            began.set()
            self.assertTrue(released.wait(5))
            original_send(*args, **options)

        with patch.object(self.push, "send", side_effect=blocked_send), ThreadPoolExecutor() as pool:
            self.assertEqual(self.event()[1]["queued"], 1)
            delivery = pool.submit(self.dispatch_ready)
            try:
                self.assertTrue(began.wait(5))
                self.assertEqual(self.call("PUT", path, credential, {"enabled": False})[0], 200)
            finally:
                released.set()
            delivery.result()
        self.assertEqual(self.call("POST", self.open_path(self.push.calls[-1][2]), credential)[0], 404)
        self.assertEqual(self.store.due(self.now + 60), [])

    def test_retry_keeps_delivery_id_and_clears_preview_on_opt_out(self):
        path, credential, _ = self.activate(ACCOUNT_A, INSTALL_A, preview=True)
        self.push.failure = PushFailure("fixture timeout", retryable=True)
        self.assertEqual(self.event(preview="字" * 130)[1]["queued"], 1)
        self.dispatch_ready()
        first_job = self.push.calls[-1]
        self.assertEqual(first_job[3], "字" * 120)
        self.assertEqual(self.store.due(self.now + 3), [])
        self.enable(path, credential, preview=False)
        self.enable(path, credential, preview=True)
        self.push.failure = None
        self.now += 5
        self.api.send_jobs(self.store.due(self.now))
        second_job = self.push.calls[-1]
        self.assertEqual(first_job[2], second_job[2])
        self.assertEqual(second_job[3], TITLE_ONLY)
        self.assertEqual(self.store.due(self.now + 120), [])

    def test_huawei_click_can_confirm_delivery_after_transport_timeout(self):
        path, credential, _ = self.claim(ACCOUNT_A, INSTALL_A)
        self.enable(path, credential)
        self.push.failure = PushFailure("fixture ambiguous timeout", retryable=True)
        self.call("POST", path + "/test", credential)
        self.assertEqual(self.call("POST", self.open_path(self.push.calls[-1][2]), credential)[1]["state"], "active")
        self.assertEqual(self.store.due(self.now + 60), [])

    def test_console_can_check_configuration_without_sending(self):
        with patch.dict(os.environ, {}, clear=True):
            expected = {"serviceAccount": "missing", "pushCategory": "missing", "readyToSend": False}
            self.assertEqual(console_handler({"command": "checkSetup"}, None), expected)
            os.environ["HUAWEI_SERVICE_ACCOUNT_JSON"] = "invalid json"
            os.environ["HUAWEI_PUSH_CATEGORY"] = "fixture"
            self.assertEqual(console_handler({"command": "checkSetup"}, None), {
                "serviceAccount": "invalid", "pushCategory": "configured", "readyToSend": False,
            })
            self.assertEqual(console_handler({"httpMethod": "POST", "command": "checkSetup"}, None),
                             {"error": "pilot_disabled"})


class HuaweiPayloadTests(unittest.TestCase):
    def test_ps256_and_exact_vendor_payload(self):
        private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        pem = private.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                    serialization.NoEncryption()).decode()
        requests = []

        def receive(request, timeout):
            requests.append((request, timeout))
            return io.BytesIO(b'{"code":"80000000"}')

        account = {"project_id": "123456", "key_id": "fixture-id", "sub_account": "fixture-issuer",
                   "private_key": pem}
        client = HuaweiPush(account, "APPROVED_FIXTURE_CATEGORY", receive)
        token = client.jwt()
        header, claims, signature = token.split(".")

        def decode(segment):
            return base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4))

        self.assertEqual(json.loads(decode(header)), {"typ": "JWT", "alg": "PS256", "kid": "fixture-id"})
        decoded = json.loads(decode(claims))
        self.assertEqual(decoded["iss"], "fixture-issuer")
        self.assertEqual(decoded["aud"], "https://oauth-login.cloud.huawei.com/oauth2/v3/token")
        self.assertEqual(decoded["exp"] - decoded["iat"], 3600)
        private.public_key().verify(decode(signature), (header + "." + claims).encode(),
                                    padding.PSS(mgf=padding.MGF1(hashes.SHA256()), salt_length=32),
                                    hashes.SHA256())
        client.send("fixture-token", "binding", "a" * 32, "原文", ttl=90)
        req, timeout = requests[-1]
        self.assertEqual(req.full_url, "https://push-api.cloud.huawei.com/v3/123456/messages:send")
        self.assertEqual(req.get_header("Push-type"), "0")
        self.assertEqual(req.get_header("Authorization"), "Bearer " + token)
        self.assertEqual(timeout, 8)
        self.assertEqual(json.loads(req.data), {
            "pushOptions": {"testMessage": False, "ttl": 90},
            "payload": {"notification": {
                "title": "Muse", "body": "原文", "foregroundShow": False, "profileId": "binding",
                "appMessageId": "a" * 32, "category": "APPROVED_FIXTURE_CATEGORY",
                "clickAction": {"actionType": 1, "uri": "musearkweb://push/" + "a" * 32},
            }},
            "target": {"token": ["fixture-token"]},
        })
        pilot = HuaweiPush(account, opener=receive)
        pilot.send("fixture-token", "", "", "试发", test=True)
        payload = json.loads(requests[-1][0].data)
        self.assertIs(payload["pushOptions"]["testMessage"], True)
        self.assertEqual(payload["payload"]["notification"]["category"], "MARKETING")
        pilot.send("fixture-token", "binding", "a" * 32, "普通通知")
        request, _ = requests[-1]
        normal = json.loads(request.data)
        self.assertEqual(request.get_header("Push-type"), "0")
        self.assertIs(normal["pushOptions"]["testMessage"], False)
        self.assertEqual(normal["payload"]["notification"]["category"], "MARKETING")
        self.assertEqual(normal["payload"]["notification"]["clickAction"]["uri"], "musearkweb://push/" + "a" * 32)
        client.send_notification("fixture-token", "任务完成", "检查已完成", "thread_123", ttl=600)
        notify_request, _ = requests[-1]
        notify = json.loads(notify_request.data)
        self.assertEqual(notify["payload"]["notification"], {
            "title": "任务完成",
            "body": "检查已完成",
            "category": "APPROVED_FIXTURE_CATEGORY",
            "foregroundShow": False,
            "clickAction": {"actionType": 1, "uri": "musearkweb://thread/thread_123"},
        })
        self.assertEqual(notify["pushOptions"], {"testMessage": False, "ttl": 600})
        self.assertEqual(notify["target"], {"token": ["fixture-token"]})

        client.send_notification("fixture-token", "提醒", "有任务", "", ttl=600)
        self.assertEqual(
            json.loads(requests[-1][0].data)["payload"]["notification"]["clickAction"],
            {"actionType": 1, "uri": "musearkweb://main"},
        )
        self.assertGreater(client.notification_size("标题", "🙂" * 1000, ""), 4096)
        with self.assertRaises(NotificationBodyTooLarge):
            client.send_notification("fixture-token", "标题", "🙂" * 1000, "")
        # Without a known token the pre-enqueue check reserves the full token
        # budget instead of counting an empty token string.
        self.assertEqual(
            client.notification_size("标题", "正文", ""),
            client.notification_size("标题", "正文", "", token="x" * 108) + 512 - 108,
        )
        empty_body_without_token = client.notification_size("标题", "", "", token="x" * 108) - 108
        borderline_body = "x" * (4096 - 256 - empty_body_without_token)
        without_token = client.notification_size("标题", borderline_body, "", token="x" * 108) - 108
        self.assertLessEqual(without_token, 4096)
        self.assertGreater(client.notification_size("标题", borderline_body, ""), 4096)
        # A payload inside the real API limits (100-char title, 1000-char body)
        # that the old empty-token check accepted but send-time rejected: the
        # reserved-token check now blocks it before enqueue.
        bug_title = "标" * 100
        bug_body = "🙂" * 860
        self.assertLessEqual(client.notification_size(bug_title, bug_body, "", token="x" * 108) - 108, 4096)
        self.assertGreater(client.notification_size(bug_title, bug_body, "", token="x" * 108), 4096)
        self.assertGreater(client.notification_size(bug_title, bug_body, ""), 4096)
        # Exact 4096-byte boundary with the maximum 512-byte token.
        self.assertEqual(client.notification_size("标题", "x" * 3316, "", token="x" * 512), 4096)
        self.assertEqual(client.notification_size("标题", "x" * 3317, "", token="x" * 512), 4097)
        # The same payload fits with an actual 108-byte token, proving the old
        # empty-token size check let it pass enqueue but reserved sizing catches it.
        self.assertLessEqual(client.notification_size("标题", borderline_body, "", token="x" * 108), 4096)

        unconfigured = HuaweiPush(account, opener=receive)
        with self.assertRaises(PushFailure):
            unconfigured.send_notification("fixture-token", "标题", "正文", "")

        def reject(request, timeout):
            details = io.BytesIO(b'{"code":"80300007","msg":"details should stay private"}')
            raise HTTPError(request.full_url, 400, "Bad Request", {}, details)

        pilot.opener = reject
        with self.assertRaises(PushFailure) as rejected:
            pilot.send("fixture-token", "", "", "试发", test=True)
        self.assertEqual(rejected.exception.provider_code, "80300007")
        self.assertTrue(rejected.exception.invalid_token)
        self.assertFalse(rejected.exception.retryable)
        self.assertEqual(str(rejected.exception), "Huawei HTTP 400")


if __name__ == "__main__":
    unittest.main()
