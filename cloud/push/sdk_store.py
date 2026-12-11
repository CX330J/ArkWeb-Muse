"""Encrypted SDK pairing, receiver ownership and a durable completion inbox.

Only the private administrative entry point configures account credentials.
HTTP clients can register a known conversation after binding authentication;
neither pairing credentials nor the SDK token are returned by that interface.
"""
import json
from pathlib import Path
import re

from storage import REPLY_TTL, TAP_TTL

SDK_LEASE_SECONDS = 60
MAX_CONVERSATIONS = 64
ID = re.compile(r"[A-Za-z0-9._:-]{1,128}")
NODE_ID = re.compile(r"[a-z]+-[0-9a-f]{6}")
SDK_TOKEN = re.compile(r"mgst_[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]")
API_ROOTS = ("", "https://api.muse.ai", "https://hatch-api.meta.ai")
NOISE_HOSTS = ("", "hatch.metaaivm.com")
STATES = {"idle", "connecting", "listening", "error", "disabled"}
ERRORS = {"", "sdk_missing", "auth_rejected", "connection_failed", "subscription_failed",
          "storage_failed", "configuration_changed", "lease_lost"}


def validate_pairing(pairing, sdk_token):
    if not isinstance(pairing, dict):
        raise ValueError("invalid SDK pairing")
    for name in ("access_token", "refresh_token"):
        value = pairing.get(name)
        if not isinstance(value, str) or not value.strip() or len(value) > 8192:
            raise ValueError("SDK pairing requires device credentials")
    if not isinstance(pairing.get("node_id"), str) or not NODE_ID.fullmatch(pairing["node_id"]):
        raise ValueError("SDK pairing requires its original node id")
    if pairing.get("api_url_v2", "") not in API_ROOTS or pairing.get("noise_host", "") not in NOISE_HOSTS:
        raise ValueError("SDK pairing names an unsupported server")
    stamp = pairing.get("access_token_saved_at", 0)
    if type(stamp) not in (int, float) or not 0 <= stamp < 10 ** 12:
        raise ValueError("invalid SDK credential timestamp")
    if not isinstance(sdk_token, str) or (sdk_token and not SDK_TOKEN.fullmatch(sdk_token)):
        raise ValueError("invalid SDK token")
    if len(json.dumps(pairing)) > 32768:
        raise ValueError("SDK pairing too large")


