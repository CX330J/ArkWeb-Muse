#!/usr/bin/env python3
"""Send an ArkWeb notification from a private runner directly to Huawei Push Kit."""
import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import re
import sys
import time
from urllib.request import HTTPRedirectHandler, build_opener

from huawei import MAX_NOTIFICATION_TTL, DirectPushBodyTooLarge, HuaweiPush, PushFailure, is_direct_push_profile


TARGETS = {
    "muse": ("https://muse.ai/", "https://muse.ai/thread/"),
    "chatgpt": ("https://chatgpt.com/", "https://chatgpt.com/c/"),
    "gemini": ("https://gemini.google.com/app", "https://gemini.google.com/app/"),
}
DEVICE_FIELDS = {"version", "app", "token", "pushProfileId", "profileId", "serviceId"}
ACCOUNT_FIELDS = ("project_id", "key_id", "sub_account", "private_key")
CATEGORIES = {
    "ACCOUNT", "DEVICE_REMINDER", "EXPRESS", "FINANCE", "HEALTH", "IM",
    "MAIL", "MARKETING", "MISS_CALL", "SUBSCRIPTION", "TRAVEL", "VOIP", "WORK",
}
PROFILE_IDS = {
    "muse": re.compile(r"[A-Za-z0-9_-]{1,128}"),
    "omni": re.compile(r"[A-Za-z0-9_-]{1,160}"),
}
SESSION_ID = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}")
TOKEN = re.compile(r"[\x21-\x7e]{1,4096}")
MAX_CONFIG_BYTES = 32768
MAX_MESSAGE_FILE_BYTES = 65536


class InputError(ValueError):
    pass


@dataclass(frozen=True, repr=False)
class Device:
    app: str
    token: str
    push_profile_id: str
    profile_id: str
    service_id: str


class PrivateArguments(argparse.ArgumentParser):
    def error(self, message):
        # argparse normally echoes invalid values; they could contain pasted secrets.
        raise InputError("invalid_arguments")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        # Only the configured Huawei hostname may see the signed request.
        return None


def _options(argv):
    parser = PrivateArguments(
        description="Build or send an ArkWeb notification using a private Huawei service account.",
        allow_abbrev=False,
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="build and sign the request offline")
    mode.add_argument("--send", action="store_true", help="submit one request directly to Huawei")
    parser.add_argument("--device-config", required=True, help="path to the private JSON copied from ArkWeb")
    parser.add_argument("--service-account", required=True, help="path to the private Huawei service account JSON")
    parser.add_argument("--target", required=True, choices=("main", "thread"))
    parser.add_argument("--session", help="opaque conversation ID; required for --target thread")
    parser.add_argument("--category", default="MARKETING", choices=sorted(CATEGORIES))
    parser.add_argument("--ttl", type=int, default=600, help="maximum offline retention time in seconds")
    parser.add_argument("--testMessage", "--test-message", dest="test_message", action="store_true",
                        help="mark the Huawei request as a test message")
    message = parser.add_mutually_exclusive_group()
    message.add_argument("--message-file", help="read title and body from a UTF-8 JSON file")
    message.add_argument("--message-stdin", action="store_true", help="read title and body as JSON from stdin")
    result = parser.parse_args(argv)
    if not 1 <= result.ttl <= MAX_NOTIFICATION_TTL:
        raise InputError("invalid_ttl")
    return result


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON property")
        result[key] = value
    return result


def _read_object(stream, limit, error):
    try:
        data = stream.read(limit + 1)
        if len(data) > limit:
            raise ValueError("oversized JSON")
        obj = json.loads(data.decode("utf-8-sig"), object_pairs_hook=_unique_object)
        if not isinstance(obj, dict):
            raise ValueError("expected a JSON object")
        return obj
    except (OSError, ValueError, RecursionError) as exc:
        raise InputError(error) from exc


def _read_file(path, limit, error):
    try:
        with Path(path).open("rb") as stream:
            return _read_object(stream, limit, error)
    except (OSError, ValueError) as exc:
        raise InputError(error) from exc


def _matches(pattern, value):
    return isinstance(value, str) and bool(pattern.fullmatch(value))


