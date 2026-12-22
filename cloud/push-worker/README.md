# ArkWeb-Muse Push Worker

This directory contains the Cloudflare Workers + D1 implementation of the ArkWeb-Muse Huawei Push Kit v3 notification gateway. The runtime has no Node-only dependencies: token encryption, hashing, RSA-PSS JWT signing, and HTTP delivery use the Web Crypto and Fetch APIs provided by Workers.

## Deployment

The Worker is designed to run on Cloudflare Free plans without a paid queue, VM, database server, or third-party notification relay. Actual free-plan quotas and limits are controlled by Cloudflare and Huawei and must be checked before production rollout.

1. Create the D1 database and replace `REPLACE_WITH_D1_DATABASE_ID` in `wrangler.jsonc` with the returned database ID. The database name must remain `arkweb-muse-push-db`.
2. For a new database, apply `schema.sql` with `npx wrangler d1 execute arkweb-muse-push-db --remote --file=schema.sql`. For both new and existing databases, apply the one-time additive migration with `npx wrangler d1 execute arkweb-muse-push-db --remote --file=migrations/0001_notify_device_failure_status.sql`; do not rerun that migration after its columns have been added. Databases created before local push presence must also apply `migrations/0002_notify_device_presence.sql` once; new databases already receive those two columns from `schema.sql`, so do not rerun the migration after the columns exist. Verify both columns with `npx wrangler d1 execute arkweb-muse-push-db --remote --command="PRAGMA table_info(notify_devices)"`; if an interrupted run added only one column, apply only the missing `ALTER TABLE` statement instead of rerunning the file.
3. Set the secrets; never place their values in this repository:

   ```text
   npx wrangler secret put HUAWEI_SERVICE_ACCOUNT_JSON
   npx wrangler secret put HUAWEI_PUSH_CATEGORY
   npx wrangler secret put TOKEN_ENCRYPTION_KEY
   ```

4. Deploy from this directory with `npx wrangler deploy` after reviewing the generated D1 binding, secrets, and the one-minute Cron Trigger in `wrangler.jsonc` that drains retryable outbox rows.

`HUAWEI_SERVICE_ACCOUNT_JSON` must contain the Huawei service-account object with `project_id`, `key_id`, `sub_account`, and a PKCS#8 PEM RSA key. `TOKEN_ENCRYPTION_KEY` must be a URL-safe Base64 encoding of exactly 32 random bytes. `PAIRING_CODE_TTL_SECONDS`, `NOTIFY_DAILY_LIMIT`, `NOTIFY_HOURLY_LIMIT`, and `NOTIFY_MINUTE_LIMIT` are non-secret Worker variables in `wrangler.jsonc` and can be overridden for a deployment (defaults: 100/day, 30/hour, 5/minute per device).

The orchestrator for this task must run deployment separately. This worktree intentionally does not run `wrangler deploy` or `hdc`.

## API contract

All JSON responses use `Content-Type: application/json; charset=utf-8` and `Cache-Control: no-store`.

| Method | Path | Authentication | Success |
| --- | --- | --- | --- |
| `GET` | `/healthz` | None | `200 {"ok":true,"service":"arkweb-muse-push"}` |
| `PUT` | `/v1/notify-devices/:installationId` | Install credential | `200` registration status; body uses `pushToken`, `enabled`, `showBody` |
| `GET` | `/v1/notify-devices/:installationId` | Install credential | `200` status includes `tokenValid` and nullable `lastFailureCode`, without token or key material |
| `PATCH` | `/v1/notify-devices/:installationId` | Install credential | `200` updated status; optional `enabled`, `showBody`, `foregroundTtlSeconds` (clamped 0..300), and `localReadyTtlSeconds` (clamped 0..180) |
| `POST` | `/v1/pairings` | Install credential | `201 {code,expiresAt}`; optional body `{pushToken}` refreshes the token in the same request |
| `POST` | `/v1/pairings/claim` | None | `201 {deviceKey,scope}`; the code is one-time and expires |
| `DELETE` | `/v1/device-keys/current` | Install credential | `200 {revoked:true}` |
| `POST` | `/v1/notify` | Device key | `202 {accepted:true,deliveryId}` after synchronous Huawei acceptance or when a transient provider error is durably re-queued for retry, or `202 {accepted:true,suppressed:"foreground"\|"local_active"}` without sending or consuming quota |
| `POST` | `/mcp` | Device key only in `Authorization` | Streamable HTTP JSON-RPC for `initialize`, `notifications/initialized`, `tools/list`, and `tools/call` |

