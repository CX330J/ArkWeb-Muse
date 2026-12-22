import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from index import PushApi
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


if __name__ == "__main__":
    unittest.main()
