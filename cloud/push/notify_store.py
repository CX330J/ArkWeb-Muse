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
NOTIFY_LEASE_TIMEOUT = 60
GENERIC_BODY = "你有一条新的 Muse 通知。"
FOREGROUND_TTL_MAX = 300
LOCAL_READY_TTL_MAX = 180
PRESENCE_COLUMNS = (
    ("foreground_until", "BIGINT NOT NULL DEFAULT 0"),
    ("local_ready_until", "BIGINT NOT NULL DEFAULT 0"),
)
OUTBOX_COLUMNS = (
    ("leased_at", "BIGINT NOT NULL DEFAULT 0"),
)


def _ensure_columns(db, postgres, table, columns):
    if postgres:
        # IF NOT EXISTS is idempotent, survives concurrent setup, and follows
        # the search_path resolution used by the unqualified ALTER TABLE.
        for name, definition in columns:
            db.execute("ALTER TABLE " + table + " ADD COLUMN IF NOT EXISTS " + name + " " + definition)
        return
    rows = db.execute("PRAGMA table_info(" + table + ")").fetchall()
    existing = {row["name"] for row in rows}
    for name, definition in columns:
        if name not in existing:
            db.execute("ALTER TABLE " + table + " ADD COLUMN " + name + " " + definition)


def ensure_notify_presence_columns(db, postgres):
    """Ensure presence leases exist on a pre-existing notify_devices table."""
    _ensure_columns(db, postgres, "notify_devices", PRESENCE_COLUMNS)


def ensure_notify_outbox_columns(db, postgres):
    """Ensure crash-recovery lease timestamps exist on a pre-existing outbox."""
    _ensure_columns(db, postgres, "notify_outbox", OUTBOX_COLUMNS)