The `installationId` is exactly 32 lowercase hexadecimal characters. Install credentials are exactly 64 lowercase hexadecimal characters. Pairing codes are eight characters in the form `XXXX-XXXX` using `[A-HJ-NP-Z2-9]`. Notification titles are limited to 100 characters, bodies to 1000 characters, and `threadId` must match `^[A-Za-z0-9_-]{1,128}$`.

Transient Huawei transport, timeout, HTTP 408/429, HTTP 5xx, auth-refresh, and malformed 2xx responses are re-queued in `notify_outbox` with exponential backoff (`next_at = now + min(300, 2 ** attempts)`) for up to `MAX_NOTIFY_ATTEMPTS` (4) attempts. The scheduled handler drains due rows with a fresh clock per job (deferring while a foreground or local-ready lease is active), and attempt guards keep stale completions from overwriting a newer lease or log/device state; permanent 4xx failures and invalid tokens fail immediately, and only exhausted retryable deliveries are marked `failed`.

`showBody: false` replaces the body sent to Huawei with `你有一条新的 Muse 通知。`. `enabled: false` returns `409 notifications_disabled`. A foreground lease (`foreground_until > now`) suppresses delivery as `foreground`; otherwise a background local-receiver lease (`local_ready_until > now`) suppresses it as `local_active`. Suppressed notifications create no outbox or log row and consume no quota, and suppression automatically ends when its lease expires. `foregroundTtlSeconds: 0` or `localReadyTtlSeconds: 0` clears that lease immediately; omitted PATCH fields keep their current values. Minute, hourly, or daily quota exhaustion (defaults: 5/minute, 30/hour, 100/day per device) returns `429 rate_limited` with numeric `Retry-After`, `RateLimit-Limit`, `RateLimit-Remaining`, and `RateLimit-Reset` headers. Pairing claims use a 60-token bucket per client key that refills at one failed claim per second; over-limit responses use the same headers and do not impose a longer lock. Huawei token rejection `80300007` marks the token invalid and returns `410 device_token_invalid`; device status exposes `tokenValid: false` and the sanitized `lastFailureCode`, and a successful token re-registration clears the failure state. The Huawei click action is `musearkweb://thread/<threadId>` when a thread is supplied and `musearkweb://main` otherwise; every notification uses `foregroundShow: false`, the configured category, and `ttl: 600`.

## Security model

- D1 stores SHA-256 hashes of install credentials, pairing codes, and device keys; plaintext credentials are returned only at their intended client handoff.
- Push tokens, notification titles, and notification bodies are AES-256-GCM encrypted with `TOKEN_ENCRYPTION_KEY` and authenticated with field-specific associated data.
- A claim revokes the previous active device key for the installation. Device-key authorization is installation-scoped, and a revoked key cannot send notifications.
- Pairing-claim failure counts are scoped to the client key and use a 60-token bucket with one token refilled per second, without a five-minute lockout.
- `/mcp` never reads credentials from URL query strings or paths. It requires a device-key Bearer header and validates an optional same-origin `Origin` header.
- Error responses contain stable error codes or sanitized Huawei provider codes only. Logs and responses never include tokens, credentials, private keys, pairing codes, or device keys.

## Local verification

From `cloud/push-worker/`:

```text
npm install --no-package-lock --ignore-scripts
npm run typecheck
npm test
```

The test suite uses Node's built-in `node:sqlite` as an in-memory D1 mock, generates a real RSA-PSS key pair at runtime, verifies the PS256 JWT signature, checks the exact Huawei request payload, and exercises the REST and MCP flows. `npm test` emits a temporary `.test-dist/` directory and removes it before delivery; it is not a production artifact.
