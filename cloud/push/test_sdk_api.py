"""Device SDK setup endpoints use the actual binding store and route validator."""
import json
import os
import unittest
from unittest.mock import patch

import test_push as fixtures
from index import BadRequest, PushApi, sdk_console, console_handler
from sdk_api import conversation_route


class SdkApiTests(unittest.TestCase):
    setUp = fixtures.PushTests.setUp
    call = fixtures.PushTests.call
    claim = fixtures.PushTests.claim
    enable = fixtures.PushTests.enable
    activate = fixtures.PushTests.activate
    open_path = staticmethod(fixtures.PushTests.open_path)

    def setup_sdk(self):
        self.api.sdk_enabled = True
        self.api.sdk.initialize()
        pairing = {"access_token": "fixture-access", "refresh_token": "fixture-refresh",
                   "node_id": "gadget-aabbcc", "access_token_saved_at": self.now}
        self.api.sdk.configure(fixtures.ACCOUNT_A, pairing, "", self.now)
        return pairing

    def test_sdk_setup_requires_pairing_and_bearer_for_own_installation(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.assertEqual(self.call("GET", path + "/sdk", credential)[0], 404)
        self.setup_sdk()
        self.assertEqual(self.call("GET", path + "/sdk")[0], 401)
        other_path, other_credential, _ = self.activate(fixtures.ACCOUNT_B, fixtures.INSTALL_B)
        self.assertEqual(self.call("GET", path + "/sdk", other_credential)[0], 404)
        status, body = self.call("GET", path + "/sdk", credential)
        self.assertEqual(status, 200)
        self.assertTrue(body["sdkConfigured"])
        self.assertTrue(body["replyEnabled"])
        self.assertFalse(body["sdkReady"])
        self.assertNotIn("fixture-access", json.dumps(body))
        self.assertFalse(self.call("GET", other_path + "/sdk", other_credential)[1]["sdkConfigured"])

    def test_conversation_registration_preserves_exact_route_and_is_isolated(self):
        self.setup_sdk()
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        route = "https://muse.ai/chat?session_id=side-123"
        self.assertEqual(self.call("POST", path + "/conversations", credential,
                                  {"conversationId": "side-123", "url": route})[0], 200)
        self.assertIn({"conversationId": "side-123", "url": route},
                      self.api.sdk.conversations(fixtures.ACCOUNT_A))
        self.assertNotIn({"conversationId": "side-123", "url": route},
                         self.api.sdk.conversations(fixtures.ACCOUNT_B))
        self.assertEqual(self.call("POST", path + "/conversations", credential,
                                  {"conversationId": "other", "url": route})[0], 400)
        self.assertEqual(self.call("POST", path + "/conversations", credential,
                                  {"conversationId": "main", "url": "https://muse.ai/settings"})[0], 400)
        self.call("PUT", path, credential, {"enabled": False})
        self.assertEqual(self.call("POST", path + "/conversations", credential,
                                  {"conversationId": "side-123", "url": route})[0], 409)

    def test_private_console_imports_environment_without_returning_credentials(self):
        pairing = self.setup_sdk()
        with patch("index.api", return_value=self.api), patch.dict(os.environ, {
            "MUSE_PUSH_PILOT_ACCOUNT": fixtures.ACCOUNT_A,
            "MUSE_PUSH_SDK_PAIRING_JSON": json.dumps(pairing),
        }, clear=True):
            result = sdk_console("importSdkPairing")
            self.assertTrue(result["configured"])
            self.assertNotIn("fixture-", json.dumps(result))
            result = sdk_console("issueSdkPairing")
            binding = self.store.claim_pairing(result["code"], fixtures.INSTALL_A, self.now)
            identity = self.store.authenticate(binding["credential"])
            self.assertEqual(self.store.binding(identity)["scope"], "account")

    def test_conversation_route_contracts_and_conflicts(self):
        for route, session in (("https://muse.ai/", "main"),
                               ("https://muse.ai/chat/side-1", "side-1"),
                               ("https://muse.ai/#/chat/side-1", "side-1"),
                               ("https://muse.ai/chat?sessionId=side-1", "side-1"),
                               ("https://muse.ai/chat?session_id=side-1", "side-1")):
            self.assertEqual(conversation_route(route, session), route)
        for route, session in (("https://muse.ai/chat/side-1?session_id=other", "side-1"),
                               ("https://muse.ai/#/chat/other", "side-1"),
                               ("https://muse.ai.evil.test/chat/side-1", "side-1"),
                               ("https://muse.ai/chat?session_id=side-1", "main")):
            with self.assertRaises(BadRequest):
                conversation_route(route, session)

    def test_runtime_probe_needs_no_database_and_is_private(self):
        with patch.dict(os.environ, {"MUSE_PUSH_CONSOLE_PILOT": "enabled"}, clear=True):
            result = console_handler({"command": "checkRuntime"}, None)
            self.assertEqual(result["protocolVersion"], 2)
            self.assertIn("sdk_receiver.handler", result["entries"])
            self.assertNotIn("credential", result)
            self.assertEqual(console_handler({"httpMethod": "POST", "command": "checkRuntime"}, None),
                             {"error": "pilot_disabled"})


if __name__ == "__main__":
    unittest.main()
