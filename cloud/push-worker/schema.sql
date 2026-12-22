CREATE TABLE IF NOT EXISTS notify_devices (
    installation_id TEXT PRIMARY KEY,
    credential_hash TEXT NOT NULL UNIQUE,
    push_token TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    show_body INTEGER NOT NULL DEFAULT 1,
    foreground_until INTEGER NOT NULL DEFAULT 0,
    local_ready_until INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    token_updated_at INTEGER NOT NULL,
    last_active_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS notify_pairings (
    code_hash TEXT PRIMARY KEY,
    installation_id TEXT NOT NULL REFERENCES notify_devices(installation_id) ON DELETE CASCADE,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    used_at INTEGER
);
CREATE INDEX IF NOT EXISTS notify_pairings_installation
    ON notify_pairings(installation_id, used_at, expires_at);

CREATE TABLE IF NOT EXISTS notify_device_keys (
    key_hash TEXT PRIMARY KEY,
    installation_id TEXT NOT NULL REFERENCES notify_devices(installation_id) ON DELETE CASCADE,
    scope TEXT NOT NULL DEFAULT 'notify' CHECK (scope = 'notify'),
    created_at INTEGER NOT NULL,
    last_used_at INTEGER NOT NULL DEFAULT 0,
    revoked_at INTEGER
);
CREATE UNIQUE INDEX IF NOT EXISTS notify_one_active_key
    ON notify_device_keys(installation_id) WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS notify_outbox (
    id TEXT PRIMARY KEY,
    installation_id TEXT NOT NULL REFERENCES notify_devices(installation_id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    thread_id TEXT NOT NULL DEFAULT '',
    state TEXT NOT NULL DEFAULT 'queued'
        CHECK (state IN ('queued', 'sending', 'sent', 'failed', 'cancelled')),
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    next_at INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS notify_outbox_due ON notify_outbox(state, next_at);

CREATE TABLE IF NOT EXISTS notify_log (
    id TEXT PRIMARY KEY,
    installation_id TEXT NOT NULL REFERENCES notify_devices(installation_id) ON DELETE CASCADE,
    title_hash TEXT NOT NULL,
    thread_id TEXT NOT NULL DEFAULT '',
    result_code TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS notify_log_rate
    ON notify_log(installation_id, created_at);

CREATE TABLE IF NOT EXISTS notify_pairing_attempts (
    client_hash TEXT PRIMARY KEY,
    window_started_at INTEGER NOT NULL,
    attempts INTEGER NOT NULL,
    locked_until INTEGER NOT NULL DEFAULT 0
);
