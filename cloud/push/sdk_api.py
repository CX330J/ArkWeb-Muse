"""Authenticated device endpoints for the read-only Muse SDK receiver.

Pairing credentials are provisioned through the private console, never from an
unverified account id supplied by a phone. A binding can register only its own
account's page routes; API responses never include SDK credentials.
"""
import re
from urllib.parse import parse_qsl, urlsplit

from index import BadRequest, ID, json_body, response, safe_route, text_field

SDK_ROUTE = re.compile(r"/v1/push-bindings/([0-9a-f]{32})/(sdk|conversations)")
CONVERSATION_PATH = re.compile(r"/(?:chat|chats|conversation|conversations|thread|threads)/([A-Za-z0-9._~-]+)/?")
CONVERSATION_KEYS = {"session", "sessionId", "session_id", "chat", "chatId", "chat_id",
                     "thread", "threadId", "thread_id", "conversation", "conversationId", "conversation_id"}


def conversation_route(raw, conversation):
    """Keep a recorded page address only when it names the claimed chat."""
    route = safe_route(raw)
    parsed = urlsplit(route)
    path = parsed.fragment if parsed.fragment.startswith("/") else parsed.path
    match = CONVERSATION_PATH.fullmatch(path)
    ids = {value for key, value in parse_qsl(parsed.query) if key in CONVERSATION_KEYS}
    if match:
        ids.add(match[1])
    if ids:
        if ids != {conversation}:
            raise BadRequest(400, "conversation_url_mismatch")
    elif conversation != "main" or path not in ("/", "/chat", "/chat/", "/chats", "/chats/"):
        raise BadRequest(400, "conversation_url_mismatch")
    return route


def route_sdk(service, event, headers, now):
    match = SDK_ROUTE.fullmatch(event["path"])
    if match is None:
        return None
    if not service.sdk_enabled:
        raise BadRequest(404, "sdk_unavailable")
    identity = service.authorize(headers, match[1])
    binding = service.store.binding(identity)
    if binding is None:
        raise BadRequest(401, "invalid_credential")
    if event["httpMethod"] == "GET" and match[2] == "sdk":
        return response(200, service.status(binding))
    if event["httpMethod"] == "POST" and match[2] == "conversations":
        if binding["scope"] != "account" or binding["state"] == "off":
            raise BadRequest(409, "account_binding_required")
        _, data = json_body(event)
        conversation = text_field(data, "conversationId", ID)
        route = conversation_route(data.get("url"), conversation)
        if not service.sdk.track_conversation(identity, conversation, route, now):
            raise BadRequest(409, "conversation_registration_unavailable")
        return response(200, {"registered": True})
    raise BadRequest(405, "method_not_allowed")
