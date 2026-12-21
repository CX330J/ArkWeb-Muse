"""FunctionGraph APIG, scheduled delivery, and private pilot entry points."""
import base64
import binascii
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache
import hashlib
import hmac
import json
import logging
import os
from pathlib import Path
import re
import time
import unicodedata
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from cryptography.exceptions import UnsupportedAlgorithm
from huawei import HuaweiPush, PushFailure, MAX_NOTIFICATION_BYTES
from storage import PushStore, REPLY_TTL, LOCAL_LEASE_TTL, LOCAL_CLAIM_TTL
from notify_store import NotifyStore, NOTIFY_TTL

ID = re.compile(r"[A-Za-z0-9._:-]{1,128}")
OPAQUE = re.compile(r"[0-9a-f]{32}")
BEARER = re.compile(r"[A-Za-z0-9_-]{43}")
INSTALL_CREDENTIAL = re.compile(r"[0-9a-f]{64}")
NOTIFY_CODE = re.compile(r"[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}")
THREAD_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
PAIRING = re.compile(r"[A-Za-z0-9_-]{32}")
TOKEN = re.compile(r"[A-Za-z0-9_+./=:-]{24,512}")
BINDING = re.compile(r"/v1/push-bindings/([0-9a-f]{32})(/test|/presence|/local-claims)?")
LINK = re.compile(r"/v1/push-links/([0-9a-f]{32})/open")
ALLOWED_HOSTS = {"muse.ai", "www.muse.ai", "app.muse.ai"}
ROUTE = re.compile(r"/(?:chat|chats|conversation|conversations|thread|threads)(?:/[A-Za-z0-9._~-]+)?/?")
ROUTE_KEYS = {"session", "sessionId", "session_id", "chat", "chatId", "chat_id", "thread", "threadId",
              "thread_id", "conversation", "conversationId", "conversation_id"}
TITLE_ONLY = "Muse 有一条新回复"
MAX_REQUEST_BYTES = 16384
LOG = logging.getLogger(__name__)


class BadRequest(Exception):
    def __init__(self, status, code):
        super().__init__(code)
        self.status = status
        self.code = code


def text_field(data, key, pattern):
    value = data.get(key)
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise BadRequest(400, "invalid_" + key)
    return value


def safe_route(raw):
    if not isinstance(raw, str) or len(raw) > 1500 or "\r" in raw or "\n" in raw:
        raise BadRequest(400, "invalid_url")
    try:
        target = urlsplit(raw)
        if (target.scheme != "https" or target.netloc not in ALLOWED_HOSTS or
                (target.path not in ("", "/") and not ROUTE.fullmatch(target.path))):
            raise ValueError()
        query = [
            (key, value) for key, value in parse_qsl(target.query, max_num_fields=20)
            if key in ROUTE_KEYS and ID.fullmatch(value)
        ]
        fragment = target.fragment if ROUTE.fullmatch(target.fragment) else ""
        return urlunsplit(("https", target.netloc, target.path or "/", urlencode(query), fragment))
    except ValueError:
        raise BadRequest(400, "invalid_url") from None


def preview_text(value):
    if not isinstance(value, str):
        return ""
    return "".join(character for character in value if character in "\n\t" or
                   unicodedata.category(character) not in ("Cc", "Cs"))[:120]


def json_body(event):
    body = event.get("body")
    if not isinstance(body, str):
        raise BadRequest(400, "invalid_body")
    if len(body) > MAX_REQUEST_BYTES * 2:
        raise BadRequest(413, "body_too_large")
    try:
        raw = base64.b64decode(body, validate=True) if event.get("isBase64Encoded") is True else body.encode()
        if len(raw) > MAX_REQUEST_BYTES:
            raise BadRequest(413, "body_too_large")
        data = json.loads(raw)
    except (binascii.Error, ValueError):
        raise BadRequest(400, "invalid_json") from None
    if not isinstance(data, dict):
        raise BadRequest(400, "invalid_json")
    return raw, data


def response(status, data):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"},
        "body": json.dumps(data, ensure_ascii=False),
        "isBase64Encoded": False,
    }