def clamp_presence_ttl(value, maximum):
    if type(value) is not int:
        raise ValueError("presence TTL must be an integer")
    return max(0, min(maximum, value))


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
            ensure_notify_presence_columns(db, self.store.postgres)
            ensure_notify_outbox_columns(db, self.store.postgres)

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
                """SELECT enabled, show_body, foreground_until, local_ready_until,
                          created_at, token_updated_at, last_active_at,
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
            "foregroundUntil": int(row["foreground_until"] or 0),
            "localReadyUntil": int(row["local_ready_until"] or 0),
            "lastNotificationAt": int(row["last_notification_at"] or 0),
            "createdAt": row["created_at"],
            "tokenUpdatedAt": row["token_updated_at"],
            "lastActiveAt": row["last_active_at"],
        }

    def set_preferences(self, installation, credential, enabled, show_body, now,
                        foreground_ttl_seconds=None, local_ready_ttl_seconds=None):
        foreground_ttl = (None if foreground_ttl_seconds is None
                          else clamp_presence_ttl(foreground_ttl_seconds, FOREGROUND_TTL_MAX))
        local_ready_ttl = (None if local_ready_ttl_seconds is None
                           else clamp_presence_ttl(local_ready_ttl_seconds, LOCAL_READY_TTL_MAX))
        with self.store.transaction() as db:
            current = db.execute(
                self._locked(
                    """SELECT enabled, show_body, foreground_until, local_ready_until
                       FROM notify_devices WHERE installation_id = ? AND credential_hash = ?""",
                    self.store.postgres,
                ),
                (installation, digest(credential)),
            ).fetchone()
            if current is None:
                return False
            next_enabled = current["enabled"] if enabled is None else int(bool(enabled))
            next_show_body = current["show_body"] if show_body is None else int(bool(show_body))
            next_foreground = current["foreground_until"]
            if foreground_ttl is not None:
                next_foreground = 0 if foreground_ttl == 0 else now + foreground_ttl
            next_local_ready = current["local_ready_until"]
            if local_ready_ttl is not None:
                next_local_ready = 0 if local_ready_ttl == 0 else now + local_ready_ttl
            db.execute(
                """UPDATE notify_devices SET enabled = ?, show_body = ?, foreground_until = ?,
                   local_ready_until = ?, last_active_at = ?
                   WHERE installation_id = ? AND credential_hash = ?""",
                (next_enabled, next_show_body, next_foreground, next_local_ready, now,
                 installation, digest(credential)),
            )
            if not next_enabled:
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
                self._locked(
                    """SELECT push_token, enabled, show_body, foreground_until, local_ready_until
                       FROM notify_devices WHERE installation_id = ?""",
                    self.store.postgres,
                ),
                (installation,),
            ).fetchone()
            if device is None:
                return "invalid_credential", None
            db.execute("UPDATE notify_device_keys SET last_used_at = ? WHERE key_hash = ?", (now, key_hash))
            db.execute("UPDATE notify_devices SET last_active_at = ? WHERE installation_id = ?", (now, installation))
            if not device["enabled"]:
                return "notifications_disabled", None
            # Presence suppression happens before quota accounting so a phone
            # that already showed the update locally never loses push budget.
            if device["foreground_until"] > now:
                return "suppressed", "foreground"
            if device["local_ready_until"] > now:
                return "suppressed", "local_active"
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
            # A worker that claimed a row and then crashed or raised leaves it in
            # 'sending'. Reclaim those leases once the timeout elapses so the row
            # is retried instead of staying stuck until its TTL expires.
            stale = now - NOTIFY_LEASE_TIMEOUT
            stale_rows = db.execute(
                """SELECT id, attempts, leased_at FROM notify_outbox
                   WHERE state = 'sending' AND leased_at <= ? AND expires_at > ?""",
                (stale, now),
            ).fetchall()
            for row in stale_rows:
                # Match the observed lease generation so a concurrent worker's
                # fresh lease is never clobbered after our SELECT.
                guard = (row["id"], row["leased_at"], row["attempts"])
                if row["attempts"] >= MAX_NOTIFY_ATTEMPTS:
                    updated = db.execute(
                        """UPDATE notify_outbox SET state = 'failed', title = '', body = '',
                           thread_id = '', leased_at = 0
                           WHERE id = ? AND state = 'sending' AND leased_at = ? AND attempts = ?""",
                        guard,
                    )
                    if updated.rowcount:
                        db.execute("UPDATE notify_log SET result_code = 'send_failed' WHERE id = ?", (row["id"],))
                else:
                    updated = db.execute(
                        """UPDATE notify_outbox SET state = 'queued', next_at = ?, leased_at = 0
                           WHERE id = ? AND state = 'sending' AND leased_at = ? AND attempts = ?""",
                        (now,) + guard,
                    )
                    if updated.rowcount:
                        db.execute("UPDATE notify_log SET result_code = 'retrying' WHERE id = ?", (row["id"],))
            rows = db.execute(
                """SELECT o.id FROM notify_outbox o
                   WHERE o.state = 'queued' AND o.next_at <= ? AND o.expires_at > ?
                     AND o.attempts < ?
                     AND NOT EXISTS (
                       SELECT 1 FROM notify_devices d
                       WHERE d.installation_id = o.installation_id
                         AND (d.foreground_until > ? OR d.local_ready_until > ?)
                     )
                   ORDER BY o.next_at, o.created_at LIMIT ?""",
                (now, now, MAX_NOTIFY_ATTEMPTS, now, now, limit),
            ).fetchall()
        return [row["id"] for row in rows]

    def lease(self, delivery_id, now):
        with self.store.transaction() as db:
            row = db.execute(
                """UPDATE notify_outbox SET state = 'sending', attempts = attempts + 1, leased_at = ?
                   WHERE id = ? AND state = 'queued' AND next_at <= ? AND expires_at > ?
                     AND attempts < ?
                     AND NOT EXISTS (
                       SELECT 1 FROM notify_devices d
                       WHERE d.installation_id = notify_outbox.installation_id
                         AND (d.foreground_until > ? OR d.local_ready_until > ?)
                     )
                   RETURNING id, installation_id, title, body, thread_id, expires_at, attempts""",
                (now, delivery_id, now, now, MAX_NOTIFY_ATTEMPTS, now, now),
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
            # Only the worker holding the current attempt may finish the row; a
            # worker whose lease was reclaimed must not clobber a newer attempt.
            guard = (delivery_id, job["attempts"])
            if accepted:
                state, result = "sent", "sent"
            elif retryable and job["attempts"] < MAX_NOTIFY_ATTEMPTS and job["expires_at"] > now:
                state, result = "queued", provider_code or "retrying"
                delay = min(300, 2 ** min(job["attempts"], 8))
                updated = db.execute(
                    """UPDATE notify_outbox SET state = ?, next_at = ?, leased_at = 0
                       WHERE id = ? AND state = 'sending' AND attempts = ?""",
                    (state, now + delay) + guard,
                )
                if updated.rowcount:
                    db.execute("UPDATE notify_log SET result_code = ? WHERE id = ?", (result, delivery_id))
                return
            else:
                state, result = "failed", provider_code or "send_failed"
            updated = db.execute(
                """UPDATE notify_outbox SET state = ?, title = '', body = '', thread_id = '',
                   leased_at = 0
                   WHERE id = ? AND state = 'sending' AND attempts = ?""",
                (state,) + guard,
            )
            if updated.rowcount:
                db.execute("UPDATE notify_log SET result_code = ? WHERE id = ?", (result, delivery_id))
