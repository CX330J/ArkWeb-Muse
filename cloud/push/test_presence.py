"""Local-first delivery and takeover tests against the real durable outbox."""
from concurrent.futures import ThreadPoolExecutor
import unittest

from huawei import PushFailure
from storage import PushStore, LOCAL_REPLY_GRACE, LOCAL_RECEIPT_GRACE
import test_push as fixtures


class PresenceTests(unittest.TestCase):
    setUp = fixtures.PushTests.setUp
    call = fixtures.PushTests.call
    claim = fixtures.PushTests.claim
    enable = fixtures.PushTests.enable
    activate = fixtures.PushTests.activate
    open_path = staticmethod(fixtures.PushTests.open_path)
    event = fixtures.PushTests.event
    dispatch_ready = fixtures.PushTests.dispatch_ready

    def presence(self, path, credential, *, lease="c" * 32, ttl=90, handled=None):
        data = {"leaseId": lease, "ttlSeconds": ttl}
        if handled is not None:
            data["handled"] = handled
        return self.call("POST", path + "/presence", credential, data)

    def local_claim(self, path, credential, *, lease="e" * 32, ttl=15, reply="reply-1"):
        return self.call("POST", path + "/local-claims", credential,
                         {"leaseId": lease, "ttlSeconds": ttl, "conversationId": "side-123", "replyId": reply})

    def start(self):
        path, credential, binding = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.assertEqual(self.presence(path, credential)[0], 200)
        return path, credential, binding

    def acknowledgement(self, reply="reply-1", conversation="side-123"):
        return {"conversationId": conversation, "replyId": reply}

    def deliveries(self):
        with self.store.transaction() as db:
            return [dict(row) for row in db.execute(
                "SELECT * FROM push_deliveries WHERE is_test = 0 ORDER BY id"
            ).fetchall()]

    def test_live_local_delivery_defers_and_expiry_takes_over_without_shutdown(self):
        self.start()
        self.assertEqual(self.event()[1]["queued"], 1)
        self.assertEqual(self.push.calls, [])
        self.assertEqual(self.deliveries()[0]["attempts"], 0)
        self.assertEqual(self.store.due(self.now + 89), [])
        # A separate FunctionGraph process sees the durable state, not an
        # in-process heartbeat cache.
        self.api.store = PushStore(self.store.dsn, bytes(32), sqlite_fixture=not self.store.postgres)
        self.now += 90
        self.api.send_jobs(self.api.store.due(self.now))
        self.assertEqual(len(self.push.calls), 1)
        self.assertFalse(self.push.calls[0][-1]["test"])

    def test_local_success_after_or_before_event_prevents_cloud_duplicate(self):
        path, credential, _ = self.start()
        self.event()
        self.assertEqual(self.presence(path, credential, handled=self.acknowledgement())[0], 200)
        self.assertEqual(self.presence(path, credential, handled=self.acknowledgement("reply-2"))[0], 200)
        self.event(reply="reply-2")
        self.event(reply="reply-2")
        self.now += 100
        self.api.send_jobs(self.store.due(self.now))
        self.assertEqual(self.push.calls, [])
        self.assertEqual(len(self.deliveries()), 2)
        self.assertTrue(all(row["state"] == "cancelled" and row["route"] == "" and row["preview"] == ""
                            for row in self.deliveries()))

    def test_release_wakes_only_its_lease_and_stale_release_cannot_end_new_generation(self):
        path, credential, _ = self.start()
        self.event()
        _, state = self.presence(path, credential, lease="d" * 32)
        self.assertFalse(state["localActive"])
        self.presence(path, credential, ttl=0)
        _, state = self.presence(path, credential, lease="d" * 32)
        self.assertTrue(state["localActive"])
        _, state = self.presence(path, credential, ttl=0)
        self.assertFalse(state["released"])
        self.assertFalse(state["localActive"])
        self.assertTrue(self.presence(path, credential, lease="d" * 32)[1]["localActive"])
        self.assertEqual(self.push.calls, [])
        _, state = self.presence(path, credential, lease="d" * 32, ttl=0)
        self.assertTrue(state["released"])
        self.assertFalse(state["localActive"])
        self.dispatch_ready()
        self.assertEqual(len(self.push.calls), 1)

    def test_refresh_does_not_drop_pending_reply_or_wait_until_reply_expiry(self):
        path, credential, _ = self.start()
        self.event()
        self.now += 60
        self.presence(path, credential)
        self.assertEqual(self.store.due(self.now), [])
        self.now += LOCAL_REPLY_GRACE - 60
        self.api.send_jobs(self.store.due(self.now))
        self.assertEqual(len(self.push.calls), 1)
        self.assertLess(self.now, self.deliveries()[0]["expires_at"])

    def test_lease_rechecks_pending_provider_retry(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.push.failure = PushFailure("transport timeout", retryable=True)
        self.event()
        self.dispatch_ready()
        self.assertEqual(len(self.push.calls), 1)
        self.presence(path, credential)
        self.now += 5
        # Even a previously returned job ID cannot bypass the new local lease.
        self.api.send_jobs([self.deliveries()[0]["id"]])
        self.assertEqual(len(self.push.calls), 1)
        self.assertEqual(self.deliveries()[0]["attempts"], 1)
        self.push.failure = None
        self.presence(path, credential, ttl=0)
        self.assertEqual(len(self.push.calls), 2)

    def test_account_and_installation_receipts_are_isolated(self):
        path, credential, _ = self.start()
        _, _, other_binding = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_B)
        _, _, other_account = self.activate(fixtures.ACCOUNT_B, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.presence(path, credential, handled=self.acknowledgement())
        self.event()
        self.event(account=fixtures.ACCOUNT_B)
        self.dispatch_ready()
        self.assertCountEqual([call[1] for call in self.push.calls], [other_binding, other_account])
        self.assertEqual(self.presence("/v1/push-bindings/" + fixtures.INSTALL_B, credential)[0], 404)

    def test_disable_clears_local_state_and_rotated_credentials_cannot_ack(self):
        path, credential, binding = self.start()
        self.presence(path, credential, handled=self.acknowledgement())
        stale = self.store.authenticate(credential)
        self.call("DELETE", path, credential)
        self.assertEqual(self.presence(path, credential)[0], 401)
        self.assertIsNone(self.store.set_presence(stale, "c" * 32, 90, None, self.now))
        with self.store.transaction() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) AS n FROM push_presence").fetchone()["n"], 0)
            self.assertEqual(db.execute("SELECT COUNT(*) AS n FROM push_receipts").fetchone()["n"], 0)
        self.now += 1
        _, replacement, same_binding = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.assertEqual(same_binding, binding)
        self.assertNotEqual(replacement, credential)
        self.push.calls.clear()
        self.event()
        self.dispatch_ready()
        self.assertEqual(len(self.push.calls), 1)

    def test_test_notification_ignores_local_lease(self):
        path, credential, _ = self.claim(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.enable(path, credential)
        self.presence(path, credential)
        self.assertEqual(self.call("POST", path + "/test", credential)[0], 202)
        self.assertEqual(len(self.push.calls), 1)
        self.assertTrue(self.push.calls[0][-1]["test"])

    def test_ack_event_race_is_transactional_and_idempotent(self):
        path, credential, _ = self.start()
        with ThreadPoolExecutor(max_workers=4) as executor:
            calls = [executor.submit(self.event) for _ in range(3)]
            calls.append(executor.submit(self.presence, path, credential, handled=self.acknowledgement()))
            for call in calls:
                self.assertIn(call.result()[0], (200, 202))
        self.presence(path, credential, ttl=0)
        self.assertEqual(self.push.calls, [])
        self.assertEqual(len(self.deliveries()), 1)

    def test_validation_rejects_unbounded_or_malformed_presence(self):
        path, credential, _ = self.start()
        for ttl in (True, 1, -1, 91, "90"):
            self.assertEqual(self.presence(path, credential, ttl=ttl)[0], 400)
        self.assertEqual(self.presence(path, credential, lease="wrong")[0], 400)
        self.assertEqual(self.presence(path, credential, handled=[])[0], 400)
        self.assertEqual(self.presence(path, credential, handled={"conversationId": "side-123"})[0], 400)
        self.assertEqual(self.call("GET", path + "/presence", credential)[0], 404)
        self.assertEqual(self.presence(path, "")[0], 401)

    def test_local_ack_preserves_a_card_route_after_ambiguous_provider_timeout(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.push.failure = PushFailure("transport timeout", retryable=True)
        self.event()
        self.dispatch_ready()
        job = self.push.calls[0][2]
        self.presence(path, credential, handled=self.acknowledgement())
        self.assertEqual(self.deliveries()[0]["state"], "cancelled")
        # Card taps remain valid after receipt expiry; disabled bindings still
        # invalidate the route through the original binding checks.
        self.now += 601
        self.store.due(self.now)
        status, body = self.call("POST", self.open_path(job), credential)
        self.assertEqual(status, 200)
        self.assertEqual(body["url"], fixtures.SESSION_URL)
        self.call("PUT", path, credential, {"enabled": False})
        self.enable(path, credential)
        self.assertEqual(self.call("POST", self.open_path(job), credential)[0], 404)

    def test_without_lease_receipt_grace_prevents_event_ack_race(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.event()
        self.assertEqual(self.push.calls, [])
        job = self.deliveries()[0]["id"]
        self.now += LOCAL_RECEIPT_GRACE - 1
        self.api.send_jobs([job])
        self.assertEqual(self.push.calls, [])
        self.presence(path, credential, ttl=0, handled=self.acknowledgement())
        self.dispatch_ready(1)
        self.assertEqual(self.push.calls, [])
        self.event(reply="second")
        self.dispatch_ready(LOCAL_RECEIPT_GRACE - 1)
        self.assertEqual(self.push.calls, [])
        self.dispatch_ready(1)
        self.assertEqual(len(self.push.calls), 1)

    def test_local_claim_before_sdk_event_blocks_cloud_and_success_receipt_prevents_replay(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        status, claimed = self.local_claim(path, credential)
        self.assertEqual(status, 200)
        self.assertTrue(claimed["localAllowed"])
        self.event()
        self.dispatch_ready()
        self.assertEqual(self.push.calls, [])
        job = self.deliveries()[0]["id"]
        self.api.send_jobs([job])
        self.assertEqual(self.push.calls, [])
        self.presence(path, credential, lease="e" * 32, ttl=0, handled=self.acknowledgement())
        self.assertFalse(self.local_claim(path, credential)[1]["localAllowed"])
        self.dispatch_ready(20)
        self.assertEqual(self.push.calls, [])
        with self.store.transaction() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) AS n FROM push_local_claims").fetchone()["n"], 0)

    def test_local_crash_claim_expires_without_receipt_and_cloud_takes_over(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.event()
        _, first = self.local_claim(path, credential)
        self.now += 10
        _, retried = self.local_claim(path, credential)
        self.assertEqual(retried["leaseExpiresAt"], first["leaseExpiresAt"])
        self.assertFalse(self.local_claim(path, credential, lease="f" * 32)[1]["localAllowed"])
        self.api.send_jobs(self.store.due(self.now))
        self.assertEqual(self.push.calls, [])
        self.dispatch_ready(5)
        self.assertEqual(len(self.push.calls), 1)
        self.assertFalse(self.local_claim(path, credential)[1]["localAllowed"])

    def test_failed_local_publisher_release_wakes_cloud_but_stale_owner_cannot_release(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.local_claim(path, credential)
        self.event()
        self.now += 3
        self.local_claim(path, credential, lease="f" * 32, ttl=0)
        self.assertEqual(self.push.calls, [])
        self.local_claim(path, credential, ttl=0)
        self.assertEqual(len(self.push.calls), 1)

    def test_provider_inflight_claim_is_denied_before_local_publication(self):
        import threading
        from unittest.mock import patch
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.event()
        self.now += 3
        began, released = threading.Event(), threading.Event()
        original = self.push.send

        def blocked_send(*args, **options):
            began.set()
            self.assertTrue(released.wait(5))
            original(*args, **options)

        with patch.object(self.push, "send", side_effect=blocked_send), ThreadPoolExecutor() as pool:
            sent = pool.submit(self.api.send_jobs, self.store.due(self.now))
            try:
                self.assertTrue(began.wait(5))
                self.assertFalse(self.local_claim(path, credential)[1]["localAllowed"])
            finally:
                released.set()
            sent.result()
        self.assertEqual(len(self.push.calls), 1)

    def test_provider_ambiguous_cancelled_attempt_never_grants_a_duplicate_local_card(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        self.push.calls.clear()
        self.push.failure = PushFailure("ambiguous response")
        self.event()
        self.dispatch_ready()
        self.assertEqual(self.deliveries()[0]["state"], "cancelled")
        self.assertFalse(self.local_claim(path, credential)[1]["localAllowed"])

    def test_presence_older_generation_cannot_replace_active_newer_lease(self):
        path, credential, _ = self.start()
        self.presence(path, credential, ttl=0)
        _, current = self.presence(path, credential, lease="d" * 32)
        self.now += 5
        _, stale = self.presence(path, credential)
        self.assertFalse(stale["localActive"])
        self.assertEqual(stale["leaseExpiresAt"], current["leaseExpiresAt"])
        self.assertTrue(self.presence(path, credential, lease="d" * 32, ttl=0)[1]["released"])

    def test_local_claim_validates_duration_and_installation_authority(self):
        path, credential, _ = self.start()
        for ttl in (True, 1, 90, "15"):
            self.assertEqual(self.local_claim(path, credential, ttl=ttl)[0], 400)
        self.assertEqual(self.local_claim(path, credential, lease="bad")[0], 400)
        self.assertEqual(self.local_claim("/v1/push-bindings/" + fixtures.INSTALL_B, credential)[0], 404)
        self.assertEqual(self.local_claim(path, "")[0], 401)

    def test_local_claim_response_reports_server_remaining_time_on_idempotent_retry(self):
        path, credential, _ = self.activate(fixtures.ACCOUNT_A, fixtures.INSTALL_A)
        status, first = self.local_claim(path, credential)
        self.assertEqual(status, 200)
        self.assertEqual(first["leaseRemainingSeconds"], 15)
        self.now += 14
        status, retry = self.local_claim(path, credential)
        self.assertEqual(status, 200)
        self.assertTrue(retry["localAllowed"])
        self.assertEqual(retry["leaseExpiresAt"], first["leaseExpiresAt"])
        self.assertEqual(retry["leaseRemainingSeconds"], 1)
        _, released = self.local_claim(path, credential, ttl=0)
        self.assertFalse(released["localAllowed"])
        self.assertEqual(released["leaseRemainingSeconds"], 0)
        self.event()
        self.dispatch_ready()
        _, attempted = self.local_claim(path, credential)
        self.assertFalse(attempted["localAllowed"])
        self.assertEqual(attempted["leaseRemainingSeconds"], 0)


if __name__ == "__main__":
    unittest.main()