class PushApi:
    def __init__(self, store, push, *, account_event_secret=None, sdk_enabled=False,
                 notify_daily_limit=60, notify_minute_limit=5, pairing_ttl=600, clock=time.time):
        self.store = store
        self.push = push
        self.notify = NotifyStore(store)
        self.account_event_secret = account_event_secret
        self.sdk_enabled = sdk_enabled
        self.notify_daily_limit = notify_daily_limit
        self.notify_minute_limit = notify_minute_limit
        self.pairing_ttl = pairing_ttl
        self._sdk = None
        self.clock = clock

    @property
    def sdk(self):
        if self._sdk is None:
            from sdk_store import SdkStore
            self._sdk = SdkStore(self.store)
        return self._sdk

    def authorize(self, headers, installation=""):
        access = headers.get("authorization", "")
        if not access.startswith("Bearer ") or not BEARER.fullmatch(access[7:]):
            raise BadRequest(401, "invalid_credential")
        identity = self.store.authenticate(access[7:])
        if identity is None:
            raise BadRequest(401, "invalid_credential")
        if installation and identity["installation_id"] != installation:
            raise BadRequest(404, "not_found")
        return identity

    def signed_account_event(self, headers, body, now):
        if not self.account_event_secret:
            raise BadRequest(404, "account_events_unavailable")
        sent = headers.get("x-muse-event-time", "")
        supplied = headers.get("x-muse-event-signature", "")
        if not re.fullmatch(r"[0-9]{1,12}", sent) or abs(now - int(sent)) > 300:
            raise BadRequest(401, "invalid_event_signature")
        expected = hmac.new(self.account_event_secret, sent.encode() + b"." + body, hashlib.sha256).hexdigest()
        if not re.fullmatch(r"[0-9a-f]{64}", supplied) or not hmac.compare_digest(expected, supplied):
            raise BadRequest(401, "invalid_event_signature")

    def status(self, binding):
        if binding is None:
            raise BadRequest(401, "invalid_credential")
        sdk = self.sdk.status(binding["account_id"], int(self.clock())) if self.sdk_enabled else {
            "sdkConfigured": False, "sdkState": "off", "sdkLastSeen": 0, "sdkReady": False,
        }
        return {
            "state": binding["state"],
            "scope": binding["scope"],
            "replyEnabled": (bool(self.account_event_secret) or sdk["sdkConfigured"]) and binding["scope"] == "account"
            and binding["state"] == "active",
            **sdk,
        }

    def route(self, event):
        method = event.get("httpMethod")
        path = event.get("path")
        if not isinstance(method, str) or not isinstance(path, str):
            raise BadRequest(400, "invalid_request")
        header_fields = event.get("headers")
        headers = {str(k).lower(): str(v) for k, v in header_fields.items()} if isinstance(header_fields, dict) else {}
        now = int(self.clock())

        if method == "GET" and path == "/healthz":
            return response(200, {"service": "arkweb-notify"})
        if path == "/mcp":
            return self.route_mcp(event, headers, now)
        notify_route = self.route_notify(method, path, headers, event, now)
        if notify_route is not None:
            return notify_route

        if path.endswith(("/sdk", "/conversations")):
            from sdk_api import route_sdk
            routed = route_sdk(self, event, headers, now)
            if routed is not None:
                return routed

        if method == "POST" and path == "/v1/push-pairings/claim":
            _, data = json_body(event)
            code = text_field(data, "code", PAIRING)
            installation = text_field(data, "installationId", OPAQUE)
            binding = self.store.claim_pairing(code, installation, now)
            if binding is None:
                raise BadRequest(403, "invalid_pairing")
            return response(201, binding)

        if method == "POST" and path in ("/v1/authorized-pairings", "/v1/muse-events"):
            raw, data = json_body(event)
            self.signed_account_event(headers, raw, now)
            account_id = text_field(data, "accountId", ID)
            if path == "/v1/authorized-pairings":
                return response(201, {"code": self.store.issue_pairing(account_id, "account", now)})
            if data.get("type") != "reply.completed":
                raise BadRequest(400, "unsupported_event")
            finished_at = data.get("finishedAt")
            if type(finished_at) is not int or not now - REPLY_TTL <= finished_at <= now + 60:
                raise BadRequest(400, "invalid_finishedAt")
            accepted = {
                "accountId": account_id,
                "conversationId": text_field(data, "conversationId", ID),
                "replyId": text_field(data, "replyId", ID),
                "finishedAt": finished_at,
                "url": safe_route(data.get("url")),
            }
            jobs = self.store.enqueue_reply(accepted, preview_text(data.get("preview")), now)
            self.send_jobs(jobs[:8])
            return response(202, {"queued": len(jobs)})

        match = BINDING.fullmatch(path)
        if match:
            identity = self.authorize(headers, match[1])
            if method == "POST" and match[2] == "/local-claims":
                _, data = json_body(event)
                lease_id = text_field(data, "leaseId", OPAQUE)
                conversation = text_field(data, "conversationId", ID)
                reply = text_field(data, "replyId", ID)
                ttl = data.get("ttlSeconds")
                if type(ttl) is not int or ttl not in (0, LOCAL_CLAIM_TTL):
                    raise BadRequest(400, "invalid_ttlSeconds")
                result = self.store.claim_local(identity, lease_id, conversation, reply, ttl, now)
                if result is None:
                    raise BadRequest(409, "binding_inactive")
                result["leaseRemainingSeconds"] = max(0, result["leaseExpiresAt"] - now)
                if ttl == 0:
                    self.send_jobs(self.store.pending_for_binding(identity["id"], now))
                return response(200, result)
            if method == "POST" and match[2] == "/presence":
                _, data = json_body(event)
                lease_id = text_field(data, "leaseId", OPAQUE)
                ttl = data.get("ttlSeconds")
                if type(ttl) is not int or ttl not in (0, LOCAL_LEASE_TTL):
                    raise BadRequest(400, "invalid_ttlSeconds")
                handled = None
                if "handled" in data:
                    value = data["handled"]
                    if not isinstance(value, dict):
                        raise BadRequest(400, "invalid_handled")
                    handled = {"conversationId": text_field(value, "conversationId", ID),
                               "replyId": text_field(value, "replyId", ID)}
                presence = self.store.set_presence(identity, lease_id, ttl, handled, now)
                if presence is None:
                    raise BadRequest(409, "binding_inactive")
                if presence["released"]:
                    self.send_jobs(self.store.pending_for_binding(identity["id"], now))
                return response(200, presence)
            if method == "POST" and match[2] == "/test":
                job = self.store.enqueue_test(identity, now)
                if not job:
                    raise BadRequest(409, "test_temporarily_unavailable")
                self.send_jobs([job])
                return response(202, self.status(self.store.binding(identity)))
            if method == "GET" and not match[2]:
                return response(200, self.status(self.store.binding(identity)))
            if method == "DELETE" and not match[2]:
                revoked = self.store.set_binding(identity, "", False, False, revoke=True)
                return response(200, self.status(revoked))
            if method == "PUT" and not match[2]:
                _, data = json_body(event)
                enabled = data.get("enabled")
                preview = data.get("previewEnabled", False)
                if type(enabled) is not bool or type(preview) is not bool:
                    raise BadRequest(400, "invalid_binding")
                token = text_field(data, "token", TOKEN) if enabled else ""
                binding = self.store.set_binding(identity, token, preview, enabled)
                return response(200, self.status(binding))

        match = LINK.fullmatch(path)
        if method == "POST" and match:
            identity = self.authorize(headers)
            opened = self.store.open_delivery(identity, match[1], now)
            if opened is None:
                raise BadRequest(404, "not_found")
            delivery, binding = opened
            return response(200, {**delivery, **self.status(binding)})
        raise BadRequest(404, "not_found")

    def route_notify(self, method, path, headers, event, now):
        device_path = re.fullmatch(r"/v1/notify-devices/([0-9a-f]{32})", path)
        if device_path:
            installation = device_path[1]
            credential = self.notify_authorize_installation(headers)
            if method == "GET":
                status = self.notify.device_status(installation, credential)
                if status is None:
                    raise BadRequest(404, "not_found")
                return response(200, status)
            if method == "PUT":
                _, data = json_body(event)
                token = text_field(data, "pushToken", TOKEN)
                enabled = data.get("enabled", True)
                show_body = data.get("showBody", True)
                if type(enabled) is not bool or type(show_body) is not bool:
                    raise BadRequest(400, "invalid_preferences")
                if not self.notify.register_device(installation, credential, token, enabled, show_body, now):
                    raise BadRequest(401, "invalid_credential")
                status = self.notify.device_status(installation, credential)
                return response(200, status)
            if method == "PATCH":
                _, data = json_body(event)
                enabled = data.get("enabled")
                show_body = data.get("showBody")
                if type(enabled) is not bool or type(show_body) is not bool:
                    raise BadRequest(400, "invalid_preferences")
                if not self.notify.set_preferences(installation, credential, enabled, show_body, now):
                    raise BadRequest(404, "not_found")
                return response(200, self.notify.device_status(installation, credential))
            if method == "DELETE":
                if not self.notify.revoke_current_key(installation, credential, now):
                    raise BadRequest(404, "not_found")
                return response(200, {"revoked": True})
            raise BadRequest(405, "method_not_allowed")

        if method == "POST" and path == "/v1/pairings":
            credential = self.notify_authorize_installation(headers)
            installation = self.installation_from_credential(credential)
            pairing = self.notify.create_pairing(installation, credential, now, self.pairing_ttl)
            if pairing is None:
                raise BadRequest(404, "not_found")
            return response(201, pairing)

        if method == "DELETE" and path == "/v1/device-keys/current":
            credential = self.notify_authorize_installation(headers)
            installation = self.installation_from_credential(credential)
            if not self.notify.revoke_current_key(installation, credential, now):
                raise BadRequest(404, "not_found")
            return response(200, {"revoked": True})

        if method == "POST" and path == "/v1/pairings/claim":
            _, data = json_body(event)
            code = text_field(data, "code", NOTIFY_CODE)
            client_key = self.client_key(event, headers)
            outcome, device_key = self.notify.claim_pairing(code, now, client_key)
            if outcome == "rate_limited":
                raise BadRequest(429, "rate_limited")
            if outcome != "ok":
                raise BadRequest(403, "invalid_pairing")
            return response(201, {"deviceKey": device_key, "scope": "notify"})

        if method == "POST" and path == "/v1/notify":
            credential = self.notify_authorize_device(headers)
            _, data = json_body(event)
            title = self.notify_text(data, "title", 100, required=True)
            body = self.notify_text(data, "body", 1000, required=False)
            thread_id = data.get("threadId", "")
            if not isinstance(thread_id, str) or (thread_id and not THREAD_ID.fullmatch(thread_id)):
                raise BadRequest(400, "invalid_threadId")
            return self.enqueue_notification(credential, title, body, thread_id, now)
        return None

    @staticmethod
    def client_key(event, headers):
        context = event.get("requestContext")
        source = context.get("sourceIp", "") if isinstance(context, dict) else ""
        if isinstance(source, str) and source:
            return source
        forwarded = headers.get("x-forwarded-for", "")
        if isinstance(forwarded, str) and forwarded:
            return forwarded.split(",", 1)[0].strip()
        return "unknown"

    @staticmethod
    def notify_text(data, name, maximum, *, required):
        value = data.get(name)
        if not isinstance(value, str):
            raise BadRequest(400, "invalid_" + name)
        value = "".join(character for character in value
                        if character in "\n\t" or not unicodedata.category(character).startswith("C")).strip()
        if (required and not value) or len(value) > maximum:
            raise BadRequest(400, "invalid_" + name)
        return value

    @staticmethod
    def bearer(headers, pattern, error="invalid_credential"):
        access = headers.get("authorization", "")
        if not access.startswith("Bearer ") or not pattern.fullmatch(access[7:]):
            raise BadRequest(401, error)
        return access[7:]

    def notify_authorize_installation(self, headers):
        return self.bearer(headers, INSTALL_CREDENTIAL)

    def notify_authorize_device(self, headers):
        return self.bearer(headers, BEARER)

    def installation_from_credential(self, credential):
        with self.store.transaction() as db:
            row = db.execute(
                "SELECT installation_id FROM notify_devices WHERE credential_hash = ?",
                (hashlib.sha256(credential.encode()).hexdigest(),),
            ).fetchone()
        if row is None:
            raise BadRequest(401, "invalid_credential")
        return row["installation_id"]

    def enqueue_notification(self, credential, title, body, thread_id, now):
        if not getattr(self.push, "category", ""):
            raise BadRequest(503, "notify_not_configured")
        size_check = getattr(self.push, "notification_size", None)
        if callable(size_check) and size_check(title, body, thread_id, ttl=NOTIFY_TTL) > MAX_NOTIFICATION_BYTES:
            raise BadRequest(400, "notification_too_large")
        outcome, delivery_id = self.notify.enqueue(
            credential, title, body, thread_id, now, self.notify_daily_limit, self.notify_minute_limit,
        )
        if outcome == "invalid_credential":
            raise BadRequest(401, outcome)
        if outcome == "notifications_disabled":
            raise BadRequest(409, outcome)
        if outcome == "rate_limited":
            raise BadRequest(429, outcome)
        self.send_notify_jobs([delivery_id])
        return response(202, {"accepted": True, "deliveryId": delivery_id})

    def route_mcp(self, event, headers, now):
        if event.get("httpMethod") != "POST":
            return {"statusCode": 405, "headers": {
                "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store",
                "Allow": "POST",
            }, "body": json.dumps({"error": "method_not_allowed"}), "isBase64Encoded": False}
        origin = headers.get("origin", "")
        if origin:
            host = headers.get("host", "")
            context = event.get("requestContext")
            if not host and isinstance(context, dict):
                host = str(context.get("domainName", ""))
            try:
                parsed_origin = urlsplit(origin)
                if (parsed_origin.scheme != "https" or not host or parsed_origin.netloc.lower() != host.lower()
                        or parsed_origin.path or parsed_origin.query or parsed_origin.fragment):
                    return self.mcp_error(None, -32600, "Invalid Origin", http_status=403)
            except ValueError:
                return self.mcp_error(None, -32600, "Invalid Origin", http_status=403)
        credential = self.notify_authorize_device(headers)
        _, data = json_body(event)
        request_id = data.get("id")
        method = data.get("method")
        if data.get("jsonrpc") != "2.0" or not isinstance(method, str):
            return self.mcp_error(request_id, -32600, "Invalid Request",
                                  http_status=400 if headers.get("mcp-protocol-version") == "2026-07-28" else 200)
        modern = headers.get("mcp-protocol-version") == "2026-07-28"
        if modern:
            params = data.get("params")
            meta = params.get("_meta") if isinstance(params, dict) else None
            protocol = meta.get("io.modelcontextprotocol/protocolVersion") if isinstance(meta, dict) else None
            capabilities = meta.get("io.modelcontextprotocol/clientCapabilities") if isinstance(meta, dict) else None
            if (request_id is None or protocol != "2026-07-28" or not isinstance(capabilities, dict)
                    or headers.get("mcp-method") != method):
                return self.mcp_error(request_id, -32602, "Invalid protocol metadata", http_status=400)
            if method == "tools/call":
                tool_name = params.get("name") if isinstance(params, dict) else None
                if headers.get("mcp-name") != tool_name:
                    return self.mcp_error(request_id, -32020, "Invalid tool name header", http_status=400)
        elif headers.get("mcp-protocol-version"):
            return self.mcp_error(request_id, -32001, "Unsupported protocol version")
        if method == "notifications/initialized" and request_id is None:
            return {"statusCode": 202, "headers": {"Cache-Control": "no-store"}, "body": "",
                    "isBase64Encoded": False}
        if method == "server/discover" and modern:
            return self.mcp_result(request_id, {
                "supportedVersions": ["2026-07-28"],
                "capabilities": {"tools": {}},
                "instructions": "Use notify to send a concise ArkWeb phone notification.",
                "_meta": {"io.modelcontextprotocol/serverInfo": {
                    "name": "arkweb-notify", "version": "1.0.0",
                }},
                "ttlMs": 0,
                "cacheScope": "private",
                "resultType": "complete",
            })
        if modern and method == "initialize":
            return self.mcp_error(request_id, -32601, "Method not found", http_status=400)
        if method == "initialize":
            params = data.get("params")
            requested = params.get("protocolVersion") if isinstance(params, dict) else ""
            supported = {"2025-11-25", "2025-06-18", "2025-03-26"}
            protocol_version = requested if requested in supported else "2025-11-25"
            result = {
                "protocolVersion": protocol_version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "arkweb-notify", "version": "1.0.0"},
            }
            return self.mcp_result(request_id, result)
        if method == "tools/list":
            return self.mcp_result(request_id, {"tools": [{
                "name": "notify",
                "description": "向已连接的 ArkWeb 手机发送一条通知。",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "maxLength": 100},
                        "body": {"type": "string", "maxLength": 1000},
                        "threadId": {"type": "string", "pattern": "^[A-Za-z0-9_-]{1,128}$"},
                    },
                    "required": ["title", "body"],
                    "additionalProperties": False,
                },
            }], "ttlMs": 0, "cacheScope": "private"})
        if method == "tools/call":
            params = data.get("params")
            if not isinstance(params, dict) or params.get("name") != "notify":
                return self.mcp_error(request_id, -32602, "Unknown tool", http_status=400 if modern else 200)
            args = params.get("arguments", {})
            if not isinstance(args, dict) or set(args) - {"title", "body", "threadId"}:
                return self.mcp_error(request_id, -32602, "Invalid tool arguments",
                                      http_status=400 if modern else 200)
            try:
                title = self.notify_text(args, "title", 100, required=True)
                body = self.notify_text(args, "body", 1000, required=False)
                thread_id = args.get("threadId", "")
                if not isinstance(thread_id, str) or (thread_id and not THREAD_ID.fullmatch(thread_id)):
                    raise BadRequest(400, "invalid_threadId")
                accepted = self.enqueue_notification(credential, title, body, thread_id, now)
                payload = json.loads(accepted["body"])
                return self.mcp_result(request_id, {
                    "content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}],
                    "structuredContent": payload,
                    "isError": False,
                })
            except BadRequest as error:
                return self.mcp_result(request_id, {
                    "content": [{"type": "text", "text": error.code}],
                    "isError": True,
                })
        return self.mcp_error(request_id, -32601, "Method not found", http_status=404 if modern else 200)

    @staticmethod
    def mcp_result(request_id, result):
        result.setdefault("_meta", {"io.modelcontextprotocol/serverInfo": {
            "name": "arkweb-notify", "version": "1.0.0",
        }})
        return {
            "statusCode": 200,
            "headers": {"Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"},
            "body": json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}, ensure_ascii=False),
            "isBase64Encoded": False,
        }

    @staticmethod
    def mcp_error(request_id, code, message, *, http_status=200):
        return {
            "statusCode": http_status,
            "headers": {"Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"},
            "body": json.dumps({"jsonrpc": "2.0", "id": request_id,
                                "error": {"code": code, "message": message}}, ensure_ascii=False),
            "isBase64Encoded": False,
        }

    def handle(self, event):
        try:
            return self.route(event)
        except BadRequest as error:
            return response(error.status, {"error": error.code})
        except Exception as error:
            LOG.error("Push API failure: %s", type(error).__name__)
            return response(503, {"error": "temporarily_unavailable"})

    def send_jobs(self, jobs):
        if not jobs:
            return
        with ThreadPoolExecutor(max_workers=4) as worker:
            pending = [worker.submit(self.send_job, job) for job in jobs]
            for future in pending:
                try:
                    future.result()
                except Exception as error:
                    # A partial failure leaves that job's lease available for retry.
                    LOG.error("Push delivery failure: %s", type(error).__name__)

    def send_job(self, job_id):
        job = self.store.lease(job_id, int(self.clock()))
        if not job:
            return
        # Disabling the authorized event integration also pauses previously queued production work.
        sdk_authorized = self.sdk_enabled and self.sdk.configured(job["account_id"])
        if not job["is_test"] and not self.account_event_secret and not sdk_authorized:
            self.store.finish(job_id, job, int(self.clock()))
            return
        try:
            self.push.send(job["token"], job["binding_id"], job_id, job["body"] or TITLE_ONLY,
                           test=bool(job["is_test"]), ttl=job["expires_at"] - int(self.clock()))
        except PushFailure as error:
            self.store.finish(job_id, job, int(self.clock()), retryable=error.retryable,
                              invalid_token=error.invalid_token)
            return
        self.store.finish(job_id, job, int(self.clock()), accepted=True)

    def send_notify_jobs(self, jobs):
        if not jobs:
            return
        with ThreadPoolExecutor(max_workers=4) as worker:
            pending = [worker.submit(self.send_notify_job, job) for job in jobs]
            for future in pending:
                try:
                    future.result()
                except Exception as error:
                    LOG.error("Notify delivery failure: %s", type(error).__name__)

    def send_notify_job(self, delivery_id):
        job = self.notify.lease(delivery_id, int(self.clock()))
        if not job:
            return
        try:
            self.push.send_notification(job["token"], job["title"], job["body"], job["thread_id"],
                                        ttl=job["expires_at"] - int(self.clock()))
        except PushFailure as error:
            self.notify.finish(delivery_id, job, int(self.clock()), retryable=error.retryable,
                               provider_code=error.provider_code)
            return
        except (AttributeError, ValueError):
            self.notify.finish(delivery_id, job, int(self.clock()), retryable=False)
            return
        self.notify.finish(delivery_id, job, int(self.clock()), accepted=True)


