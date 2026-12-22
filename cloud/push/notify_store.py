"""Per-installation Muse notification credentials, pairing, and durable outbox."""
import hashlib
import hmac
import secrets

from storage import digest

PAIRING_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
PAIRING_TTL = 600
NOTIFY_TTL = 600
PAIRING_ATTEMPT_WINDOW = 60
PAIRING_ATTEMPT_LIMIT = 8
PAIRING_LOCK_SECONDS = 300
NOTIFY_LOG_RETENTION = 7 * 86400
MAX_NOTIFY_ATTEMPTS = 4
GENERIC_BODY = "你有一条新的 Muse 通知。"


class NotifyStore:
    def __init__(self, push_store):
        self.store = push_store

    def initialize(self):
        from pathlib import Path
        schema = Path(__file__).with_name("notify_schema.sql").read_text(encoding="utf-8")
        with self.store.transaction() as db:
            for statement in schema.split(";"):
                if statement.strip():
                    db.execute(statement)

    @staticmethod
    def _locked(query, postgres):
        return query + (" FOR UPDATE" if postgres else "")

    def _seal(self, field, installation, value):
        return self.store.seal("notify_" + field, installation, value)

    def _unseal(self, field, installation, value):
        return self.store.unseal("notify_" + field, installation, value)

    def register_device(self, installation, credential, token, enabled, show_body, now):
        credential_hash = digest(credential)
        sealed_token = self._seal("token", installation, token)
        with self.store.transaction() as db:
            current = db.execute(
                self._locked("SELECT credential_hash FROM notify_devices WHERE installation_id = ?", self.store.postgres),
                (installation,),
            ).fetchone()
            if current is not None and not hmac.compare_digest(current["credential_hash"], credential_hash):
                return False
            if current is None:
                db.execute(
                    """INSERT INTO notify_devices
                       (installation_id, credential_hash, push_token, enabled, show_body,
                        created_at, token_updated_at, last_active_at)
                       VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
                    (installation, credential_hash, sealed_token, int(enabled), int(show_body), now, now, now),
                )
            else:
                db.execute(
                    """UPDATE notify_devices SET push_token = ?, enabled = ?, show_body = ?,
                       token_updated_at = ?, last_active_at = ?
                       WHERE installation_id = ? AND credential_hash = ?""",
                    (sealed_token, int(enabled), int(show_body), now, now, installation, credential_hash),
                )
        return True

    def device_status(self, installation, credential):
        with self.store.transaction() as db:
            row = db.execute(
                """SELECT enabled, show_body, created_at, token_updated_at, last_active_at,
                          EXISTS (SELECT 1 FROM notify_device_keys k
                                  WHERE k.installation_id = notify_devices.installation_id
                                  AND k.revoked_at IS NULL) AS paired,
                          (SELECT MAX(created_at) FROM notify_log l
                           WHERE l.installation_id = notify_devices.installation_id
                           AND l.result_code = 'sent') AS last_notification_at
                   FROM notify_devices WHERE installation_id = ? AND credential_hash = ?""",
                (installation, digest(credential)),
            ).fetchone()
        if row is None:
            return None
        return {
            "registered": True,
            "paired": bool(row["paired"]),
            "enabled": bool(row["enabled"]),
            "showBody": bool(row["show_body"]),
            "lastNotificationAt": int(row["last_notification_at"] or 0),
            "createdAt": row["created_at"],
            "tokenUpdatedAt": row["token_updated_at"],
            "lastActiveAt": row["last_active_at"],
        }

    def set_preferences(self, installation, credential, enabled, show_body, now):
        with self.store.transaction() as db:
            updated = db.execute(
                """UPDATE notify_devices SET enabled = ?, show_body = ?, last_active_at = ?
                   WHERE installation_id = ? AND credential_hash = ?""",
                (int(enabled), int(show_body), now, installation, digest(credential)),
            )
            if not updated.rowcount:
                return False
            if not enabled:
                db.execute(
                    """UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = ''
                       WHERE installation_id = ? AND state IN ('queued', 'sending')""",
                    (installation,),
                )
        return True

    @staticmethod
    def _new_pairing_code():
        raw = "".join(secrets.choice(PAIRING_ALPHABET) for _ in range(8))
        return raw[:4] + "-" + raw[4:]

    def create_pairing(self, installation, credential, now, ttl=PAIRING_TTL):
        code = self._new_pairing_code()
        with self.store.transaction() as db:
            device = db.execute(
                self._locked(
                    "SELECT installation_id FROM notify_devices WHERE installation_id = ? AND credential_hash = ?",
                    self.store.postgres,
                ),
                (installation, digest(credential)),
            ).fetchone()
            if device is None:
                return None
            db.execute(
                """UPDATE notify_pairings SET used_at = ?
                   WHERE installation_id = ? AND used_at IS NULL""",
                (now, installation),
            )
            db.execute(
                """INSERT INTO notify_pairings (code_hash, installation_id, created_at, expires_at)
                   VALUES (?, ?, ?, ?)""",
                (digest(code), installation, now, now + ttl),
            )
        return {"code": code, "expiresAt": now + ttl}

    @staticmethod
    def _client_hash(client_key):
        return hashlib.sha256((client_key or "unknown").encode("utf-8", errors="ignore")[:256]).hexdigest()

    def _pairing_rate_limited(self, db, client_hash, now):
        row = db.execute(
            self._locked("SELECT window_started_at, attempts, locked_until FROM notify_pairing_attempts WHERE client_hash = ?",
                         self.store.postgres),
            (client_hash,),
        ).fetchone()
        if row is None:
            return False
        if row["locked_until"] > now:
            return True
        return row["window_started_at"] > now - PAIRING_ATTEMPT_WINDOW and row["attempts"] >= PAIRING_ATTEMPT_LIMIT

    def _record_pairing_failure(self, db, client_hash, now):
        row = db.execute(
            self._locked("SELECT window_started_at, attempts FROM notify_pairing_attempts WHERE client_hash = ?",
                         self.store.postgres),
            (client_hash,),
        ).fetchone()
        if row is None or row["window_started_at"] <= now - PAIRING_ATTEMPT_WINDOW:
            db.execute(
                """INSERT INTO notify_pairing_attempts (client_hash, window_started_at, attempts, locked_until)
                   VALUES (?, ?, 1, 0)
                   ON CONFLICT (client_hash) DO UPDATE
                   SET window_started_at = excluded.window_started_at, attempts = 1, locked_until = 0""",
                (client_hash, now),
            )
            return
        attempts = row["attempts"] + 1
        locked_until = now + PAIRING_LOCK_SECONDS if attempts >= PAIRING_ATTEMPT_LIMIT else 0
        db.execute(
            """UPDATE notify_pairing_attempts SET attempts = ?, locked_until = ?
               WHERE client_hash = ?""",
            (attempts, locked_until, client_hash),
        )

    def claim_pairing(self, code, now, client_key="unknown"):
        client_hash = self._client_hash(client_key)
        device_key = secrets.token_urlsafe(32)
        with self.store.transaction() as db:
            if self._pairing_rate_limited(db, client_hash, now):
                return "rate_limited", None
            pairing = db.execute(
                self._locked(
                    """SELECT installation_id, expires_at, used_at FROM notify_pairings
                       WHERE code_hash = ?""",
                    self.store.postgres,
                ),
                (digest(code),),
            ).fetchone()
            if pairing is None or pairing["used_at"] is not None or pairing["expires_at"] < now:
                self._record_pairing_failure(db, client_hash, now)
                return "invalid_pairing", None
            changed = db.execute(
                """UPDATE notify_pairings SET used_at = ?
                   WHERE code_hash = ? AND used_at IS NULL AND expires_at >= ?""",
                (now, digest(code), now),
            )
            if not changed.rowcount:
                self._record_pairing_failure(db, client_hash, now)
                return "invalid_pairing", None
            installation = pairing["installation_id"]
            db.execute(
                """UPDATE notify_device_keys SET revoked_at = ?
                   WHERE installation_id = ? AND revoked_at IS NULL""",
                (now, installation),
            )
            db.execute(
                """INSERT INTO notify_device_keys
                   (key_hash, installation_id, scope, created_at, last_used_at, revoked_at)
                   VALUES (?, ?, 'notify', ?, 0, NULL)""",
                (digest(device_key), installation, now),
            )
            db.execute("DELETE FROM notify_pairing_attempts WHERE client_hash = ?", (client_hash,))
        return "ok", device_key

    def revoke_current_key(self, installation, credential, now):
        with self.store.transaction() as db:
            device = db.execute(
                self._locked(
                    "SELECT installation_id FROM notify_devices WHERE installation_id = ? AND credential_hash = ?",
                    self.store.postgres,
                ),
                (installation, digest(credential)),
            ).fetchone()
            if device is None:
                return False
            db.execute(
                """UPDATE notify_device_keys SET revoked_at = ?
                   WHERE installation_id = ? AND revoked_at IS NULL""",
                (now, installation),
            )
            db.execute(
                """UPDATE notify_pairings SET used_at = ?
                   WHERE installation_id = ? AND used_at IS NULL""",
                (now, installation),
            )
            db.execute(
                """UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = ''
                   WHERE installation_id = ? AND state IN ('queued', 'sending')""",
                (installation,),
            )
        return True

    def enqueue(self, device_key, title, body, thread_id, now, daily_limit, minute_limit, hourly_limit=30):
        key_hash = digest(device_key)
        with self.store.transaction() as db:
            key = db.execute(
                self._locked(
                    """SELECT installation_id FROM notify_device_keys
                       WHERE key_hash = ? AND scope = 'notify' AND revoked_at IS NULL""",
                    self.store.postgres,
                ),
                (key_hash,),
            ).fetchone()
            if key is None:
                return "invalid_credential", None
            installation = key["installation_id"]
            device = db.execute(
                self._locked("SELECT push_token, enabled, show_body FROM notify_devices WHERE installation_id = ?",
                             self.store.postgres),
                (installation,),
            ).fetchone()
            if device is None:
                return "invalid_credential", None
            db.execute("UPDATE notify_device_keys SET last_used_at = ? WHERE key_hash = ?", (now, key_hash))
            db.execute("UPDATE notify_devices SET last_active_at = ? WHERE installation_id = ?", (now, installation))
            if not device["enabled"]:
                return "notifications_disabled", None
            counts = db.execute(
                """SELECT
                     SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS daily,
                     SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS hourly,
                     SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS minute
                   FROM notify_log WHERE installation_id = ?""",
                (now - 86400, now - 3600, now - 60, installation),
            ).fetchone()
            if ((counts["daily"] or 0) >= daily_limit or (counts["hourly"] or 0) >= hourly_limit
                    or (counts["minute"] or 0) >= minute_limit):
                return "rate_limited", None
            delivery_id = secrets.token_hex(16)
            safe_body = body if device["show_body"] else GENERIC_BODY
            db.execute(
                """INSERT INTO notify_outbox
                   (id, installation_id, title, body, thread_id, state, created_at, expires_at, next_at)
                   VALUES (?, ?, ?, ?, ?, 'queued', ?, ?, ?)""",
                (delivery_id, installation, self._seal("title", delivery_id, title),
                 self._seal("body", delivery_id, safe_body), thread_id,
                 now, now + NOTIFY_TTL, now),
            )
            db.execute(
                """INSERT INTO notify_log (id, installation_id, title_hash, thread_id, result_code, created_at)
                   VALUES (?, ?, ?, ?, 'queued', ?)""",
                (delivery_id, installation, hashlib.sha256(title.encode("utf-8")).hexdigest(), thread_id, now),
            )
            db.execute("DELETE FROM notify_log WHERE created_at <= ?", (now - NOTIFY_LOG_RETENTION,))
        return "ok", delivery_id

    def due(self, now, limit=10):
        with self.store.transaction() as db:
            db.execute(
                """UPDATE notify_outbox SET state = 'failed', title = '', body = '', thread_id = ''
                   WHERE state IN ('queued', 'sending') AND expires_at <= ?""",
                (now,),
            )
            rows = db.execute(
                """SELECT id FROM notify_outbox
                   WHERE state = 'queued' AND next_at <= ? AND expires_at > ?
                   ORDER BY next_at, created_at LIMIT ?""",
                (now, now, limit),
            ).fetchall()
        return [row["id"] for row in rows]

    def lease(self, delivery_id, now):
        with self.store.transaction() as db:
            row = db.execute(
                """UPDATE notify_outbox SET state = 'sending', attempts = attempts + 1
                   WHERE id = ? AND state = 'queued' AND next_at <= ? AND expires_at > ?
                   RETURNING id, installation_id, title, body, thread_id, expires_at, attempts""",
                (delivery_id, now, now),
            ).fetchone()
            if row is None:
                return None
            device = db.execute(
                "SELECT push_token, enabled FROM notify_devices WHERE installation_id = ?",
                (row["installation_id"],),
            ).fetchone()
            if device is None or not device["enabled"]:
                db.execute("UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = '' WHERE id = ?",
                           (delivery_id,))
                db.execute("UPDATE notify_log SET result_code = 'cancelled' WHERE id = ?", (delivery_id,))
                return None
            return {
                "id": row["id"],
                "installation_id": row["installation_id"],
                "token": self._unseal("token", row["installation_id"], device["push_token"]),
                "title": self._unseal("title", row["id"], row["title"]),
                "body": self._unseal("body", row["id"], row["body"]),
                "thread_id": row["thread_id"],
                "expires_at": row["expires_at"],
                "attempts": row["attempts"],
            }

    def finish(self, delivery_id, job, now, *, accepted=False, retryable=False, provider_code=""):
        with self.store.transaction() as db:
            if accepted:
                state, result = "sent", "sent"
            elif retryable and job["attempts"] < MAX_NOTIFY_ATTEMPTS and job["expires_at"] > now:
                state, result = "queued", provider_code or "retrying"
                delay = min(300, 2 ** min(job["attempts"], 8))
                db.execute(
                    """UPDATE notify_outbox SET state = ?, next_at = ?
                       WHERE id = ? AND state = 'sending'""",
                    (state, now + delay, delivery_id),
                )
                db.execute("UPDATE notify_log SET result_code = ? WHERE id = ?", (result, delivery_id))
                return
            else:
                state, result = "failed", provider_code or "send_failed"
            db.execute(
                """UPDATE notify_outbox SET state = ?, title = '', body = '', thread_id = ''
                   WHERE id = ? AND state = 'sending'""",
                (state, delivery_id),
            )
            db.execute("UPDATE notify_log SET result_code = ? WHERE id = ?", (result, delivery_id))
