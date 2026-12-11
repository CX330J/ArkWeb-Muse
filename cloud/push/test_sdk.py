"""Real SQLite persistence and asynchronous SDK-to-push integration tests."""
import asyncio
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

from index import PushApi
from sdk_receiver import CompletionMapper, _official_session, _pump, handler, run_receiver
from sdk_store import SdkStore
from storage import PushStore


PAIRING = {"access_token": "fixture-device-access", "refresh_token": "fixture-device-refresh",
           "node_id": "gadget-123abc", "api_url_v2": "https://api.muse.ai",
           "noise_host": "hatch.metaaivm.com", "access_token_saved_at": 1}
SDK_TOKEN = "mgst_" + "A" * 43


class FakePush:
    category = "FIXTURE_CATEGORY"

    def __init__(self):
        self.calls = []

    def send(self, *args, **kwargs):
        self.calls.append((args, kwargs))


def record(name="delta.message_done", reply="reply-1", session="actual-main", **payload):
    return {"type": "event", "event": name,
            "payload": {"message_id": reply, "session_id": session, **payload}}


class StoreFixture:
    def setup_store(self):
        self.directory = TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.database = Path(self.directory.name) / "sdk.db"
        self.push_store = PushStore(str(self.database), bytes(32), sqlite_fixture=True)
        self.push_store.initialize()
        self.sdk = SdkStore(self.push_store)
        self.sdk.initialize()
        self.now = int(time.time())
        pairing = dict(PAIRING, access_token_saved_at=self.now)
        self.sdk.configure("account-a", pairing, SDK_TOKEN, self.now)
        self.push = FakePush()
        self.service = PushApi(self.push_store, self.push, sdk_enabled=True)

    def binding(self, account="account-a", installation="a" * 32, active=True):
        code = self.push_store.issue_pairing(account, "account", self.now)
        grant = self.push_store.claim_pairing(code, installation, self.now)
        identity = self.push_store.authenticate(grant["credential"])
        self.push_store.set_binding(identity, "T" * 100, True, True)
        if active:
            delivery = self.push_store.enqueue_test(identity, self.now)
            self.service.send_jobs([delivery])
            self.push_store.open_delivery(identity, delivery, self.now)
            self.push.calls.clear()
        return identity