@lru_cache(maxsize=1)
def huawei():
    serialized = os.getenv("HUAWEI_SERVICE_ACCOUNT_JSON") or os.environ["HUAWEI_PUSH_SERVICE_ACCOUNT_JSON"]
    account = json.loads(serialized)
    category = os.getenv("HUAWEI_PUSH_CATEGORY", os.getenv("HUAWEI_PUSH_APPROVED_CATEGORY", "")).strip()
    return HuaweiPush(account, category)


@lru_cache(maxsize=1)
def api():
    encoded = os.getenv("TOKEN_ENCRYPTION_KEY") or os.environ["MUSE_PUSH_DATA_KEY"]
    data_key = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4))
    dsn = os.getenv("DATABASE_URL") or os.environ["MUSE_PUSH_DATABASE_URL"]
    store = PushStore(dsn, data_key)
    secret = None
    if os.getenv("MUSE_PUSH_ACCOUNT_EVENTS") == "enabled":
        secret = os.environ["MUSE_PUSH_EVENT_SIGNING_KEY"].encode()
        if len(secret) < 32 or not huawei().category:
            raise ValueError("account events require a trusted signer and an approved category")
    return PushApi(store, huawei(), account_event_secret=secret,
                   sdk_enabled=os.getenv("MUSE_PUSH_SDK") == "enabled",
                   notify_daily_limit=int(os.getenv("NOTIFY_DAILY_LIMIT", "60")),
                   notify_minute_limit=int(os.getenv("NOTIFY_MINUTE_LIMIT", "5")),
                   pairing_ttl=int(os.getenv("PAIRING_CODE_TTL_SECONDS", "600")))


