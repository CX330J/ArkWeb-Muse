"""Durable per-account bindings and delivery outbox."""
import base64
from contextlib import contextmanager
import hashlib
from pathlib import Path
import secrets
import sqlite3

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

MAX_ATTEMPTS = 4
REPLY_TTL = 600
TAP_TTL = 7 * 86400
TEST_COOLDOWN = 60
LOCAL_LEASE_TTL = 90
# A healthy process normally acknowledges a reply immediately. If its WebView
# stops receiving while heartbeats continue, the outbox still has a deadline.
LOCAL_REPLY_GRACE = 90
LOCAL_RECEIPT_GRACE = 3
LOCAL_CLAIM_TTL = 15


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


class Connection:
    def __init__(self, native, postgres):
        self.native = native
        self.postgres = postgres

    def execute(self, sql, args=()):
        return self.native.execute(sql.replace("?", "%s") if self.postgres else sql, args)


class PushStore:
    def __init__(self, dsn, data_key, *, sqlite_fixture=False):
        if not dsn:
            raise ValueError("a PostgreSQL DSN is required")
        if len(data_key) != 32:
            raise ValueError("a 32-byte push data key is required")
        self.dsn = dsn
        self.postgres = not sqlite_fixture
        self.cipher = AESGCM(data_key)

    @contextmanager
    def transaction(self):
        if self.postgres:
            import psycopg
            from psycopg.rows import dict_row
            native = psycopg.connect(self.dsn, connect_timeout=4, row_factory=dict_row)
        else:
            native = sqlite3.connect(self.dsn, timeout=4)
            native.row_factory = sqlite3.Row
            native.execute("PRAGMA foreign_keys = ON")
            native.execute("BEGIN IMMEDIATE")
        try:
            yield Connection(native, self.postgres)
            native.commit()
        except BaseException:
            native.rollback()
            raise
        finally:
            native.close()

    def initialize(self):
        with self.transaction() as db:
            for filename in ("schema.sql", "notify_schema.sql"):
                schema = Path(__file__).with_name(filename).read_text(encoding="utf-8")
                for statement in schema.split(";"):
                    if statement.strip():
                        db.execute(statement)
            from notify_store import ensure_notify_outbox_columns, ensure_notify_presence_columns
            ensure_notify_presence_columns(db, self.postgres)
            ensure_notify_outbox_columns(db, self.postgres)

    def seal(self, field, key, value):
        if not value:
            return ""
        nonce = secrets.token_bytes(12)
        cipher = self.cipher.encrypt(nonce, value.encode(), (field + ":" + key).encode())
        return base64.urlsafe_b64encode(nonce + cipher).decode("ascii")

    def unseal(self, field, key, value):
        if not value:
            return ""
        data = base64.urlsafe_b64decode(value)
        return self.cipher.decrypt(data[:12], data[12:], (field + ":" + key).encode()).decode()

    def issue_pairing(self, account, scope, now):
        code = secrets.token_urlsafe(24)
        with self.transaction() as db:
            db.execute(
                "INSERT INTO push_pairings VALUES (?, ?, ?, ?)",
                (digest(code), account, scope, now + 600),
            )
        return code

    def claim_pairing(self, code, installation, now):
        credential = secrets.token_urlsafe(32)
        binding_id = secrets.token_hex(16)
        with self.transaction() as db:
            grant = db.execute(
                "DELETE FROM push_pairings WHERE code_hash = ? AND expires_at >= ? RETURNING account_id, scope",
                (digest(code), now),
            ).fetchone()
            if grant is None:
                return None
            binding = db.execute(
                """INSERT INTO push_bindings (id, account_id, installation_id, credential_hash, scope)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT (account_id, installation_id) DO UPDATE
                   SET credential_hash = excluded.credential_hash, scope = excluded.scope,
                       token = '', preview = 0, state = 'off', active_at = 0, test_at = 0
                   WHERE push_bindings.state = 'off'
                   RETURNING id""",
                (binding_id, grant["account_id"], installation, digest(credential), grant["scope"]),
            ).fetchone()
            if binding is None:
                return None
            self._cancel_binding_deliveries(db, binding["id"])
            self._clear_local_state(db, binding["id"])
        return {"credential": credential, "pushProfileId": binding["id"]}

    def authenticate(self, credential):
        with self.transaction() as db:
            row = db.execute(
                "SELECT id, account_id, installation_id, credential_hash FROM push_bindings WHERE credential_hash = ?",
                (digest(credential),),
            ).fetchone()
        return dict(row) if row else None

    def _read_binding(self, db, binding_id, *, lock=False):
        query = "SELECT * FROM push_bindings WHERE id = ?"
        if lock and self.postgres:
            query += " FOR UPDATE"
        return db.execute(query, (binding_id,)).fetchone()

    def _authorized_binding(self, db, identity, *, lock=False):
        row = self._read_binding(db, identity["id"], lock=lock)
        if row is None or row["credential_hash"] != identity["credential_hash"]:
            return None
        return row

    @staticmethod
    def _cancel_binding_deliveries(db, binding_id):
        db.execute(
            """UPDATE push_deliveries SET state = 'cancelled', preview = '', route = ''
               WHERE binding_id = ?""", (binding_id,),
        )

    @staticmethod
    def _clear_local_state(db, binding_id):
        db.execute("DELETE FROM push_presence WHERE binding_id = ?", (binding_id,))
        db.execute("DELETE FROM push_receipts WHERE binding_id = ?", (binding_id,))
        db.execute("DELETE FROM push_local_claims WHERE binding_id = ?", (binding_id,))

    def claim_local(self, identity, lease_id, conversation, reply, ttl, now):
        """Atomically choose local publication before a provider attempt starts."""
        if ttl not in (0, LOCAL_CLAIM_TTL):
            raise ValueError("invalid local claim duration")
        binding_id = identity["id"]
        with self.transaction() as db:
            binding = self._authorized_binding(db, identity, lock=True)
            if binding is None or binding["state"] != "active" or binding["scope"] != "account":
                return None
            if ttl == 0:
                db.execute(
                    """DELETE FROM push_local_claims WHERE binding_id = ? AND conversation_id = ?
                       AND reply_id = ? AND lease_id = ?""", (binding_id, conversation, reply, lease_id),
                )
                return {"localAllowed": False, "leaseExpiresAt": 0}
            receipt = db.execute(
                """SELECT 1 FROM push_receipts WHERE binding_id = ? AND conversation_id = ?
                   AND reply_id = ? AND expires_at > ?""", (binding_id, conversation, reply, now),
            ).fetchone()
            delivery = db.execute(
                """SELECT attempts, state FROM push_deliveries WHERE binding_id = ? AND conversation_id = ?
                   AND reply_id = ? AND is_test = 0""", (binding_id, conversation, reply),
            ).fetchone()
            # Even a cancelled provider attempt may have displayed a card before
            # its timeout. Do not give a second local publisher that uncertainty.
            if receipt or delivery and delivery["attempts"] > 0:
                return {"localAllowed": False, "leaseExpiresAt": 0}
            claim = db.execute(
                """SELECT lease_id, expires_at FROM push_local_claims WHERE binding_id = ?
                   AND conversation_id = ? AND reply_id = ?""", (binding_id, conversation, reply),
            ).fetchone()
            if claim and claim["expires_at"] > now:
                # Retrying the same request is idempotent; it cannot extend the
                # original 15-second deadline while a local callback is stuck.
                return {"localAllowed": claim["lease_id"] == lease_id,
                        "leaseExpiresAt": claim["expires_at"]}
            expires = now + ttl
            db.execute(
                """INSERT INTO push_local_claims (binding_id, conversation_id, reply_id, lease_id, expires_at)
                   VALUES (?, ?, ?, ?, ?) ON CONFLICT (binding_id, conversation_id, reply_id)
                   DO UPDATE SET lease_id = excluded.lease_id, expires_at = excluded.expires_at""",
                (binding_id, conversation, reply, lease_id, expires),
            )
            return {"localAllowed": True, "leaseExpiresAt": expires}

    def set_presence(self, identity, lease_id, ttl, handled, now):
        """Renew local delivery, release only its own generation, and record ACKs."""
        if ttl not in (0, LOCAL_LEASE_TTL):
            raise ValueError("invalid local lease duration")
        binding_id = identity["id"]
        with self.transaction() as db:
            binding = self._authorized_binding(db, identity, lock=True)
            if binding is None or binding["state"] == "off":
                return None
            released = False
            if ttl:
                db.execute(
                    """INSERT INTO push_presence (binding_id, lease_id, expires_at) VALUES (?, ?, ?)
                       ON CONFLICT (binding_id) DO UPDATE
                       SET lease_id = excluded.lease_id, expires_at = excluded.expires_at
                       WHERE push_presence.lease_id = excluded.lease_id OR push_presence.expires_at <= ?""",
                    (binding_id, lease_id, now + ttl, now),
                )
            else:
                released = bool(db.execute(
                    "DELETE FROM push_presence WHERE binding_id = ? AND lease_id = ?",
                    (binding_id, lease_id),
                ).rowcount)
            if handled:
                conversation, reply = handled["conversationId"], handled["replyId"]
                db.execute(
                    """INSERT INTO push_receipts (binding_id, conversation_id, reply_id, expires_at)
                       VALUES (?, ?, ?, ?) ON CONFLICT (binding_id, conversation_id, reply_id)
                       DO UPDATE SET expires_at = excluded.expires_at""",
                    (binding_id, conversation, reply, now + REPLY_TTL),
                )
                # Preserve attempted routes: a provider timeout can still have
                # produced a visible card, whose tap must remain valid.
                db.execute(
                    """UPDATE push_deliveries SET state = 'cancelled', preview = '',
                       route = CASE WHEN attempts > 0 THEN route ELSE '' END
                       WHERE binding_id = ? AND conversation_id = ? AND reply_id = ?
                       AND is_test = 0 AND state IN ('queued', 'sending')""",
                    (binding_id, conversation, reply),
                )
                db.execute(
                    """DELETE FROM push_local_claims WHERE binding_id = ? AND conversation_id = ? AND reply_id = ?""",
                    (binding_id, conversation, reply),
                )
            presence = db.execute("SELECT lease_id, expires_at FROM push_presence WHERE binding_id = ?",
                                  (binding_id,)).fetchone()
            expires = presence["expires_at"] if presence else 0
            return {"leaseExpiresAt": expires, "localActive": expires > now and presence["lease_id"] == lease_id,
                    "acknowledged": handled is not None, "released": released}

    def binding(self, identity):
        with self.transaction() as db:
            return self._authorized_binding(db, identity)

    def set_binding(self, identity, token, preview, enabled, *, revoke=False):
        binding_id = identity["id"]
        with self.transaction() as db:
            current = self._authorized_binding(db, identity, lock=True)
            if current is None:
                return None
            if enabled:
                sealed = current["token"]
                if self.unseal("token", binding_id, sealed) != token:
                    sealed = self.seal("token", binding_id, token)
                db.execute(
                    """UPDATE push_bindings SET token = ?, preview = ?,
                       state = CASE WHEN state = 'off' THEN 'testing' ELSE state END
                       WHERE id = ?""", (sealed, int(preview), binding_id),
                )
                if not preview and current["preview"]:
                    db.execute("UPDATE push_deliveries SET preview = '' WHERE binding_id = ? AND is_test = 0",
                               (binding_id,))
            else:
                credential_hash = digest(secrets.token_urlsafe(32)) if revoke else current["credential_hash"]
                db.execute(
                    """UPDATE push_bindings SET token = '', preview = 0, state = 'off',
                       active_at = 0, test_at = 0, credential_hash = ? WHERE id = ?""",
                    (credential_hash, binding_id),
                )
                self._cancel_binding_deliveries(db, binding_id)
                self._clear_local_state(db, binding_id)
            return self._read_binding(db, binding_id)

    def _insert_delivery(self, db, account, binding, conversation, reply, route, preview, is_test, now):
        job_id = secrets.token_hex(16)
        added = db.execute(
            """INSERT INTO push_deliveries
               (id, account_id, binding_id, conversation_id, reply_id, route, preview,
                is_test, created_at, expires_at, next_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
               ON CONFLICT (account_id, binding_id, conversation_id, reply_id, is_test) DO NOTHING""",
            (job_id, account, binding, conversation, reply, self.seal("route", job_id, route),
             self.seal("preview", job_id, preview), int(is_test), now, now + REPLY_TTL,
             now if is_test else now + LOCAL_RECEIPT_GRACE),
        )
        return job_id if added.rowcount else ""

    def enqueue_test(self, identity, now):
        with self.transaction() as db:
            if self._authorized_binding(db, identity, lock=True) is None:
                return ""
            updated = db.execute(
                """UPDATE push_bindings SET test_at = ? WHERE id = ? AND account_id = ?
                   AND state = 'testing' AND token <> '' AND test_at <= ?""",
                (now, identity["id"], identity["account_id"], now - TEST_COOLDOWN),
            )
            if not updated.rowcount:
                return ""
            return self._insert_delivery(db, identity["account_id"], identity["id"], "test",
                                         "test:" + str(now), "", "后台推送测试。点击即可完成验证。",
                                         True, now)

    def enqueue_reply(self, event, preview, now):
        job_ids = []
        with self.transaction() as db:
            query = """SELECT id, preview FROM push_bindings WHERE account_id = ? AND scope = 'account'
                       AND state = 'active' AND token <> '' AND active_at <= ? ORDER BY id"""
            if self.postgres:
                query += " FOR UPDATE"
            rows = db.execute(query, (event["accountId"], event["finishedAt"])).fetchall()
            for row in rows:
                job_id = self._insert_delivery(
                    db, event["accountId"], row["id"], event["conversationId"], event["replyId"],
                    event["url"], preview if row["preview"] else "", False, now,
                )
                if job_id:
                    receipt = db.execute(
                        """SELECT 1 FROM push_receipts WHERE binding_id = ? AND conversation_id = ?
                           AND reply_id = ? AND expires_at > ?""",
                        (row["id"], event["conversationId"], event["replyId"], now),
                    ).fetchone()
                    if receipt:
                        db.execute("UPDATE push_deliveries SET state = 'cancelled', preview = '', route = '' WHERE id = ?",
                                   (job_id,))
                    job_ids.append(job_id)
        return job_ids

    def due(self, now, limit=10):
        with self.transaction() as db:
            db.execute(
                """UPDATE push_deliveries SET state = 'cancelled', preview = '', route = ''
                   WHERE state IN ('sending', 'queued') AND (expires_at <= ? OR
                   (attempts >= ? AND next_at <= ?))""", (now, MAX_ATTEMPTS, now),
            )
            db.execute("DELETE FROM push_deliveries WHERE created_at < ?", (now - TAP_TTL,))
            db.execute("DELETE FROM push_pairings WHERE expires_at < ?", (now,))
            db.execute("DELETE FROM push_receipts WHERE expires_at <= ?", (now,))
            db.execute("DELETE FROM push_presence WHERE expires_at <= ?", (now,))
            db.execute("DELETE FROM push_local_claims WHERE expires_at <= ?", (now,))
            return [row["id"] for row in db.execute(
                """SELECT d.id FROM push_deliveries d LEFT JOIN push_presence p ON p.binding_id = d.binding_id
                   LEFT JOIN push_local_claims c ON c.binding_id = d.binding_id
                   AND c.conversation_id = d.conversation_id AND c.reply_id = d.reply_id
                   WHERE d.state IN ('queued', 'sending') AND d.next_at <= ?
                   AND d.expires_at > ? AND d.attempts < ?
                   AND (d.is_test = 1 OR p.binding_id IS NULL OR p.expires_at <= ? OR d.created_at <= ?)
                   AND (d.is_test = 1 OR c.binding_id IS NULL OR c.expires_at <= ?)
                   ORDER BY d.next_at LIMIT ?""",
                (now, now, MAX_ATTEMPTS, now, now - LOCAL_REPLY_GRACE, now, limit),
            ).fetchall()]

    def pending_for_binding(self, binding_id, now, limit=10):
        """Wake this installation immediately after an explicit local release."""
        with self.transaction() as db:
            return [row["id"] for row in db.execute(
                """SELECT id FROM push_deliveries WHERE binding_id = ? AND state IN ('queued', 'sending')
                   AND next_at <= ? AND expires_at > ? AND attempts < ? ORDER BY next_at LIMIT ?""",
                (binding_id, now, now, MAX_ATTEMPTS, limit),
            ).fetchall()]

    def lease(self, job_id, now):
        with self.transaction() as db:
            target = db.execute("SELECT binding_id FROM push_deliveries WHERE id = ?", (job_id,)).fetchone()
            if target is None:
                return None
            binding = self._read_binding(db, target["binding_id"], lock=True)
            delivery = db.execute("SELECT is_test, created_at, conversation_id, reply_id FROM push_deliveries WHERE id = ?",
                                  (job_id,)).fetchone()
            if delivery is None:
                return None
            if not delivery["is_test"]:
                claim = db.execute(
                    """SELECT 1 FROM push_local_claims WHERE binding_id = ? AND conversation_id = ?
                       AND reply_id = ? AND expires_at > ?""",
                    (target["binding_id"], delivery["conversation_id"], delivery["reply_id"], now),
                ).fetchone()
                if claim:
                    return None
            if not delivery["is_test"] and delivery["created_at"] + LOCAL_REPLY_GRACE > now:
                presence = db.execute("SELECT expires_at FROM push_presence WHERE binding_id = ?",
                                      (target["binding_id"],)).fetchone()
                if presence and presence["expires_at"] > now:
                    return None
            row = db.execute(
                """UPDATE push_deliveries SET state = 'sending', next_at = ?, attempts = attempts + 1
                   WHERE id = ? AND state IN ('queued', 'sending') AND next_at <= ?
                   AND expires_at > ? AND attempts < ?
                   RETURNING account_id, binding_id, is_test, preview, expires_at, attempts""",
                (now + 45, job_id, now, now, MAX_ATTEMPTS),
            ).fetchone()
            if row is None:
                return None
            expected = "testing" if row["is_test"] else "active"
            if binding is None or not binding["token"] or binding["state"] != expected:
                db.execute(
                    "UPDATE push_deliveries SET state = 'cancelled', preview = '', route = '' WHERE id = ?",
                    (job_id,),
                )
                return None
            result = dict(row)
            result["token_cipher"] = binding["token"]
            result["token"] = self.unseal("token", row["binding_id"], binding["token"])
            result["body"] = (self.unseal("preview", job_id, row["preview"])
                              if row["is_test"] or binding["preview"] else "")
            return result

    def finish(self, job_id, job, now, *, accepted=False, retryable=False, invalid_token=False):
        attempt = job["attempts"]
        delay = (5, 30, 120, 240)[attempt - 1]
        with self.transaction() as db:
            if invalid_token:
                self._read_binding(db, job["binding_id"], lock=True)
            if accepted:
                db.execute(
                    """UPDATE push_deliveries SET state = 'sent', preview = ''
                       WHERE id = ? AND state = 'sending' AND attempts = ?""", (job_id, attempt),
                )
                return
            if retryable and attempt < MAX_ATTEMPTS and now + delay < job["expires_at"]:
                db.execute(
                    """UPDATE push_deliveries SET state = 'queued', next_at = ?
                       WHERE id = ? AND state = 'sending' AND attempts = ?""", (now + delay, job_id, attempt),
                )
                return
            cancelled = db.execute(
                """UPDATE push_deliveries SET state = 'cancelled', preview = '', route = ''
                   WHERE id = ? AND state = 'sending' AND attempts = ?""", (job_id, attempt),
            )
            if invalid_token and cancelled.rowcount:
                db.execute(
                    """UPDATE push_bindings SET token = '', state = 'off', active_at = 0, test_at = 0
                       WHERE id = ? AND account_id = ? AND token = ?""",
                    (job["binding_id"], job["account_id"], job["token_cipher"]),
                )
                current = self._read_binding(db, job["binding_id"])
                if current is not None and current["state"] == "off":
                    self._clear_local_state(db, job["binding_id"])

    def open_delivery(self, identity, job_id, now):
        with self.transaction() as db:
            binding = self._authorized_binding(db, identity, lock=True)
            if binding is None or binding["state"] == "off":
                return None
            query = """SELECT route, is_test, conversation_id, state FROM push_deliveries
                       WHERE id = ? AND account_id = ? AND binding_id = ?
                       AND created_at >= ? AND (state IN ('sending', 'queued', 'sent') OR
                       (state = 'cancelled' AND route <> ''))
                       AND attempts > 0"""
            if self.postgres:
                query += " FOR UPDATE"
            row = db.execute(query, (job_id, identity["account_id"], identity["id"], now - TAP_TTL)).fetchone()
            if row is None:
                return None
            if row["state"] != "sent":
                # An opaque, device-delivered ID proves acceptance even if the transport timed out.
                db.execute("UPDATE push_deliveries SET state = 'sent', preview = '' WHERE id = ?", (job_id,))
            if row["is_test"] and binding["state"] == "testing":
                db.execute("UPDATE push_bindings SET state = 'active', active_at = ? WHERE id = ?",
                           (now, identity["id"]))
                binding = self._read_binding(db, identity["id"])
            return {"test": bool(row["is_test"]), "url": self.unseal("route", job_id, row["route"]),
                    "sessionId": "" if row["is_test"] else row["conversation_id"]}, binding