class SdkStoreTests(StoreFixture, unittest.TestCase):
    def setUp(self):
        self.setup_store()

    def test_pairing_is_encrypted_and_status_never_contains_credentials(self):
        saved = self.sdk.read("account-a")
        self.assertEqual(saved["pairing"]["refresh_token"], PAIRING["refresh_token"])
        with self.push_store.transaction() as db:
            row = dict(db.execute("SELECT * FROM sdk_accounts").fetchone())
        self.assertNotIn(PAIRING["access_token"], json.dumps(row))
        self.assertNotIn(SDK_TOKEN, json.dumps(row))
        self.assertEqual(self.sdk.status("missing", self.now), {
            "sdkConfigured": False, "sdkState": "unconfigured", "sdkLastSeen": 0, "sdkReady": False})
        status = self.sdk.status("account-a", self.now)
        self.assertEqual(set(status), {"sdkConfigured", "sdkState", "sdkLastSeen", "sdkReady"})
        self.assertFalse(status["sdkReady"])

    def test_maker_token_is_not_accepted_as_pairing_and_hosts_are_restricted(self):
        with self.assertRaises(ValueError):
            self.sdk.configure("account-a", {"sdk_token": SDK_TOKEN}, SDK_TOKEN, self.now)
        invalid = dict(PAIRING, noise_host="attacker.example")
        with self.assertRaises(ValueError):
            self.sdk.configure("account-a", invalid, SDK_TOKEN, self.now)

    def test_one_receiver_lease_and_cas_rotation_do_not_overwrite_imports(self):
        self.assertIsNone(self.sdk.acquire("account-a", "owner-1", self.now))
        self.binding()
        version = self.sdk.acquire("account-a", "owner-1", self.now)
        self.assertEqual(version, 1)
        self.assertIsNone(self.sdk.acquire("account-a", "owner-2", self.now + 1))
        self.assertTrue(self.sdk.renew("account-a", "owner-1", version, self.now + 2))
        self.assertTrue(self.sdk.status("account-a", self.now + 2)["sdkReady"])
        rotated = dict(PAIRING, access_token="rotated-fixture")
        version = self.sdk.update_pairing("account-a", "owner-1", version, rotated, self.now + 3)
        self.assertEqual(version, 2)
        imported = dict(PAIRING, access_token="new-import-fixture")
        self.assertEqual(self.sdk.configure("account-a", imported, SDK_TOKEN, self.now + 4), 3)
        self.assertIsNone(self.sdk.update_pairing("account-a", "owner-1", version, rotated, self.now + 5))
        self.assertEqual(self.sdk.read("account-a")["pairing"]["access_token"], "new-import-fixture")
        self.assertFalse(self.sdk.renew("account-a", "owner-1", 2, self.now + 5))

    def test_expired_lease_and_stale_release_cannot_remove_a_new_receiver(self):
        self.binding()
        version = self.sdk.acquire("account-a", "owner-1", self.now)
        self.assertEqual(self.sdk.acquire("account-a", "owner-2", self.now + 61), version)
        self.sdk.release("account-a", "owner-1", version, self.now + 62)
        self.assertTrue(self.sdk.renew("account-a", "owner-2", version, self.now + 62))
        self.assertFalse(self.sdk.renew("account-a", "owner-1", version, self.now + 62))
        self.assertFalse(self.sdk.status("account-a", self.now + 123)["sdkReady"])

    def test_conversation_routes_require_valid_binding_and_stay_in_own_account(self):
        identity = self.binding()
        self.assertTrue(self.sdk.track_conversation(identity, "side-1", "https://muse.ai/chat/side-1", self.now))
        self.assertEqual(self.sdk.conversations("account-a")[1]["conversationId"], "side-1")
        self.assertEqual(self.sdk.conversations("account-b"), [{"conversationId": "main", "url": "https://muse.ai/"}])
        with self.assertRaises(Exception):
            self.sdk.track_conversation(identity, "side-1", "https://muse.ai/chat/side-2", self.now)
        revoked = dict(identity)
        self.push_store.set_binding(identity, "", False, False, revoke=True)
        self.assertFalse(self.sdk.track_conversation(revoked, "side-2", "https://muse.ai/chat/side-2", self.now))
        self.assertIsNone(self.sdk.acquire("account-a", "owner", self.now))
        self.assertTrue(self.sdk.configured("account-a"))

    def test_conversation_cap_is_enforced_and_existing_route_can_update(self):
        identity = self.binding()
        for index in range(64):
            name = "side-" + str(index)
            self.sdk.track_conversation(identity, name, "https://muse.ai/chat/" + name, self.now)
        with self.assertRaises(ValueError):
            self.sdk.track_conversation(identity, "extra", "https://muse.ai/chat/extra", self.now)
        self.assertTrue(self.sdk.track_conversation(identity, "side-0", "https://muse.ai/chat/side-0", self.now + 1))

    def test_durable_inbox_recovers_outbox_and_deduplicates_across_receiver_restarts(self):
        identity = self.binding()
        version = self.sdk.acquire("account-a", "owner", self.now)
        event = CompletionMapper("account-a", "main", "https://muse.ai/").feed(record(display_text="reply body"), self.now)
        self.assertTrue(self.sdk.stage_event("account-a", "owner", version, event, self.now))
        self.assertFalse(self.sdk.stage_event("account-a", "owner", version, event, self.now))
        restored = SdkStore(self.push_store)
        pending = restored.pending("account-a", self.now)
        self.assertEqual(pending[0]["preview"], "reply body")
        # Simulate a crash after enqueue, before complete. Recovery does not
        # create a second delivery for the same account/binding/reply.
        self.push_store.enqueue_reply(pending[0], pending[0]["preview"], self.now)
        _pump(self.service, restored, "account-a", self.now)
        self.assertEqual(restored.pending("account-a", self.now), [])
        with self.push_store.transaction() as db:
            rows = db.execute("SELECT id FROM push_deliveries WHERE is_test = 0").fetchall()
            sdk_event = dict(db.execute("SELECT * FROM sdk_events").fetchone())
        self.assertEqual(len(rows), 1)
        self.assertEqual(sdk_event["route"], "")
        self.assertEqual(sdk_event["preview"], "")
        self.assertFalse(self.sdk.stage_event("account-a", "owner", version, event, self.now + 1))
        # A second account's delivery cannot resolve the first account's link.
        other = self.binding("account-b", "b" * 32)
        self.assertIsNone(self.push_store.open_delivery(other, rows[0]["id"], self.now + 4))


