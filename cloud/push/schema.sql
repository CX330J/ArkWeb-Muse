CREATE TABLE IF NOT EXISTS push_pairings (
    code_hash TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    scope TEXT NOT NULL CHECK (scope IN ('test', 'account')),
    expires_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS push_bindings (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    credential_hash TEXT NOT NULL UNIQUE,
    scope TEXT NOT NULL CHECK (scope IN ('test', 'account')),
    state TEXT NOT NULL DEFAULT 'off' CHECK (state IN ('off', 'testing', 'active')),
    token TEXT NOT NULL DEFAULT '',
    preview INTEGER NOT NULL DEFAULT 0,
    test_at BIGINT NOT NULL DEFAULT 0,
    active_at BIGINT NOT NULL DEFAULT 0,
    UNIQUE (account_id, installation_id)
);
CREATE INDEX IF NOT EXISTS push_bindings_account ON push_bindings(account_id, state);

CREATE TABLE IF NOT EXISTS push_presence (
    binding_id TEXT PRIMARY KEY REFERENCES push_bindings(id) ON DELETE CASCADE,
    lease_id TEXT NOT NULL,
    expires_at BIGINT NOT NULL
);

CREATE TABLE IF NOT EXISTS push_receipts (
    binding_id TEXT NOT NULL REFERENCES push_bindings(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    reply_id TEXT NOT NULL,
    expires_at BIGINT NOT NULL,
    PRIMARY KEY (binding_id, conversation_id, reply_id)
);
CREATE INDEX IF NOT EXISTS push_receipts_expiry ON push_receipts(expires_at);

CREATE TABLE IF NOT EXISTS push_local_claims (
    binding_id TEXT NOT NULL REFERENCES push_bindings(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    reply_id TEXT NOT NULL,
    lease_id TEXT NOT NULL,
    expires_at BIGINT NOT NULL,
    PRIMARY KEY (binding_id, conversation_id, reply_id)
);
CREATE INDEX IF NOT EXISTS push_local_claims_expiry ON push_local_claims(expires_at);

CREATE TABLE IF NOT EXISTS push_deliveries (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    binding_id TEXT NOT NULL REFERENCES push_bindings(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    reply_id TEXT NOT NULL,
    route TEXT NOT NULL,
    preview TEXT NOT NULL,
    is_test INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'sending', 'sent', 'cancelled')),
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    next_at BIGINT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    UNIQUE (account_id, binding_id, conversation_id, reply_id, is_test)
);
CREATE INDEX IF NOT EXISTS push_deliveries_due ON push_deliveries(state, next_at);