def read_device(path):
    error = "invalid_device_config"
    data = _read_file(path, MAX_CONFIG_BYTES, error)
    app = data.get("app")
    if (data.keys() != DEVICE_FIELDS or type(data["version"]) is not int or data["version"] != 1
            or not isinstance(app, str) or app not in PROFILE_IDS
            or not is_direct_push_profile(app, data["pushProfileId"])
            or not _matches(TOKEN, data["token"]) or not _matches(PROFILE_IDS[app], data["profileId"])
            or not isinstance(data["serviceId"], str) or data["serviceId"] not in TARGETS
            or (app == "muse" and data["serviceId"] != "muse")):
        raise InputError(error)
    return Device(app, data["token"], data["pushProfileId"], data["profileId"], data["serviceId"])


def _read_account(path):
    error = "invalid_service_account"
    data = _read_file(path, MAX_CONFIG_BYTES, error)
    if any(not isinstance(data.get(key), str) or not data[key].strip() for key in ACCOUNT_FIELDS):
        raise InputError(error)
    return data


def click_data(device, target, session=None):
    home_url, thread_prefix = TARGETS[device.service_id]
    if target == "main" and session is None:
        url = home_url
    elif target == "thread" and _matches(SESSION_ID, session):
        url = thread_prefix + session
    else:
        raise InputError("invalid_target")
    prefix = "muse." if device.app == "muse" else "gemini."
    fields = {
        "action": "cloud-chat",
        "profileId": device.profile_id,
        "serviceId": device.service_id,
        "sessionId": session or "",
        "url": url,
        "mainConversation": "true" if target == "main" else "false",
        "nonce": str(time.time_ns() // 1_000_000),
    }
    return {prefix + key: value for key, value in fields.items()}


def _message(options, device, stdin):
    fallback_title = "Muse" if device.app == "muse" else "ArkWeb 三合一"
    if not options.message_file and not options.message_stdin:
        return fallback_title, "有一条会话消息"
    error = "invalid_message"
    if options.message_stdin:
        obj = _read_object(stdin, MAX_MESSAGE_FILE_BYTES, error)
    else:
        obj = _read_file(options.message_file, MAX_MESSAGE_FILE_BYTES, error)
    if obj.keys() != {"title", "body"}:
        raise InputError(error)
    for text in (obj["title"], obj["body"]):
        if not isinstance(text, str) or not text.strip():
            raise InputError(error)
        try:
            text.encode("utf-8")
        except UnicodeEncodeError as exc:
            raise InputError(error) from exc
    return obj["title"], obj["body"]


def _report(output, exit_code, **fields):
    print(json.dumps({"ok": exit_code == 0, **fields}, ensure_ascii=True), file=output)
    return exit_code


def main(argv=None, *, stdin=None, output=None, opener=None):
    if output is None:
        output = sys.stdout
    try:
        options = _options(argv)
        device = read_device(options.device_config)
        data = click_data(device, options.target, options.session)
        title, message = _message(options, device, sys.stdin.buffer if stdin is None else stdin)
        account = _read_account(options.service_account)
        try:
            client = HuaweiPush(account, options.category, opener=(
                opener if opener is not None else build_opener(NoRedirect()).open
            ))
        except (ValueError, TypeError):
            raise InputError("invalid_service_account") from None
        client.send_direct(device.app, device.token, device.push_profile_id, data, title, message,
                           test=options.test_message, ttl=options.ttl, check_only=options.check)
    except InputError as exc:
        return _report(output, 2, error=str(exc))
    except DirectPushBodyTooLarge:
        return _report(output, 2, error="notification_too_large")
    except PushFailure as exc:
        error = "invalid_device_token" if exc.invalid_token else (
            "delivery_unconfirmed" if exc.retryable else "push_rejected")
        fields = {"error": error}
        if exc.provider_code:
            fields["providerCode"] = exc.provider_code
        return _report(output, 1, **fields)
    except (ValueError, TypeError):
        return _report(output, 2, error="invalid_request")
    if options.check:
        return _report(output, 0, status="checked_offline")
    return _report(output, 0, status="accepted_by_huawei")


if __name__ == "__main__":
    sys.exit(main())