class MapperTests(unittest.TestCase):
    def test_final_only_preserves_main_actual_id_and_exact_route(self):
        mapper = CompletionMapper("account", "main", "https://muse.ai/")
        self.assertIsNone(mapper.feed(record("delta.text_append", text="a" * 200), 1000))
        self.assertIsNone(mapper.feed(record("message.assistant", display_text_ready=False), 1000))
        event = mapper.feed(record(), 1000)
        self.assertEqual(event["conversationId"], "actual-main")
        self.assertEqual(event["url"], "https://muse.ai/")
        self.assertEqual(event["preview"], "a" * 120)
        self.assertIsNone(mapper.feed(record("message.assistant"), 1001))

    def test_user_cancel_error_wrong_chat_and_expired_rows_are_not_notified(self):
        for update in ({"role": "user"}, {"cancelled": True}, {"status": "failed"}, {"error": "error"}):
            mapper = CompletionMapper("account", "side", "https://muse.ai/chat/side")
            self.assertIsNone(mapper.feed(record(session="side", **update), 1000))
        mapper = CompletionMapper("account", "side", "https://muse.ai/chat/side")
        self.assertIsNone(mapper.feed(record(session="other"), 1000))
        self.assertIsNone(mapper.feed(record(session="side", finished_at=1), 1000))

    def test_transcript_and_payload_session_take_precedence_with_bounded_cache(self):
        mapper = CompletionMapper("account", "main", "https://muse.ai/")
        event = record(transcript={"messages": [{"id": "reply-1", "role": "assistant",
                        "content": [{"type": "text", "text": "answer\x00"}]}]})
        event["session_id"] = "wrong-top-level"
        self.assertEqual(mapper.feed(event, 1000)["preview"], "answer")
        for index in range(300):
            mapper.feed(record("delta.text_append", reply="reply-" + str(index), text="x" * 10000), 1000)
        self.assertLessEqual(len(mapper.text), 128)
        self.assertTrue(all(len(value) <= 4096 for value in mapper.text.values()))


class FakeSession:
    def __init__(self, events):
        self.events = events
        self.ready = asyncio.Event()
        self.closed = False
        self.subscriptions = []
        self.cancelled = []

    async def run(self, stop):
        try:
            self.ready.set()
            await stop.wait()
        finally:
            self.closed = True

    async def wait_transport_ready(self):
        await self.ready.wait()

    async def subscribe_chat(self, session_id=None, *, opened=None):
        self.subscriptions.append(session_id)
        opened.set()
        try:
            for event in self.events.get(session_id, []):
                yield deepcopy(event)
            await asyncio.Event().wait()
        finally:
            self.cancelled.append(session_id)