class SdkStore:
    def __init__(self, push_store):
        self.push = push_store

    def initialize(self):
        source = Path(__file__).with_name("sdk_schema.sql").read_text(encoding="utf-8")
        with self.push.transaction() as db:
            for statement in source.split(";"):
                if statement.strip():
                    db.execute(statement)

    def configure(self, account, pairing, sdk_token, now):
        """Import an already paired device; replacement invalidates older leases."""
        if not isinstance(account, str) or not ID.fullmatch(account):
            raise ValueError("invalid SDK account")
        validate_pairing(pairing, sdk_token)
        sealed = self.push.seal("sdk_pairing", account, json.dumps(pairing, separators=(",", ":")))
        token = self.push.seal("sdk_token", account, sdk_token)
        with self.push.transaction() as db:
            row = db.execute(
                """INSERT INTO sdk_accounts (account_id, node_id, pairing, sdk_token, updated_at)
                   VALUES (?, ?, ?, ?, ?) ON CONFLICT (account_id) DO UPDATE SET
                   node_id = excluded.node_id, pairing = excluded.pairing, sdk_token = excluded.sdk_token,
                   version = sdk_accounts.version + 1, enabled = 1, updated_at = excluded.updated_at,
                   lease_owner = '', lease_until = 0, state = 'idle', last_seen = 0, last_error = ''
                   RETURNING version""", (account, pairing["node_id"], sealed, token, now),
            ).fetchone()
            return row["version"]

    def configured(self, account):
        with self.push.transaction() as db:
            row = db.execute("SELECT enabled FROM sdk_accounts WHERE account_id = ?", (account,)).fetchone()
            return bool(row and row["enabled"])

    def status(self, account, now):
        with self.push.transaction() as db:
            row = db.execute(
                "SELECT enabled, state, lease_until, last_seen FROM sdk_accounts WHERE account_id = ?",
                (account,),
            ).fetchone()
        if row is None:
            return {"sdkConfigured": False, "sdkState": "unconfigured", "sdkLastSeen": 0, "sdkReady": False}
        ready = bool(row["enabled"] and row["state"] == "listening" and row["lease_until"] > now
                     and row["last_seen"] >= now - SDK_LEASE_SECONDS)
        state = row["state"]
        if state in ("connecting", "listening") and row["lease_until"] <= now:
            state = "idle"
        return {"sdkConfigured": bool(row["enabled"]), "sdkState": state,
                "sdkLastSeen": row["last_seen"], "sdkReady": ready}

    def read(self, account):
        """Internal receiver API. Never expose this through an HTTP response."""
        with self.push.transaction() as db:
            row = db.execute("SELECT * FROM sdk_accounts WHERE account_id = ? AND enabled = 1", (account,)).fetchone()
        if row is None:
            return None
        return {"account": account, "pairing": json.loads(self.push.unseal("sdk_pairing", account, row["pairing"])),
                "sdk_token": self.push.unseal("sdk_token", account, row["sdk_token"]), "version": row["version"]}

    @staticmethod
    def _has_bindings(db, account):
        return db.execute(
            """SELECT 1 FROM push_bindings WHERE account_id = ? AND scope = 'account'
               AND state IN ('testing', 'active') AND token <> '' LIMIT 1""", (account,),
        ).fetchone() is not None

    def eligible(self, account):
        with self.push.transaction() as db:
            return self._has_bindings(db, account)

    def track_conversation(self, identity, conversationId, url, now):
        """An authenticated binding can register only its own account's known chat."""
        if not isinstance(conversationId, str) or not ID.fullmatch(conversationId):
            raise ValueError("invalid SDK conversation")
        # Share the gateway's exact allowlist; do not invent routes from ids.
        from sdk_api import conversation_route
        route = conversation_route(url, conversationId)
        account = identity["account_id"]
        key = account + ":" + conversationId
        with self.push.transaction() as db:
            binding = self.push._authorized_binding(db, identity, lock=True)
            if (binding is None or binding["account_id"] != account or
                    binding["scope"] != "account" or binding["state"] == "off"):
                return False
            query = "SELECT account_id FROM sdk_accounts WHERE account_id = ?"
            if self.push.postgres:
                query += " FOR UPDATE"
            # Lock the account when configured so concurrent registrations respect the cap.
            if db.execute(query, (account,)).fetchone() is None:
                return False
            current = db.execute("SELECT 1 FROM sdk_conversations WHERE account_id = ? AND conversation_id = ?",
                                 (account, conversationId)).fetchone()
            count = db.execute("SELECT COUNT(*) AS total FROM sdk_conversations WHERE account_id = ?",
                               (account,)).fetchone()["total"]
            if current is None and count >= MAX_CONVERSATIONS:
                raise ValueError("SDK conversation limit reached")
            db.execute(
                """INSERT INTO sdk_conversations VALUES (?, ?, ?, ?) ON CONFLICT (account_id, conversation_id)
                   DO UPDATE SET route = excluded.route, updated_at = excluded.updated_at""",
                (account, conversationId, self.push.seal("sdk_route", key, route), now),
            )
        return True

    def conversations(self, account):
        with self.push.transaction() as db:
            rows = db.execute("SELECT conversation_id, route FROM sdk_conversations WHERE account_id = ? ORDER BY updated_at DESC",
                              (account,)).fetchall()
        result = [{"conversationId": row["conversation_id"],
                   "url": self.push.unseal("sdk_route", account + ":" + row["conversation_id"], row["route"])}
                  for row in rows]
        if not any(item["conversationId"] == "main" for item in result):
            result.insert(0, {"conversationId": "main", "url": "https://muse.ai/"})
        return result

    def acquire(self, account, owner, now):
        with self.push.transaction() as db:
            if not self._has_bindings(db, account):
                return None
            row = db.execute(
                """UPDATE sdk_accounts SET lease_owner = ?, lease_until = ?, state = 'connecting', last_error = ''
                   WHERE account_id = ? AND enabled = 1 AND (lease_until <= ? OR lease_owner = ?)
                   RETURNING version""", (owner, now + SDK_LEASE_SECONDS, account, now, owner),
            ).fetchone()
            return row["version"] if row else None

    def renew(self, account, owner, version, now, state="listening", error=""):
        if state not in STATES or error not in ERRORS:
            raise ValueError("invalid SDK receiver status")
        with self.push.transaction() as db:
            if not self._has_bindings(db, account):
                return False
            result = db.execute(
                """UPDATE sdk_accounts SET lease_until = ?, state = ?, last_error = ?,
                   last_seen = CASE WHEN ? = 'listening' THEN ? ELSE last_seen END
                   WHERE account_id = ? AND lease_owner = ? AND version = ? AND lease_until > ? AND enabled = 1""",
                (now + SDK_LEASE_SECONDS, state, error, state, now, account, owner, version, now),
            )
            return bool(result.rowcount)

    def release(self, account, owner, version, now, error=""):
        if error not in ERRORS:
            raise ValueError("invalid SDK receiver error")
        with self.push.transaction() as db:
            db.execute(
                """UPDATE sdk_accounts SET lease_owner = '', lease_until = 0, state = ?, last_error = ?
                   WHERE account_id = ? AND lease_owner = ? AND version = ?""",
                ("error" if error else "idle", error, account, owner, version),
            )

    def update_pairing(self, account, owner, version, pairing, now):
        """CAS rotation never overwrites a newly imported account configuration."""
        validate_pairing(pairing, "")
        sealed = self.push.seal("sdk_pairing", account, json.dumps(pairing, separators=(",", ":")))
        with self.push.transaction() as db:
            row = db.execute(
                """UPDATE sdk_accounts SET pairing = ?, version = version + 1, updated_at = ?
                   WHERE account_id = ? AND node_id = ? AND version = ? AND lease_owner = ?
                   AND lease_until > ? AND enabled = 1 RETURNING version""",
                (sealed, now, account, pairing["node_id"], version, owner, now),
            ).fetchone()
            return row["version"] if row else None

    def stage_event(self, account, owner, version, event, now):
        key = account + ":" + event["conversationId"] + ":" + event["replyId"]
        with self.push.transaction() as db:
            query = """SELECT 1 FROM sdk_accounts WHERE account_id = ? AND version = ? AND lease_owner = ?
                       AND lease_until > ? AND enabled = 1"""
            if self.push.postgres:
                query += " FOR UPDATE"
            lease = db.execute(query, (account, version, owner, now)).fetchone()
            if lease is None or not self._has_bindings(db, account):
                return None
            added = db.execute(
                """INSERT INTO sdk_events (account_id, conversation_id, reply_id, finished_at, route, preview, created_at)
                   VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (account_id, conversation_id, reply_id) DO NOTHING""",
                (account, event["conversationId"], event["replyId"], event["finishedAt"],
                 self.push.seal("sdk_event_route", key, event["url"]),
                 self.push.seal("sdk_event_preview", key, event.get("preview", "")), now),
            )
            return bool(added.rowcount)

    def pending(self, account, now, limit=32):
        with self.push.transaction() as db:
            db.execute("UPDATE sdk_events SET delivered = 1, route = '', preview = '' WHERE account_id = ? AND finished_at < ?",
                       (account, now - REPLY_TTL))
            db.execute("DELETE FROM sdk_events WHERE account_id = ? AND created_at < ?", (account, now - TAP_TTL))
            rows = db.execute(
                """SELECT * FROM sdk_events WHERE account_id = ? AND delivered = 0
                   ORDER BY created_at LIMIT ?""", (account, limit),
            ).fetchall()
        result = []
        for row in rows:
            key = account + ":" + row["conversation_id"] + ":" + row["reply_id"]
            result.append({"accountId": account, "conversationId": row["conversation_id"], "replyId": row["reply_id"],
                           "type": "reply.completed", "finishedAt": row["finished_at"],
                           "url": self.push.unseal("sdk_event_route", key, row["route"]),
                           "preview": self.push.unseal("sdk_event_preview", key, row["preview"])})
        return result

    def complete(self, event):
        with self.push.transaction() as db:
            db.execute(
                """UPDATE sdk_events SET delivered = 1, route = '', preview = ''
                   WHERE account_id = ? AND conversation_id = ? AND reply_id = ?""",
                (event["accountId"], event["conversationId"], event["replyId"]),
            )
