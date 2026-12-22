# ArkWeb-Muse Push Kit Gateway

This directory contains the unified Huawei Push Kit gateway for ArkWeb-Muse.
It exposes the FunctionGraph/APIG handlers `index.handler`,
`index.worker_handler`, and `index.console_handler`.

## HTTP endpoints

- `GET /healthz`
- `POST /v1/pairings` with an installation credential
- `POST /v1/pairings/claim` with a one-time pairing code
- `POST /v1/notify` with `Authorization: Bearer <device_key>`
- `PATCH /v1/notify-devices/:installationId` with an installation credential; optional `enabled`, `showBody`, `foregroundTtlSeconds` (clamped 0..300), and `localReadyTtlSeconds` (clamped 0..180)
- `POST /mcp` with `Authorization: Bearer <device_key>`
- `DELETE /v1/device-keys/current` with an installation credential

`initializeStorage` adds the `foreground_until` and `local_ready_until`
presence columns to an existing `notify_devices` table. While either lease is
unexpired, `/v1/notify` returns `202 {"accepted": true, "suppressed":
"foreground" | "local_active"}` without sending Huawei Push or consuming quota;
MCP returns the same payload with `isError: false`. Timer-driven retries of
already-queued outbox rows also defer while a lease is active and resume after
expiry. `initializeStorage` also adds the `notify_outbox.leased_at` crash
recovery column; a row left in `sending` for more than 60 seconds is re-queued
(or failed after the retry budget), stale-lease reclaim and `finish()` are
guarded by the observed lease attempt so an old worker cannot clobber a newer
one, and unexpected worker dispatch exceptions are retried within the same
bounded attempt budget. Crash recovery is at-least-once: a crash after Huawei
accepted a notification but before the result was recorded can resend it.

The MCP surface supports `initialize`, `tools/list`, and `tools/call` for the
`notify(title, body, threadId?)` tool. Device keys and pairing codes are stored
only as hashes. Push tokens are encrypted at rest and never returned by the API.

## Required FunctionGraph variables

- `HUAWEI_SERVICE_ACCOUNT_JSON`
- `HUAWEI_PUSH_CATEGORY`
- `DATABASE_URL`
- `TOKEN_ENCRYPTION_KEY`

Optional limits are `PAIRING_CODE_TTL_SECONDS`, `NOTIFY_DAILY_LIMIT`, and
`NOTIFY_MINUTE_LIMIT`. The existing signed `reply.completed` event integration
uses `MUSE_PUSH_EVENT_SIGNING_KEY` when configured.

## Build

```text
python cloud/push/package.py cloud/push/dist/ArkWeb-Muse-FunctionGraph.zip
```

The ZIP contains only the gateway modules, database schemas, and production
Python dependencies. It does not contain certificates, private keys, tokens,
pairing codes, device keys, or the removed Linux/Gadget SDK receiver.
