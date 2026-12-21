# ArkWeb-Muse Push Kit Gateway

This directory contains the unified Huawei Push Kit gateway for ArkWeb-Muse.
It exposes the FunctionGraph/APIG handlers `index.handler`,
`index.worker_handler`, and `index.console_handler`.

## HTTP endpoints

- `GET /healthz`
- `POST /v1/pairings` with an installation credential
- `POST /v1/pairings/claim` with a one-time pairing code
- `POST /v1/notify` with `Authorization: Bearer <device_key>`
- `POST /mcp` with `Authorization: Bearer <device_key>`
- `DELETE /v1/device-keys/current` with an installation credential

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
