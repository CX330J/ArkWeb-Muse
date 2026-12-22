import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from huawei import HuaweiPush, PushFailure
from index import PushApi
from notify_store import MAX_NOTIFY_ATTEMPTS, NOTIFY_LEASE_TIMEOUT
from storage import PushStore

INSTALLATION = "a" * 32
INSTALL_CREDENTIAL = "b" * 64
PUSH_TOKEN = "T" * 108
NOW = 1_800_000_000


class FakeNotifyHuawei:
    category = "FIXTURE_APPROVED_CATEGORY"

    def __init__(self):
        self.calls = []
        self.failure = None

    def send_notification(self, token, title, body, thread_id, **options):
        self.calls.append((token, title, body, thread_id, options))
        if self.failure is not None:
            raise self.failure

    def notification_size(self, title, body, thread_id, *, ttl=600, token=""):
        push = object.__new__(HuaweiPush)
        push.category = self.category
        return push.notification_size(title, body, thread_id, ttl=ttl, token=token)


class NotifyTests(unittest.TestCase):
    def setUp(self):
        dsn = os.environ.get("MUSE_PUSH_TEST_DATABASE_URL")
        if dsn:
            import secrets
            import psycopg
            from psycopg import sql
            from psycopg.conninfo import make_conninfo
            schema = "notify_fixture_" + secrets.token_hex(8)
            with psycopg.connect(dsn) as connection:
                connection.execute(sql.SQL("CREATE SCHEMA {}").format(sql.Identifier(schema)))

            def drop_schema():
                with psycopg.connect(dsn) as connection:
                    connection.execute(sql.SQL("DROP SCHEMA {} CASCADE").format(sql.Identifier(schema)))

            self.addCleanup(drop_schema)
            store = PushStore(make_conninfo(dsn, options="-c search_path=" + schema), bytes(32))
        else:
            fixture = TemporaryDirectory()
            self.addCleanup(fixture.cleanup)
            store = PushStore(str(Path(fixture.name) / "notify.db"), bytes(32), sqlite_fixture=True)
        store.initialize()
        self.push = FakeNotifyHuawei()
        self.now = NOW
        self.api = PushApi(store, self.push, clock=lambda: self.now)
        self.assertTrue(self.api.notify.register_device(
            INSTALLATION, INSTALL_CREDENTIAL, PUSH_TOKEN, True, True, self.now,
        ))

    def call(self, method, path, *, credential="", data=None, ip="203.0.113.10"):
        headers = {"Authorization": "Bearer " + credential} if credential else {}
        event = {
            "httpMethod": method,
            "path": path,
            "headers": headers,
            "requestContext": {"sourceIp": ip},
            "body": json.dumps(data if data is not None else {}, ensure_ascii=False),
        }
        result = self.api.handle(event)
        return result["statusCode"], json.loads(result["body"]) if result["body"] else {}

    def create_pairing(self):
        status, result = self.call("POST", "/v1/pairings", credential=INSTALL_CREDENTIAL)
        self.assertEqual(status, 201)
        return result["code"]

    def claim(self, code, ip="203.0.113.10"):
        return self.call("POST", "/v1/pairings/claim", data={"code": code}, ip=ip)

    def patch_device(self, data):
        return self.call("PATCH", "/v1/notify-devices/" + INSTALLATION,
                         credential=INSTALL_CREDENTIAL, data=data)

    def notify_counts(self):
        with self.api.store.transaction() as db:
            outbox = db.execute("SELECT COUNT(*) AS n FROM notify_outbox").fetchone()["n"]
            log = db.execute("SELECT COUNT(*) AS n FROM notify_log").fetchone()["n"]
        return outbox, log

    def test_pairing_is_single_use_and_claim_rotates_device_key(self):
        first_code = self.create_pairing()
        status, first = self.claim(first_code)
        self.assertEqual(status, 201)
        self.assertRegex(first["deviceKey"], r"^[A-Za-z0-9_-]{43}$")
        self.assertEqual(first["scope"], "notify")

        status, second = self.claim(first_code)
        self.assertEqual(status, 403)
        self.assertEqual(second["error"], "invalid_pairing")

        second_code = self.create_pairing()
        status, rotated = self.claim(second_code)
        self.assertEqual(status, 201)
        self.assertNotEqual(first["deviceKey"], rotated["deviceKey"])
        self.assertEqual(self.call("POST", "/v1/notify", credential=first["deviceKey"],
                                   data={"title": "old", "body": "revoked"})[0], 401)

    def test_pairing_expiry_and_bruteforce_limit(self):
        code = self.create_pairing()
        self.now += 601
        self.assertEqual(self.claim(code)[0], 403)

        for attempt in range(8):
            status, _ = self.claim("AAAA-BBBB", ip="198.51.100.44")
            self.assertEqual(status, 403, attempt)
        self.assertEqual(self.claim("AAAA-BBBB", ip="198.51.100.44")[0], 429)
        self.assertEqual(self.claim("AAAA-BBBB", ip="198.51.100.45")[0], 403)

    def test_notify_validates_payload_sends_deep_link_and_enforces_rate_limit(self):
        code = self.create_pairing()
        status, grant = self.claim(code)
        self.assertEqual(status, 201)
        key = grant["deviceKey"]

        status, response = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "任务完成", "body": "摘要", "threadId": "thread_123"},
        )
        self.assertEqual(status, 202)
        self.assertTrue(response["accepted"])
        self.assertEqual(self.push.calls[0][0], PUSH_TOKEN)
        self.assertEqual(self.push.calls[0][1:4], ("任务完成", "摘要", "thread_123"))
        self.assertEqual(self.push.calls[0][4]["ttl"], 600)

        status, invalid = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "bad", "body": "body", "threadId": "not/a/thread"},
        )
        self.assertEqual(status, 400)
        self.assertEqual(invalid["error"], "invalid_threadId")
        self.assertEqual(len(self.push.calls), 1)

        for index in range(4):
            status, _ = self.call("POST", "/v1/notify", credential=key,
                                  data={"title": "ok" + str(index), "body": ""})
            self.assertEqual(status, 202)
        status, limited = self.call("POST", "/v1/notify", credential=key,
                                    data={"title": "fifth", "body": ""})
        self.assertEqual(status, 429)
        self.assertEqual(limited["error"], "rate_limited")

    def test_hourly_rate_limit_uses_rolling_window(self):
        _, grant = self.claim(self.create_pairing())
        key = grant["deviceKey"]
        for index in range(30):
            self.now = NOW + index * 61
            status, _ = self.call("POST", "/v1/notify", credential=key,
                                  data={"title": "hourly-" + str(index), "body": ""})
            self.assertEqual(status, 202, index)
        self.now = NOW + 30 * 61
        status, limited = self.call("POST", "/v1/notify", credential=key,
                                    data={"title": "hourly-over", "body": ""})
        self.assertEqual(status, 429)
        self.assertEqual(limited["error"], "rate_limited")
        self.now = NOW + 3601
        status, _ = self.call("POST", "/v1/notify", credential=key,
                              data={"title": "hourly-after-window", "body": ""})
        self.assertEqual(status, 202)

    def test_daily_rate_limit(self):
        _, grant = self.claim(self.create_pairing())
        key = grant["deviceKey"]
        for index in range(100):
            self.now = NOW + index * 120
            status, _ = self.call("POST", "/v1/notify", credential=key,
                                  data={"title": "daily-" + str(index), "body": ""})
            self.assertEqual(status, 202, index)
        self.now = NOW + 100 * 120
        status, limited = self.call("POST", "/v1/notify", credential=key,
                                    data={"title": "daily-over", "body": ""})
        self.assertEqual(status, 429)
        self.assertEqual(limited["error"], "rate_limited")
        self.now = NOW + 86401
        status, _ = self.call("POST", "/v1/notify", credential=key,
                              data={"title": "daily-after-window", "body": ""})
        self.assertEqual(status, 202)

    def test_preferences_hide_body_disable_sends_and_revoke_key(self):
        _, grant = self.claim(self.create_pairing())
        key = grant["deviceKey"]
        status, preference = self.call(
            "PATCH", "/v1/notify-devices/" + INSTALLATION, credential=INSTALL_CREDENTIAL,
            data={"enabled": True, "showBody": False},
        )
        self.assertEqual(status, 200)
        self.assertFalse(preference["showBody"])
        status, _ = self.call("POST", "/v1/notify", credential=key,
                              data={"title": "提醒", "body": "私密正文"})
        self.assertEqual(status, 202)
        self.assertEqual(self.push.calls[-1][2], "你有一条新的 Muse 通知。")

        self.call("PATCH", "/v1/notify-devices/" + INSTALLATION, credential=INSTALL_CREDENTIAL,
                  data={"enabled": False, "showBody": False})
        status, result = self.call("POST", "/v1/notify", credential=key,
                                   data={"title": "提醒", "body": "忽略"})
        self.assertEqual(status, 409)
        self.assertEqual(result["error"], "notifications_disabled")
        self.assertEqual(len(self.push.calls), 1)

        status, revoked = self.call("DELETE", "/v1/device-keys/current", credential=INSTALL_CREDENTIAL)
        self.assertEqual(status, 200)
        self.assertTrue(revoked["revoked"])
        self.assertEqual(self.call("POST", "/v1/notify", credential=key,
                                   data={"title": "提醒", "body": ""})[0], 401)

    def test_mcp_initialize_list_call_and_authentication(self):
        _, grant = self.claim(self.create_pairing())
        key = grant["deviceKey"]

        def mcp(method, request_id, params=None):
            event = {
                "httpMethod": "POST", "path": "/mcp",
                "headers": {"Authorization": "Bearer " + key},
                "body": json.dumps({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params or {}}),
            }
            result = self.api.handle(event)
            return result["statusCode"], json.loads(result["body"])

        status, initialized = mcp("initialize", 1)
        self.assertEqual(status, 200)
        self.assertEqual(initialized["result"]["protocolVersion"], "2025-11-25")
        status, tools = mcp("tools/list", 2)
        self.assertEqual(status, 200)
        self.assertEqual(tools["result"]["tools"][0]["name"], "notify")
        notify_tool = tools["result"]["tools"][0]
        self.assertIn("https://muse.ai/", notify_tool["description"])
        self.assertIn("musearkweb://main", notify_tool["description"])
        self.assertIn('省略 threadId 或传空字符串 ""', notify_tool["description"])
        self.assertIn('严禁填写 "main"、"home"、"default"、"index"', notify_tool["description"])
        self.assertIn("[A-Za-z0-9_-]", notify_tool["description"])
        self.assertIn("长度 1–128", notify_tool["description"])
        thread_description = notify_tool["inputSchema"]["properties"]["threadId"]["description"]
        self.assertEqual(thread_description, notify_tool["description"].replace(
            "向已连接的 ArkWeb 手机发送一条通知。", ""))
        self.assertIn("https://muse.ai/thread/<id>", thread_description)
        self.assertIn("musearkweb://thread/<id>", thread_description)
        self.assertIn("[A-Za-z0-9_-]", thread_description)
        self.assertIn("长度 1–128", thread_description)
        self.assertIn("无法确认真实次聊天 ID 时留空回退到主对话", thread_description)
        self.assertEqual(notify_tool["inputSchema"]["properties"]["threadId"]["pattern"],
                         "^[A-Za-z0-9_-]{1,128}$")
        self.assertEqual(notify_tool["inputSchema"]["required"], ["title", "body"])
        self.assertFalse(notify_tool["inputSchema"]["additionalProperties"])
        status, called = mcp("tools/call", 3, {
            "name": "notify",
            "arguments": {"title": "MCP ready", "body": "connected", "threadId": "mcp_thread"},
        })
        self.assertEqual(status, 200)
        self.assertEqual(called["result"]["structuredContent"]["accepted"], True)
        self.assertEqual(self.push.calls[-1][3], "mcp_thread")

        denied = self.api.handle({
            "httpMethod": "POST", "path": "/mcp", "headers": {},
            "body": json.dumps({"jsonrpc": "2.0", "id": 4, "method": "tools/list"}),
        })
        self.assertEqual(denied["statusCode"], 401)

    def test_mcp_2026_discovery_and_header_bound_tool_call(self):
        _, grant = self.claim(self.create_pairing())
        key = grant["deviceKey"]
        meta = {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": {},
        }

        def modern(method, request_id, params):
            event = {
                "httpMethod": "POST",
                "path": "/mcp",
                "headers": {
                    "Authorization": "Bearer " + key,
                    "MCP-Protocol-Version": "2026-07-28",
                    "MCP-Method": method,
                    "MCP-Name": params.get("name", ""),
                },
                "body": json.dumps({
                    "jsonrpc": "2.0", "id": request_id, "method": method,
                    "params": {"_meta": meta, **params},
                }),
            }
            result = self.api.handle(event)
            return result["statusCode"], json.loads(result["body"])

        status, discovered = modern("server/discover", 1, {})
        self.assertEqual(status, 200)
        self.assertEqual(discovered["result"]["supportedVersions"], ["2026-07-28"])
        status, tools = modern("tools/list", 2, {})
        self.assertEqual(status, 200)
        self.assertEqual(tools["result"]["tools"][0]["name"], "notify")
        status, called = modern("tools/call", 3, {
            "name": "notify",
            "arguments": {"title": "modern", "body": "protocol"},
        })
        self.assertEqual(status, 200)
        self.assertFalse(called["result"]["isError"])

        bad_origin = self.api.handle({
            "httpMethod": "POST",
            "path": "/mcp",
            "headers": {
                "Authorization": "Bearer " + key,
                "Origin": "https://attacker.example",
                "Host": "gateway.example",
                "MCP-Protocol-Version": "2026-07-28",
                "MCP-Method": "server/discover",
            },
            "body": json.dumps({"jsonrpc": "2.0", "id": 4, "method": "server/discover",
                                "params": {"_meta": meta}}),
        })
        self.assertEqual(bad_origin["statusCode"], 403)

    def test_functiongraph_package_contains_notify_runtime(self):
        from package import FILES
        self.assertIn("notify_store.py", FILES)
        self.assertIn("notify_schema.sql", FILES)

    def test_device_registration_credentials_are_scoped_to_installation(self):
        other = "c" * 32
        status, _ = self.call("PUT", "/v1/notify-devices/" + other, credential="d" * 64,
                              data={"pushToken": PUSH_TOKEN})
        self.assertEqual(status, 200)
        status, _ = self.call("PUT", "/v1/notify-devices/" + other, credential="e" * 64,
                              data={"pushToken": PUSH_TOKEN})
        self.assertEqual(status, 401)
        status, _ = self.call("POST", "/v1/pairings", credential="e" * 64)
        self.assertEqual(status, 401)

    def test_foreground_suppresses_without_push_or_quota_and_expires(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.api.notify_daily_limit = 20
        self.api.notify_minute_limit = 1
        status, preference = self.patch_device(
            {"enabled": True, "showBody": True, "foregroundTtlSeconds": 300})
        self.assertEqual(status, 200)
        self.assertEqual(preference["foregroundUntil"], self.now + 300)
        self.assertEqual(preference["localReadyUntil"], 0)

        for index in range(3):
            status, result = self.call(
                "POST", "/v1/notify", credential=key,
                data={"title": "foreground " + str(index), "body": "already visible"})
            self.assertEqual(status, 202)
            self.assertEqual(result, {"accepted": True, "suppressed": "foreground"})
        self.assertEqual(self.push.calls, [])
        self.assertEqual(self.notify_counts(), (0, 0))

        # At the exact expiry boundary the next notification resumes Push Kit.
        self.now += 300
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "after foreground", "body": "push now"})
        self.assertEqual(status, 202)
        self.assertTrue(result["accepted"])
        self.assertIn("deliveryId", result)
        self.assertNotIn("suppressed", result)
        self.assertEqual(len(self.push.calls), 1)
        self.assertEqual(self.notify_counts(), (1, 1))

        status, limited = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "quota spent", "body": ""})
        self.assertEqual(status, 429)
        self.assertEqual(limited["error"], "rate_limited")

        # Presence suppression is evaluated before an exhausted quota can reject it.
        self.assertEqual(self.patch_device({"foregroundTtlSeconds": 300})[0], 200)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "exhausted but foreground", "body": ""})
        self.assertEqual(status, 202)
        self.assertEqual(result, {"accepted": True, "suppressed": "foreground"})
        self.assertEqual(len(self.push.calls), 1)
        self.assertEqual(self.patch_device({"foregroundTtlSeconds": 0})[0], 200)

    def test_local_ready_lease_suppresses_until_expiry_without_quota(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.api.notify_daily_limit = 20
        self.api.notify_minute_limit = 1
        status, preference = self.patch_device({"localReadyTtlSeconds": 120})
        self.assertEqual(status, 200)
        self.assertTrue(preference["enabled"])
        self.assertTrue(preference["showBody"])
        self.assertEqual(preference["foregroundUntil"], 0)
        self.assertEqual(preference["localReadyUntil"], self.now + 120)

        for index in range(2):
            status, result = self.call(
                "POST", "/v1/notify", credential=key,
                data={"title": "local " + str(index), "body": "shown locally"})
            self.assertEqual(status, 202)
            self.assertEqual(result, {"accepted": True, "suppressed": "local_active"})
        self.assertEqual(self.push.calls, [])
        self.assertEqual(self.notify_counts(), (0, 0))

        # Simulates the OS killing the background process and the lease expiring.
        self.now += 120
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "after local lease", "body": "fallback to Push Kit"})
        self.assertEqual(status, 202)
        self.assertIn("deliveryId", result)
        self.assertEqual(len(self.push.calls), 1)
        self.assertEqual(self.notify_counts(), (1, 1))

    def test_presence_patch_clamps_precedence_and_clears_independently(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        status, preference = self.patch_device(
            {"foregroundTtlSeconds": 999, "localReadyTtlSeconds": 999})
        self.assertEqual(status, 200)
        self.assertEqual(preference["foregroundUntil"], self.now + 300)
        self.assertEqual(preference["localReadyUntil"], self.now + 180)
        self.assertTrue(preference["enabled"])
        self.assertTrue(preference["showBody"])

        status, preference = self.patch_device({"enabled": True, "showBody": False})
        self.assertEqual(status, 200)
        self.assertFalse(preference["showBody"])
        self.assertEqual(preference["foregroundUntil"], self.now + 300)
        self.assertEqual(preference["localReadyUntil"], self.now + 180)

        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "both active", "body": ""})
        self.assertEqual(status, 202)
        self.assertEqual(result, {"accepted": True, "suppressed": "foreground"})

        status, preference = self.patch_device({"foregroundTtlSeconds": 0})
        self.assertEqual(status, 200)
        self.assertEqual(preference["foregroundUntil"], 0)
        self.assertEqual(preference["localReadyUntil"], self.now + 180)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "local fallback", "body": ""})
        self.assertEqual(status, 202)
        self.assertEqual(result, {"accepted": True, "suppressed": "local_active"})

        status, preference = self.patch_device({"localReadyTtlSeconds": -5})
        self.assertEqual(status, 200)
        self.assertEqual(preference["localReadyUntil"], 0)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "delivered", "body": ""})
        self.assertEqual(status, 202)
        self.assertIn("deliveryId", result)
        self.assertEqual(len(self.push.calls), 1)

        for invalid in (True, 1.5, "300", None):
            status, error = self.patch_device({"foregroundTtlSeconds": invalid})
            self.assertEqual(status, 400, invalid)
            self.assertEqual(error["error"], "invalid_preferences")
        self.assertEqual(self.patch_device({})[0], 400)

    def test_queued_retry_defers_while_presence_lease_active(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.push.failure = PushFailure("transport timeout", retryable=True)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "retry me", "body": "queue"})
        self.assertEqual(status, 202)
        delivery_id = result["deliveryId"]
        self.assertEqual(len(self.push.calls), 1)

        self.assertEqual(self.patch_device({"localReadyTtlSeconds": 120})[0], 200)
        lease_start = self.now
        self.now += 3  # Past the first retry delay, still inside the lease.
        self.assertEqual(self.api.notify.due(self.now), [])
        self.assertIsNone(self.api.notify.lease(delivery_id, self.now))
        self.api.send_notify_jobs(self.api.notify.due(self.now))
        self.assertEqual(len(self.push.calls), 1)

        self.now = lease_start + 120
        self.push.failure = None
        due = self.api.notify.due(self.now)
        self.assertEqual(due, [delivery_id])
        self.api.send_notify_jobs(due)
        self.assertEqual(len(self.push.calls), 2)
        self.assertEqual(self.push.calls[-1][1:3], ("retry me", "queue"))
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state FROM notify_outbox WHERE id = ?", (delivery_id,)
            ).fetchone()
        self.assertEqual(row["state"], "sent")

    def test_crashed_sending_lease_is_recovered_after_timeout(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.push.failure = PushFailure("transport timeout", retryable=True)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "crash recovery", "body": "queue"})
        self.assertEqual(status, 202)
        delivery_id = result["deliveryId"]
        self.now += 2
        leased = self.api.notify.lease(delivery_id, self.now)
        self.assertIsNotNone(leased)
        self.assertEqual(leased["attempts"], 2)
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state, attempts, leased_at FROM notify_outbox WHERE id = ?", (delivery_id,),
            ).fetchone()
        self.assertEqual(row["state"], "sending")
        self.assertEqual(row["attempts"], 2)
        self.assertEqual(row["leased_at"], self.now)

        # Still inside the crash-recovery window: no duplicate delivery.
        self.assertEqual(self.api.notify.due(self.now + NOTIFY_LEASE_TIMEOUT - 1), [])
        due = self.api.notify.due(self.now + NOTIFY_LEASE_TIMEOUT)
        self.assertEqual(due, [delivery_id])
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state, attempts, leased_at, next_at FROM notify_outbox WHERE id = ?", (delivery_id,),
            ).fetchone()
            log = db.execute("SELECT result_code FROM notify_log WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual(row["state"], "queued")
        self.assertEqual(row["attempts"], 2)
        self.assertEqual(row["leased_at"], 0)
        self.assertEqual(row["next_at"], self.now + NOTIFY_LEASE_TIMEOUT)
        self.assertEqual(log["result_code"], "retrying")

        self.now += NOTIFY_LEASE_TIMEOUT
        self.push.failure = None
        self.api.send_notify_jobs(self.api.notify.due(self.now))
        self.assertEqual(len(self.push.calls), 2)
        self.assertEqual(self.push.calls[-1][1:3], ("crash recovery", "queue"))
        with self.api.store.transaction() as db:
            row = db.execute("SELECT state FROM notify_outbox WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual(row["state"], "sent")

    def test_stale_sending_row_at_attempt_limit_fails_instead_of_retrying_forever(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "exhausted", "body": "lease"})
        self.assertEqual(status, 202)
        delivery_id = result["deliveryId"]
        with self.api.store.transaction() as db:
            db.execute(
                """UPDATE notify_outbox SET state = 'sending', attempts = ?, leased_at = ?
                   WHERE id = ?""",
                (MAX_NOTIFY_ATTEMPTS, self.now, delivery_id),
            )
        self.assertEqual(self.api.notify.due(self.now + NOTIFY_LEASE_TIMEOUT - 1), [])
        self.assertEqual(self.api.notify.due(self.now + NOTIFY_LEASE_TIMEOUT), [])
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state, title, body, thread_id, leased_at FROM notify_outbox WHERE id = ?", (delivery_id,),
            ).fetchone()
            log = db.execute("SELECT result_code FROM notify_log WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual(row["state"], "failed")
        self.assertEqual(row["title"], "")
        self.assertEqual(row["body"], "")
        self.assertEqual(row["leased_at"], 0)
        self.assertEqual(log["result_code"], "send_failed")

    def test_reclaimed_lease_owner_cannot_finish_newer_attempt(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.push.failure = PushFailure("transport timeout", retryable=True)
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "stale owner", "body": "lease"})
        self.assertEqual(status, 202)
        delivery_id = result["deliveryId"]
        self.now += 2
        stale_job = self.api.notify.lease(delivery_id, self.now)
        self.assertEqual(stale_job["attempts"], 2)
        self.now += NOTIFY_LEASE_TIMEOUT
        self.assertEqual(self.api.notify.due(self.now), [delivery_id])
        current_job = self.api.notify.lease(delivery_id, self.now)
        self.assertEqual(current_job["attempts"], 3)

        self.api.notify.finish(delivery_id, stale_job, self.now, accepted=True)
        self.api.notify.finish(delivery_id, stale_job, self.now, retryable=True, provider_code="timeout")
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state, attempts, leased_at FROM notify_outbox WHERE id = ?", (delivery_id,),
            ).fetchone()
            log = db.execute("SELECT result_code FROM notify_log WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual((row["state"], row["attempts"], row["leased_at"]),
                         ("sending", 3, self.now))
        self.assertEqual(log["result_code"], "retrying")

        self.api.notify.finish(delivery_id, current_job, self.now, accepted=True)
        with self.api.store.transaction() as db:
            row = db.execute("SELECT state FROM notify_outbox WHERE id = ?", (delivery_id,)).fetchone()
            log = db.execute("SELECT result_code FROM notify_log WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual(row["state"], "sent")
        self.assertEqual(log["result_code"], "sent")

    def test_pre_enqueue_size_check_blocks_payload_over_send_limit(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        # Empty-token sizing would fit (4002 bytes), but the real 108-byte push
        # token pushes the send-time payload to 4110 bytes.
        status, error = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "标" * 100, "body": "🙂" * 860})
        self.assertEqual(status, 400)
        self.assertEqual(error["error"], "notification_too_large")
        self.assertEqual(self.push.calls, [])
        with self.api.store.transaction() as db:
            outbox = db.execute(
                "SELECT COUNT(*) AS count FROM notify_outbox WHERE installation_id = ?", (INSTALLATION,),
            ).fetchone()
            log = db.execute(
                "SELECT COUNT(*) AS count FROM notify_log WHERE installation_id = ?", (INSTALLATION,),
            ).fetchone()
        self.assertEqual((outbox["count"], log["count"]), (0, 0))

    def test_unexpected_dispatch_exception_requeues_with_bounded_retries(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.push.failure = RuntimeError("unexpected provider failure")
        status, result = self.call(
            "POST", "/v1/notify", credential=key,
            data={"title": "worker error", "body": "bounded"})
        self.assertEqual(status, 202)
        delivery_id = result["deliveryId"]
        with self.api.store.transaction() as db:
            row = db.execute(
                "SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?", (delivery_id,),
            ).fetchone()
        self.assertEqual((row["state"], row["attempts"], row["next_at"]),
                         ("queued", 1, self.now + 2))

        for attempt in range(2, MAX_NOTIFY_ATTEMPTS + 1):
            self.now += 10
            due = self.api.notify.due(self.now)
            self.assertEqual(due, [delivery_id], attempt)
            self.api.send_notify_jobs(due)
            with self.api.store.transaction() as db:
                row = db.execute(
                    "SELECT state, attempts FROM notify_outbox WHERE id = ?", (delivery_id,),
                ).fetchone()
            expected_state = "failed" if attempt == MAX_NOTIFY_ATTEMPTS else "queued"
            self.assertEqual((row["state"], row["attempts"]), (expected_state, attempt))
        self.assertEqual(len(self.push.calls), MAX_NOTIFY_ATTEMPTS)
        with self.api.store.transaction() as db:
            log = db.execute("SELECT result_code FROM notify_log WHERE id = ?", (delivery_id,)).fetchone()
        self.assertEqual(log["result_code"], "send_failed")

    def test_mcp_suppressed_result_is_not_an_error_and_uses_active_reason(self):
        key = self.claim(self.create_pairing())[1]["deviceKey"]
        self.assertEqual(self.patch_device({"foregroundTtlSeconds": 300, "localReadyTtlSeconds": 120})[0], 200)

        def call_mcp(request_id):
            event = {
                "httpMethod": "POST", "path": "/mcp",
                "headers": {"Authorization": "Bearer " + key},
                "body": json.dumps({
                    "jsonrpc": "2.0", "id": request_id, "method": "tools/call",
                    "params": {"name": "notify", "arguments": {"title": "active", "body": "local"}}
                }),
            }
            result = self.api.handle(event)
            return result["statusCode"], json.loads(result["body"])

        status, foreground = call_mcp(10)
        self.assertEqual(status, 200)
        self.assertFalse(foreground["result"]["isError"])
        self.assertEqual(foreground["result"]["structuredContent"],
                         {"accepted": True, "suppressed": "foreground"})
        self.assertEqual(json.loads(foreground["result"]["content"][0]["text"]),
                         {"accepted": True, "suppressed": "foreground"})

        self.assertEqual(self.patch_device({"foregroundTtlSeconds": 0})[0], 200)
        status, local = call_mcp(11)
        self.assertEqual(status, 200)
        self.assertFalse(local["result"]["isError"])
        self.assertEqual(local["result"]["structuredContent"],
                         {"accepted": True, "suppressed": "local_active"})
        self.assertEqual(self.push.calls, [])
        self.assertEqual(self.notify_counts(), (0, 0))


class NotifyMigrationTests(unittest.TestCase):
    def test_existing_sqlite_database_gains_presence_columns_with_zero_defaults(self):
        import sqlite3
        from notify_store import NotifyStore

        with TemporaryDirectory() as directory:
            path = Path(directory) / "legacy.db"
            connection = sqlite3.connect(path)
            connection.execute(
                """CREATE TABLE notify_devices (
                     installation_id TEXT PRIMARY KEY,
                     credential_hash TEXT NOT NULL UNIQUE,
                     push_token TEXT NOT NULL,
                     enabled INTEGER NOT NULL DEFAULT 1,
                     show_body INTEGER NOT NULL DEFAULT 1,
                     created_at BIGINT NOT NULL,
                     token_updated_at BIGINT NOT NULL,
                     last_active_at BIGINT NOT NULL)"""
            )
            connection.execute(
                "INSERT INTO notify_devices VALUES (?, 'legacy-hash', 'legacy-token', 1, 1, 1, 1, 1)",
                (INSTALLATION,),
            )
            connection.execute(
                """CREATE TABLE notify_outbox (
                     id TEXT PRIMARY KEY,
                     installation_id TEXT NOT NULL,
                     title TEXT NOT NULL,
                     body TEXT NOT NULL,
                     thread_id TEXT NOT NULL DEFAULT '',
                     state TEXT NOT NULL DEFAULT 'queued',
                     created_at BIGINT NOT NULL,
                     expires_at BIGINT NOT NULL,
                     next_at BIGINT NOT NULL,
                     attempts INTEGER NOT NULL DEFAULT 0)"""
            )
            connection.execute(
                """INSERT INTO notify_outbox
                   (id, installation_id, title, body, thread_id, state, created_at, expires_at, next_at, attempts)
                   VALUES ('legacy-delivery', ?, 'title', 'body', '', 'sending', 1, 2, 1, 1)""",
                (INSTALLATION,),
            )
            connection.commit()
            connection.close()

            store = PushStore(str(path), bytes(32), sqlite_fixture=True)
            store.initialize()
            NotifyStore(store).initialize()
            with store.transaction() as db:
                columns = {row["name"] for row in db.execute("PRAGMA table_info(notify_devices)")}
                outbox_columns = {row["name"] for row in db.execute("PRAGMA table_info(notify_outbox)")}
                row = db.execute(
                    """SELECT foreground_until, local_ready_until FROM notify_devices
                       WHERE installation_id = ?""",
                    (INSTALLATION,),
                ).fetchone()
                outbox = db.execute(
                    "SELECT leased_at FROM notify_outbox WHERE id = 'legacy-delivery'",
                ).fetchone()
            self.assertIn("foreground_until", columns)
            self.assertIn("local_ready_until", columns)
            self.assertEqual(row["foreground_until"], 0)
            self.assertEqual(row["local_ready_until"], 0)
            self.assertIn("leased_at", outbox_columns)
            self.assertEqual(outbox["leased_at"], 0)

    def test_postgres_migration_uses_idempotent_add_column_if_not_exists(self):
        from notify_store import ensure_notify_presence_columns

        class FakeConnection:
            def __init__(self):
                self.statements = []

            def execute(self, sql, args=()):
                self.statements.append(sql)
                return self

        db = FakeConnection()
        ensure_notify_presence_columns(db, True)
        self.assertEqual(len(db.statements), 2)
        self.assertTrue(all("ADD COLUMN IF NOT EXISTS" in sql for sql in db.statements))
        self.assertTrue(any("foreground_until BIGINT NOT NULL DEFAULT 0" in sql for sql in db.statements))
        self.assertTrue(any("local_ready_until BIGINT NOT NULL DEFAULT 0" in sql for sql in db.statements))

    def test_postgres_outbox_migration_uses_idempotent_add_column_if_not_exists(self):
        from notify_store import ensure_notify_outbox_columns

        class FakeConnection:
            def __init__(self):
                self.statements = []

            def execute(self, sql, args=()):
                self.statements.append(sql)
                return self

        db = FakeConnection()
        ensure_notify_outbox_columns(db, True)
        self.assertEqual(len(db.statements), 1)
        self.assertIn("ALTER TABLE notify_outbox ADD COLUMN IF NOT EXISTS leased_at BIGINT NOT NULL DEFAULT 0",
                      db.statements[0])

    def test_sqlite_outbox_migration_is_idempotent(self):
        import sqlite3
        from notify_store import ensure_notify_outbox_columns

        with TemporaryDirectory() as directory:
            connection = sqlite3.connect(Path(directory) / "outbox.db")
            connection.row_factory = sqlite3.Row
            connection.execute(
                """CREATE TABLE notify_outbox (
                     id TEXT PRIMARY KEY,
                     installation_id TEXT NOT NULL,
                     title TEXT NOT NULL,
                     body TEXT NOT NULL,
                     thread_id TEXT NOT NULL DEFAULT '',
                     state TEXT NOT NULL DEFAULT 'queued',
                     created_at BIGINT NOT NULL,
                     expires_at BIGINT NOT NULL,
                     next_at BIGINT NOT NULL,
                     attempts INTEGER NOT NULL DEFAULT 0)"""
            )
            connection.execute(
                """INSERT INTO notify_outbox
                   (id, installation_id, title, body, thread_id, state, created_at, expires_at, next_at, attempts)
                   VALUES ('legacy', 'install', 'title', 'body', '', 'sending', 1, 2, 1, 1)"""
            )
            ensure_notify_outbox_columns(connection, False)
            ensure_notify_outbox_columns(connection, False)
            columns = {row["name"] for row in connection.execute("PRAGMA table_info(notify_outbox)")}
            row = connection.execute("SELECT leased_at FROM notify_outbox WHERE id = 'legacy'").fetchone()
            connection.close()
        self.assertIn("leased_at", columns)
        self.assertEqual(row["leased_at"], 0)


if __name__ == "__main__":
    unittest.main()