def handler(event, context):
    """Use as the HTTPS/APIG entry point."""
    try:
        return api().handle(event)
    except Exception as error:
        LOG.error("Push configuration failure: %s", type(error).__name__)
        return response(503, {"error": "temporarily_unavailable"})


def worker_handler(event, context):
    """Use with a FunctionGraph timer trigger, not with APIG."""
    service = api()
    jobs = service.store.due(int(service.clock()))
    service.send_jobs(jobs)
    notify_jobs = service.notify.due(int(service.clock()))
    service.send_notify_jobs(notify_jobs)
    return {"attempted": len(jobs) + len(notify_jobs)}


def check_console_setup():
    credential = "missing"
    if os.getenv("HUAWEI_SERVICE_ACCOUNT_JSON") or os.getenv("HUAWEI_PUSH_SERVICE_ACCOUNT_JSON"):
        try:
            huawei()
            credential = "configured"
        except (AttributeError, KeyError, TypeError, ValueError, UnsupportedAlgorithm):
            credential = "invalid"

    token = os.getenv("MUSE_PUSH_TEST_TOKEN", "")
    device = "missing" if not token else "configured" if TOKEN.fullmatch(token) else "invalid"
    return {"serviceAccount": credential, "deviceToken": device,
            "readyToSend": credential == "configured" and device == "configured"}


