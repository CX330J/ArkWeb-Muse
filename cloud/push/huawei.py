"""Huawei Push Kit v3 transport for HarmonyOS notification messages."""
import base64
import json
import re
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

DEFAULT_NOTIFICATION_CATEGORY = "MARKETING"
DIRECT_PUSH_PROFILE_PREFIXES = {
    "muse": "arkweb.muse.direct.v1.",
    "omni": "arkweb.omni.direct.v1.",
}
MAX_NOTIFICATION_BYTES = 4096
MAX_NOTIFICATION_TTL = 1296000


def base64url(data):
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def is_direct_push_profile(app, value):
    prefix = DIRECT_PUSH_PROFILE_PREFIXES.get(app)
    return (prefix is not None and isinstance(value, str) and value.startswith(prefix)
            and re.fullmatch(r"[0-9a-f]{32}", value[len(prefix):]) is not None)


class PushFailure(Exception):
    def __init__(self, code, *, retryable=False, invalid_token=False, provider_code=""):
        super().__init__(code)
        self.retryable = retryable
        self.invalid_token = invalid_token
        self.provider_code = provider_code


class DirectPushBodyTooLarge(ValueError):
    pass


class HuaweiPush:
    def __init__(self, account, category="", opener=urlopen):
        self.project = account["project_id"]
        self.key_id = account["key_id"]
        self.issuer = account["sub_account"]
        if not re.fullmatch(r"[0-9]{1,32}", self.project) or not self.key_id or not self.issuer:
            raise ValueError("invalid Huawei service account")
        self.key = serialization.load_pem_private_key(account["private_key"].encode(), password=None)
        if not isinstance(self.key, rsa.RSAPrivateKey):
            raise ValueError("Huawei service account requires an RSA key")
        self.category = category
        self.opener = opener
        self._cached = ("", 0)

    def jwt(self):
        current = int(time.time())
        cached, expires = self._cached
        if expires > current + 60:
            return cached
        expires = current + 3600
        head = {"typ": "JWT", "alg": "PS256", "kid": self.key_id}
        claims = {
            "iss": self.issuer, "aud": "https://oauth-login.cloud.huawei.com/oauth2/v3/token",
            "iat": current, "exp": expires,
        }
        encoded = ".".join(base64url(json.dumps(part, separators=(",", ":")).encode())
                           for part in (head, claims))
        signature = self.key.sign(encoded.encode("ascii"),
                                  padding.PSS(mgf=padding.MGF1(hashes.SHA256()), salt_length=32),
                                  hashes.SHA256())
        token = encoded + "." + base64url(signature)
        self._cached = (token, expires)
        return token

    def send(self, token, binding, delivery_id, preview, *, test=False, ttl=600):
        if delivery_id:
            click = {"actionType": 1, "uri": "musearkweb://push/" + delivery_id}
        else:
            click = {"actionType": 0}
        notification = {
            "title": "Muse 推送测试" if test else "Muse",
            "body": preview,
            "category": self.category or DEFAULT_NOTIFICATION_CATEGORY,
            "foregroundShow": False,
            "clickAction": click,
        }
        if binding:
            notification["profileId"] = binding
        if delivery_id:
            notification["appMessageId"] = delivery_id
        body = {
            "pushOptions": {"testMessage": test, "ttl": max(1, ttl)},
            "payload": {"notification": notification},
            "target": {"token": [token]},
        }
        self._send(body)

    def send_notification(self, token, title, message, thread_id, *, ttl=600):
        """Send an installation-scoped notification with an ArkWeb deep link."""
        if not self.category:
            raise PushFailure("approved notification category is not configured")
        if type(ttl) is not int or not 1 <= ttl <= MAX_NOTIFICATION_TTL:
            raise ValueError("invalid notification TTL")
        body = self._notification_payload(title, message, thread_id, ttl)
        if len(self._encode_body(body)) > MAX_NOTIFICATION_BYTES:
            raise DirectPushBodyTooLarge("notification exceeds 4096 UTF-8 bytes")
        body["target"]["token"][0] = token
        self._send(body)

    def notification_size(self, title, message, thread_id, *, ttl=600):
        """Return the Huawei payload size excluding its separately counted token."""
        if not self.category:
            return 0
        return len(self._encode_body(self._notification_payload(title, message, thread_id, ttl)))

    def _notification_payload(self, title, message, thread_id, ttl):
        if thread_id:
            click = {"actionType": 1, "uri": "musearkweb://thread/" + thread_id}
        else:
            click = {"actionType": 1, "uri": "musearkweb://main"}
        return {
            "pushOptions": {"testMessage": False, "ttl": ttl},
            "payload": {"notification": {
                "title": title,
                "body": message,
                "category": self.category,
                "foregroundShow": False,
                "clickAction": click,
            }},
            "target": {"token": [""]},
        }

    def send_direct(self, app, token, binding, click_data, title, message, *,
                    test=False, ttl=600, check_only=False):
        if not is_direct_push_profile(app, binding):
            raise ValueError("a bound direct push profile is required")
        if type(ttl) is not int or not 1 <= ttl <= MAX_NOTIFICATION_TTL:
            raise ValueError("invalid notification TTL")
        body = {
            "pushOptions": {"testMessage": test, "ttl": ttl},
            "payload": {"notification": {
                "title": title,
                "body": message,
                "category": self.category or DEFAULT_NOTIFICATION_CATEGORY,
                "foregroundShow": False,
                "profileId": binding,
                "clickAction": {"actionType": 0, "data": click_data},
            }},
            "target": {"token": [""]},
        }
        # Huawei excludes the device token itself from the 4096-byte limit.
        if len(self._encode_body(body)) > MAX_NOTIFICATION_BYTES:
            raise DirectPushBodyTooLarge("notification exceeds 4096 UTF-8 bytes")
        body["target"]["token"][0] = token
        request = self._build_request(body)
        if not check_only:
            self._send_request(request)

    @staticmethod
    def _encode_body(body):
        return json.dumps(body, ensure_ascii=False).encode()

    def _build_request(self, body):
        return Request(
            "https://push-api.cloud.huawei.com/v3/" + self.project + "/messages:send",
            data=self._encode_body(body),
            headers={"Authorization": "Bearer " + self.jwt(), "push-type": "0",
                     "Content-Type": "application/json"},
            method="POST",
        )

    def _send(self, body):
        self._send_request(self._build_request(body))

    def _send_request(self, request):
        status = 200
        try:
            try:
                response = self.opener(request, timeout=8)
            except HTTPError as error:
                response, status = error, error.code
            with response:
                raw = response.read(65536)
        except (URLError, TimeoutError, OSError):
            raise PushFailure("Huawei response unavailable", retryable=True) from None
        if 300 <= status < 400:
            raise PushFailure("Huawei redirect rejected")
        try:
            result = json.loads(raw)
        except ValueError:
            if status < 400:
                raise PushFailure("Huawei response unavailable", retryable=True) from None
            result = {}
        code = result.get("code") if isinstance(result, dict) else None
        if status < 400 and code == "80000000":
            return
        expired = code == "80200005"
        invalid_token = code == "80300007"
        if status in (401, 403) or expired:
            self._cached = ("", 0)
        reason = "Huawei HTTP " + str(status) if status >= 400 else "Huawei rejected push"
        provider_code = code if isinstance(code, str) and re.fullmatch(r"[0-9]{8}", code) else ""
        retryable = not invalid_token and (expired or status in (401, 408, 429) or status >= 500)
        raise PushFailure(reason, retryable=retryable, invalid_token=invalid_token, provider_code=provider_code)
