import base64
from email.message import Message
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.request import HTTPSHandler, ProxyHandler, build_opener
from urllib.response import addinfourl

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from huawei import HuaweiPush, MAX_NOTIFICATION_BYTES
from send_direct import NoRedirect, main


class DirectPushTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.private = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        cls.account = {
            "project_id": "123456",
            "key_id": "test-sensitive-key-id",
            "sub_account": "test-sensitive-issuer",
            "private_key": cls.private.private_bytes(
                serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            ).decode(),
        }

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name)
        self.device_path = path / "test-sensitive-device-config.json"
        self.account_path = path / "test-sensitive-service-account.json"
        self.message_path = path / "test-sensitive-message-file.json"
        self.write(self.account_path, self.account)
        self.device = {
            "version": 1,
            "app": "muse",
            "token": "test-sensitive-phone-token",
            "pushProfileId": "arkweb.muse.direct.v1." + "a" * 32,
            "profileId": "test-sensitive-local-profile",
            "serviceId": "muse",
        }
        self.requests = []

    @staticmethod
    def write(path, obj):
        path.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")

    def invoke(self, *args, opener=None, stdin=b""):
        output = io.StringIO()
        rc = main(["--device-config", str(self.device_path), "--service-account", str(self.account_path),
                   *args], output=output, stdin=io.BytesIO(stdin),
                  opener=self.receive if opener is None else opener)
        text = output.getvalue()
        self.assertNotIn("test-sensitive", text)
        self.assertNotIn("https://", text)
        self.assertNotIn("PRIVATE KEY", text)
        self.assertNotIn("Bearer ", text)
        return rc, json.loads(text)

    def receive(self, request, timeout):
        self.requests.append((request, timeout))
        return io.BytesIO(b'{"code":"80000000"}')

    def test_offline_check_builds_signed_request_without_calling_opener(self):
        self.write(self.device_path, self.device)
        requests = []
        build = HuaweiPush._build_request

        def capture(client, body):
            request = build(client, body)
            requests.append(request)
            return request

        with patch.object(HuaweiPush, "_build_request", capture):
            self.assertEqual(self.invoke("--check", "--target", "thread", "--session", "test-sensitive-session"),
                             (0, {"ok": True, "status": "checked_offline"}))
        self.assertEqual(self.requests, [])
        self.assertEqual(len(requests), 1)
        request = requests[0]
        self.assertEqual(request.get_method(), "POST")
        self.assertEqual(request.full_url, "https://push-api.cloud.huawei.com/v3/123456/messages:send")
        self.assertEqual(request.get_header("Push-type"), "0")
        self.assertEqual(request.get_header("Content-type"), "application/json")
        auth = request.get_header("Authorization")
        self.assertTrue(auth.startswith("Bearer "))
        header, claims, signature = auth.removeprefix("Bearer ").split(".")

        def decode(segment):
            return base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4))

        self.assertEqual(json.loads(decode(header)),
                         {"typ": "JWT", "alg": "PS256", "kid": self.account["key_id"]})
        decoded = json.loads(decode(claims))
        self.assertEqual(decoded["iss"], self.account["sub_account"])
        self.assertEqual(decoded["aud"], "https://oauth-login.cloud.huawei.com/oauth2/v3/token")
        self.assertEqual(decoded["exp"] - decoded["iat"], 3600)
        self.private.public_key().verify(
            decode(signature), (header + "." + claims).encode(),
            padding.PSS(mgf=padding.MGF1(hashes.SHA256()), salt_length=32),
            hashes.SHA256(),
        )

    def test_muse_session_posts_directly_with_bound_profile_and_click_route(self):
        self.write(self.device_path, self.device)
        self.write(self.message_path, {"title": "测试标题", "body": "test-sensitive-message"})
        self.assertEqual(self.invoke("--send", "--testMessage", "--target", "thread", "--session", "session-123",
                                     "--ttl", "42", "--message-file", str(self.message_path)),
                         (0, {"ok": True, "status": "accepted_by_huawei"}))
        [(request, timeout)] = self.requests
        self.assertEqual(timeout, 8)
        self.assertEqual(request.full_url, "https://push-api.cloud.huawei.com/v3/123456/messages:send")
        actual = json.loads(request.data)
        nonce = actual["payload"]["notification"]["clickAction"]["data"].pop("muse.nonce")
        self.assertTrue(nonce.isascii() and nonce.isdigit())
        self.assertTrue(0 < int(nonce) <= 2 ** 53 - 1)
        self.assertEqual(actual, {
            "pushOptions": {"testMessage": True, "ttl": 42},
            "target": {"token": [self.device["token"]]},
            "payload": {"notification": {
                "title": "测试标题",
                "body": "test-sensitive-message",
                "profileId": self.device["pushProfileId"],
                "category": "MARKETING",
                "foregroundShow": False,
                "clickAction": {"actionType": 0, "data": {
                    "muse.action": "cloud-chat",
                    "muse.profileId": self.device["profileId"],
                    "muse.serviceId": "muse",
                    "muse.sessionId": "session-123",
                    "muse.url": "https://muse.ai/thread/session-123",
                    "muse.mainConversation": "false",
                }},
            }},
        })

    def test_omni_route_mapping_and_main_conversations(self):
        fixtures = (
            ("muse", "https://muse.ai/", "https://muse.ai/thread/c.x"),
            ("chatgpt", "https://chatgpt.com/", "https://chatgpt.com/c/c.x"),
            ("gemini", "https://gemini.google.com/app", "https://gemini.google.com/app/c.x"),
        )
        for service, main_url, thread_url in fixtures:
            device = {**self.device, "app": "omni", "serviceId": service,
                      "pushProfileId": "arkweb.omni.direct.v1." + "b" * 32}
            self.write(self.device_path, device)
            for target, expected, session_args, session_id in (
                ("main", main_url, (), ""), ("thread", thread_url, ("--session", "c.x"), "c.x"),
            ):
                with self.subTest(service=service, target=target):
                    rc, result = self.invoke("--send", "--target", target, *session_args,
                                             "--message-stdin", stdin=b'{"title":"hello","body":"world"}')
                    self.assertEqual((rc, result), (0, {"ok": True, "status": "accepted_by_huawei"}))
                    body = json.loads(self.requests[-1][0].data)
                    self.assertFalse(body["pushOptions"]["testMessage"])
                    alert = body["payload"]["notification"]
                    self.assertEqual(alert["title"], "hello")
                    self.assertEqual(alert["body"], "world")
                    self.assertEqual(alert["profileId"], device["pushProfileId"])
                    click = alert["clickAction"]
                    self.assertEqual(click["actionType"], 0)
                    self.assertEqual(click["data"]["gemini.action"], "cloud-chat")
                    self.assertEqual(click["data"]["gemini.profileId"], device["profileId"])
                    self.assertEqual(click["data"]["gemini.serviceId"], service)
                    self.assertEqual(click["data"]["gemini.url"], expected)
                    self.assertEqual(click["data"]["gemini.mainConversation"], "true" if target == "main" else "false")
                    self.assertEqual(click["data"]["gemini.sessionId"], session_id)
                    self.assertNotIn("uri", click)

    def test_rejects_config_without_matching_profile_account_and_service(self):
        variants = [
            {**self.device, "version": True}, {**self.device, "version": 2},
            {**self.device, "pushProfileId": "arkweb.muse.direct.v1"},
            {**self.device, "pushProfileId": "arkweb.muse.direct.v1." + "a" * 31},
            {**self.device, "pushProfileId": "arkweb.omni.direct.v1." + "a" * 32},
            {**self.device, "pushProfileId": "arkweb.muse.direct.v1." + "0" * 32 + "\n"},
            {**self.device, "profileId": ""}, {**self.device, "serviceId": "chatgpt"},
            {**self.device, "token": ""}, {**self.device, "token": "test-sensitive-token\n"},
            {key: value for key, value in self.device.items() if key != "pushProfileId"},
            {key: value for key, value in self.device.items() if key != "profileId"},
        ]
        for index, device in enumerate(variants):
            with self.subTest(index=index):
                self.write(self.device_path, device)
                self.assertEqual(self.invoke("--send", "--target", "main"),
                                 (2, {"ok": False, "error": "invalid_device_config"}))
        self.assertEqual(self.requests, [])

    def test_mobile_account_limits_are_distinct_from_session_syntax(self):
        for app, prefix, profile_limit in (("muse", "muse.", 128), ("omni", "gemini.", 160)):
            with self.subTest(app=app, limit=profile_limit):
                max_profile = "A-" + "_" * (profile_limit - 2)
                device = {**self.device, "app": app, "profileId": max_profile,
                          "pushProfileId": f"arkweb.{app}.direct.v1." + "d" * 32}
                self.write(self.device_path, device)
                session = "s.1~2"
                result = self.invoke("--send", "--target", "thread", "--session", session)
                self.assertEqual(result, (0, {"ok": True, "status": "accepted_by_huawei"}))
                direct = json.loads(self.requests[-1][0].data)["payload"]["notification"]["clickAction"]["data"]
                self.assertEqual(direct[prefix + "profileId"], max_profile)
                self.assertEqual(direct[prefix + "sessionId"], session)

                already_submitted = len(self.requests)
                for profile in (max_profile + "x", "id.dot", "id~tilde", "id:colon", "id\n", "账号"):
                    self.write(self.device_path, {**device, "profileId": profile})
                    self.assertEqual(self.invoke("--send", "--target", "thread", "--session", session),
                                     (2, {"ok": False, "error": "invalid_device_config"}))
                self.assertEqual(len(self.requests), already_submitted)

    def test_rejects_unsafe_targets_before_contacting_huawei(self):
        self.write(self.device_path, self.device)
        for value in ("..", "abc/123", "abc?access_token=test-sensitive", "abc%2fnext", "https://muse.ai@fake.test"):
            with self.subTest(value=value):
                self.assertEqual(self.invoke("--send", "--target", "thread", "--session", value),
                                 (2, {"ok": False, "error": "invalid_target"}))
        self.assertEqual(self.invoke("--send", "--target", "thread"),
                         (2, {"ok": False, "error": "invalid_target"}))
        self.assertEqual(self.invoke("--send", "--target", "main", "--session", "extra"),
                         (2, {"ok": False, "error": "invalid_target"}))
        self.assertEqual(self.requests, [])

    def test_without_explicit_send_or_check_never_submits(self):
        self.write(self.device_path, self.device)
        self.assertEqual(self.invoke("--testMessage", "--target", "main", "--typo", "test-sensitive-argument"),
                         (2, {"ok": False, "error": "invalid_arguments"}))
        self.assertEqual(self.invoke("--target", "main"),
                         (2, {"ok": False, "error": "invalid_arguments"}))
        self.assertEqual(self.invoke("--send", "--check", "--target", "main"),
                         (2, {"ok": False, "error": "invalid_arguments"}))
        self.assertEqual(self.requests, [])

    def test_rejects_bad_credentials_or_malformed_message_without_reecho(self):
        self.write(self.device_path, self.device)
        for message in (b'{"title":"x","body":"y","body":"test-sensitive-duplicate"}',
                        b'{"title":"x","body":"\\uD800"}', b'{"title":"x","body":42}'):
            self.assertEqual(self.invoke("--send", "--target", "main", "--message-stdin", stdin=message),
                             (2, {"ok": False, "error": "invalid_message"}))
        self.write(self.account_path, {**self.account, "private_key": "test-sensitive-corrupt-pem"})
        self.assertEqual(self.invoke("--check", "--target", "main"),
                         (2, {"ok": False, "error": "invalid_service_account"}))
        self.assertEqual(self.requests, [])

    def test_counts_utf8_payload_excluding_token(self):
        self.write(self.device_path, {**self.device, "token": "T" * 4096})
        args = ("--send", "--target", "main", "--message-file", str(self.message_path))
        self.write(self.message_path, {"title": "测试", "body": "中" * 1000})
        self.assertEqual(self.invoke(*args)[0], 0)
        self.assertGreater(len(self.requests[-1][0].data), MAX_NOTIFICATION_BYTES)
        self.write(self.message_path, {"title": "测试", "body": "中" * 1500})
        self.assertEqual(self.invoke(*args), (2, {"ok": False, "error": "notification_too_large"}))
        self.assertEqual(len(self.requests), 1)

    def test_rejection_and_transport_failure_are_redacted_and_not_retried(self):
        self.write(self.device_path, self.device)

        def reject(request, timeout):
            self.requests.append(request)
            details = b'{"code":"80300007","msg":"test-sensitive-details"}'
            raise HTTPError(request.full_url, 400, "test-sensitive-reason", {}, io.BytesIO(details))

        self.assertEqual(self.invoke("--send", "--target", "main", opener=reject),
                         (1, {"ok": False, "error": "invalid_device_token", "providerCode": "80300007"}))
        self.assertEqual(len(self.requests), 1)

        def unavailable(request, timeout):
            self.requests.append(request)
            raise URLError("test-sensitive-error")

        self.assertEqual(self.invoke("--send", "--target", "main", opener=unavailable),
                         (1, {"ok": False, "error": "delivery_unconfirmed"}))
        self.assertEqual(len(self.requests), 2)

    def test_redirect_is_not_followed(self):
        self.write(self.device_path, self.device)
        seen = self.requests

        class FakeHttps(HTTPSHandler):
            def https_open(self, req):
                seen.append(req.full_url)
                headers = Message()
                headers["Location"] = "https://unexpected.example/test-sensitive-redirect"
                response = addinfourl(io.BytesIO(), headers, req.full_url, 302)
                response.msg = "Redirect"
                return response

        fixture = build_opener(ProxyHandler({}), NoRedirect(), FakeHttps())
        with patch("send_direct.build_opener", return_value=fixture):
            output = io.StringIO()
            rc = main(["--device-config", str(self.device_path), "--service-account", str(self.account_path),
                       "--send", "--target", "main"], output=output, stdin=io.BytesIO())
        self.assertEqual(rc, 1)
        self.assertEqual(json.loads(output.getvalue()), {"ok": False, "error": "push_rejected"})
        self.assertEqual(seen, ["https://push-api.cloud.huawei.com/v3/123456/messages:send"])


if __name__ == "__main__":
    unittest.main()