def console_handler(event, context):
    """Private FunctionGraph function for own-device trials. Never attach an HTTP trigger."""
    if os.getenv("MUSE_PUSH_CONSOLE_PILOT") != "enabled" or not isinstance(event, dict) or event.get("httpMethod"):
        return {"error": "pilot_disabled"}
    command = event.get("command")
    if command == "checkSetup":
        return check_console_setup()
    if command == "checkRuntime":
        try:
            from musegadget.link_client import LinkSession
            from musegadget import muse_api, server_hosts
            sdk_available = bool(LinkSession and muse_api and server_hosts)
        except ImportError:
            sdk_available = False
        version = Path(__file__).with_name("MUSE_SDK_VERSION")
        return {"protocolVersion": 2, "sdkAvailable": sdk_available,
                "sdkRevision": version.read_text(encoding="utf-8").strip() if version.is_file() else "",
                "entries": ["index.handler", "index.worker_handler", "index.console_handler", "sdk_receiver.handler"]}
    if command in ("initializeStorage", "importSdkPairing", "issueSdkPairing", "checkService"):
        return sdk_console(command)
    if command in ("testPush", "testNormalPush"):
        setup = check_console_setup()
        if not setup["readyToSend"]:
            return {"accepted": False, "error": "pilot_not_configured", **setup}
        test_mode = command == "testPush"
        try:
            huawei().send(os.environ["MUSE_PUSH_TEST_TOKEN"], "", "",
                          "ArkWeb-Muse 已连接华为 Push Kit。", test=test_mode)
        except PushFailure as error:
            return {"accepted": False, "error": str(error), "providerCode": error.provider_code}
        return {"accepted": True}
    if command == "issuePairing":
        service = api()
        account = text_field({"accountId": os.environ["MUSE_PUSH_PILOT_ACCOUNT"]}, "accountId", ID)
        return {"code": service.store.issue_pairing(account, "test", int(service.clock()))}
    return {"error": "unknown_command"}