class ReceiverTests(StoreFixture, unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.setup_store()

    async def test_sdk_to_outbox_to_push_and_stop_cleans_all_subscriptions(self):
        identity = self.binding()
        self.sdk.track_conversation(identity, "side-1", "https://muse.ai/chat/side-1", self.now)
        fake = FakeSession({None: [record(display_text="main answer"), record("message.assistant", display_text="same")],
                            "side-1": [record(reply="side-reply", session="side-1", display_text="side answer")]})
        stop = asyncio.Event()
        task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, lambda _: fake))
        try:
            async def delivered():
                while len(self.push.calls) < 2:
                    await asyncio.sleep(0.05)
            await asyncio.wait_for(delivered(), 8)
            self.assertEqual(len(self.push.calls), 2)
            self.assertEqual(set(fake.subscriptions), {None, "side-1"})
            self.assertTrue(self.sdk.status("account-a", int(time.time()))["sdkReady"])
            with self.push_store.transaction() as db:
                delivery = db.execute("SELECT id FROM push_deliveries WHERE conversation_id = 'side-1'").fetchone()
            opened, _ = self.push_store.open_delivery(identity, delivery["id"], int(time.time()))
            self.assertEqual(opened["url"], "https://muse.ai/chat/side-1")
        finally:
            stop.set()
            await asyncio.wait_for(task, 5)
        self.assertTrue(fake.closed)
        self.assertEqual(set(fake.cancelled), {None, "side-1"})
        self.assertFalse(self.sdk.status("account-a", int(time.time()))["sdkReady"])

    async def test_no_binding_does_not_open_sdk_and_private_handler_rejects_http(self):
        stop = asyncio.Event()
        called = []
        def factory(configuration):
            called.append(configuration)
            return FakeSession({})
        task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, factory))
        await asyncio.sleep(0.08)
        stop.set()
        await asyncio.wait_for(task, 2)
        self.assertEqual(called, [])
        self.assertEqual(handler({"httpMethod": "POST"}, None), {"error": "private_entry_only"})

    async def test_side_404_keeps_main_subscription_alive(self):
        identity = self.binding()
        self.sdk.track_conversation(identity, "deleted-side", "https://muse.ai/chat/deleted-side", self.now)

        class SideMissing(FakeSession):
            async def subscribe_chat(self, session_id=None, *, opened=None):
                if session_id:
                    self.subscriptions.append(session_id)
                    raise ConnectionError("HTTP 404")
                async for value in super().subscribe_chat(session_id, opened=opened):
                    yield value

        fake = SideMissing({None: [record(display_text="main survives")]})
        stop = asyncio.Event()
        created = []
        def factory(configuration):
            created.append(configuration)
            return fake
        task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, factory))
        try:
            async def delivered():
                while not self.push.calls:
                    await asyncio.sleep(0.05)
            await asyncio.wait_for(delivered(), 8)
            self.assertEqual(len(created), 1)
            self.assertFalse(fake.closed)
            self.assertTrue(self.sdk.status("account-a", int(time.time()))["sdkReady"])
            self.assertEqual(fake.subscriptions.count(None), 1)
        finally:
            stop.set()
            await asyncio.wait_for(task, 5)
        self.assertTrue(fake.closed)

    async def test_one_completion_survives_first_database_write_failure_without_reconnect(self):
        self.binding()
        fake = FakeSession({None: [record(display_text="persist after recovery")]})
        stop = asyncio.Event()
        created = []
        attempts = []
        original = self.sdk.stage_event
        def temporarily_unavailable(*args):
            attempts.append(True)
            if len(attempts) == 1:
                raise OSError("temporary fixture storage outage")
            return original(*args)
        def factory(configuration):
            created.append(configuration)
            return fake
        with patch.object(self.sdk, "stage_event", side_effect=temporarily_unavailable):
            task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, factory))
            try:
                async def delivered():
                    while not self.push.calls:
                        await asyncio.sleep(0.05)
                await asyncio.wait_for(delivered(), 9)
                self.assertGreaterEqual(len(attempts), 2)
                self.assertEqual(len(created), 1)
                self.assertEqual(len(self.push.calls), 1)
                with self.push_store.transaction() as db:
                    self.assertEqual(db.execute("SELECT COUNT(*) AS total FROM sdk_events").fetchone()["total"], 1)
            finally:
                stop.set()
                await asyncio.wait_for(task, 5)
        self.assertTrue(fake.closed)

    async def test_stop_during_transport_handshake_is_bounded(self):
        self.binding()
        fake = FakeSession({})
        async def blocked_ready():
            await asyncio.Event().wait()
        fake.wait_transport_ready = blocked_ready
        stop = asyncio.Event()
        task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, lambda _: fake))
        await fake.ready.wait()
        stop.set()
        await asyncio.wait_for(task, 2)
        self.assertTrue(fake.closed)

    async def test_configuration_replacement_stops_old_transport_and_reloads_pairing(self):
        self.binding()
        sessions = []
        def factory(configuration):
            fake = FakeSession({})
            sessions.append(fake)
            return fake
        stop = asyncio.Event()
        with patch("sdk_receiver.LEASE_RENEW_SECONDS", 0.1):
            task = asyncio.create_task(run_receiver(self.service, self.sdk, "account-a", stop, factory))
            try:
                while not sessions or not sessions[0].subscriptions:
                    await asyncio.sleep(0.02)
                self.sdk.configure("account-a", dict(PAIRING, access_token="replacement"), SDK_TOKEN, int(time.time()))
                async def reopened():
                    while len(sessions) < 2:
                        await asyncio.sleep(0.05)
                await asyncio.wait_for(reopened(), 5)
                self.assertTrue(sessions[0].closed)
            finally:
                stop.set()
                await asyncio.wait_for(task, 5)
        self.assertTrue(all(item.closed for item in sessions))


