CREATE TABLE IF NOT EXISTS sdk_accounts (
    account_id TEXT PRIMARY KEY,
    node_id TEXT NOT NULL UNIQUE,
    pairing TEXT NOT NULL,
    sdk_token TEXT NOT NULL,
    version BIGINT NOT NULL DEFAULT 1,
    enabled INTEGER NOT NULL DEFAULT 1,
    updated_at BIGINT NOT NULL,
    lease_owner TEXT NOT NULL DEFAULT '',
    lease_until BIGINT NOT NULL DEFAULT 0,
    state TEXT NOT NULL DEFAULT 'idle',
    last_seen BIGINT NOT NULL DEFAULT 0,
    last_error TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sdk_conversations (
    account_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    route TEXT NOT NULL,
    updated_at BIGINT NOT NULL,
    PRIMARY KEY (account_id, conversation_id)
);

CREATE TABLE IF NOT EXISTS sdk_events (
    account_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL,
    reply_id TEXT NOT NULL,
    finished_at BIGINT NOT NULL,
    route TEXT NOT NULL,
    preview TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    delivered INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, conversation_id, reply_id)
);
CREATE INDEX IF NOT EXISTS sdk_events_pending ON sdk_events(account_id, delivered, created_at);