def sdk_console(command):
    """Private setup operations. Secrets come only from encrypted environment configuration."""
    try:
        service = api()
        if command == "initializeStorage":
            service.store.initialize()
            service.sdk.initialize()
            return {"initialized": True}
        account = text_field({"accountId": os.environ.get("MUSE_PUSH_PILOT_ACCOUNT")}, "accountId", ID)
        if command == "importSdkPairing":
            if not service.sdk_enabled:
                return {"error": "sdk_disabled"}
            pairing = json.loads(os.environ["MUSE_PUSH_SDK_PAIRING_JSON"])
            version = service.sdk.configure(account, pairing, os.getenv("MUSE_PUSH_SDK_TOKEN", ""),
                                            int(service.clock()))
            return {"configured": True, "version": version}
        if command == "issueSdkPairing":
            if not service.sdk_enabled or not service.sdk.configured(account):
                return {"error": "sdk_pairing_required"}
            return {"code": service.store.issue_pairing(account, "account", int(service.clock()))}
        service.store.due(int(service.clock()), limit=1)
        return {"database": "ready", "sdkEnabled": service.sdk_enabled,
                **service.sdk.status(account, int(service.clock())), **check_console_setup()}
    except Exception as error:
        LOG.error("Push setup failure: %s", type(error).__name__)
        return {"error": "setup_incomplete", "operation": command}