class HandlerTests(unittest.TestCase):
    def test_timeout_budget_is_reserved_for_cleanup(self):
        class Context:
            def getRemainingTimeInMilliSeconds(self):
                return 30000
        self.assertEqual(handler({}, Context()), {"error": "timeout_too_short"})

    def test_timeout_budget_keeps_ninety_seconds_for_inflight_rotation(self):
        class Context:
            def getRemainingTimeInMilliSeconds(self):
                return 200000
        async def entry(seconds):
            return {"seconds": seconds}
        with patch("sdk_receiver._entry", side_effect=entry):
            self.assertEqual(handler({}, Context()), {"seconds": 110})


class OfficialContractTests(StoreFixture, unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.setup_store()

    async def test_real_official_link_session_and_refresh_contract(self):
        source = os.getenv("MUSE_SDK_SOURCE")
        if not source:
            self.skipTest("set MUSE_SDK_SOURCE to the pinned official linux/src")
        if os.name == "nt":
            self.skipTest("official Linux SDK imports fcntl; run the contract smoke on Linux")
        source = str(Path(source).resolve())
        sys.path.insert(0, source)
        self.addCleanup(lambda: sys.path.remove(source))
        from musegadget import muse_api
        from musegadget.link_client import LinkSession
        self.binding()
        version = self.sdk.acquire("account-a", "owner", self.now)
        configuration = self.sdk.read("account-a")
        lease = {"account": "account-a", "owner": "owner", "version": version, "lock": asyncio.Lock()}
        vms = [{"vm_id": "vm-fixture", "vm_auth_token": "vm-token-fixture", "vm_url": "wss://vm-fixture.example/",
                "is_default": True}]
        with patch.object(muse_api, "fetch_vms_with_status", return_value=(vms, 200)), patch.object(
            muse_api, "refresh_device_token", return_value=({"access_token": "new-access", "refresh_token": "new-refresh"}, 200)
        ) as refresh:
            session = await _official_session(self.sdk, lease, configuration, self.now, force_refresh=True)
        self.assertIsInstance(session, LinkSession)
        self.assertFalse(session._register_device)
        self.assertEqual(session._url, "wss://hatch.metaaivm.com/v1/noise?vm_id=vm-fixture")
        self.assertEqual(self.sdk.read("account-a")["pairing"]["refresh_token"], "new-refresh")
        refresh.assert_called_once_with(PAIRING["refresh_token"], PAIRING["node_id"], "https://api.muse.ai", SDK_TOKEN)
        opened = asyncio.Event()
        stream = session.subscribe_chat("side-1", opened=opened)
        await stream.aclose()
        self.assertTrue(callable(session.wait_transport_ready))
        self.assertTrue(callable(session.run))


if __name__ == "__main__":
    unittest.main()
