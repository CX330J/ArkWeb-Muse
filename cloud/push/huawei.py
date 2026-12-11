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


def base64url(data):
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


class PushFailure(Exception):
    def __init__(self, code, *, retryable=False, invalid_token=False, provider_code=""):
        super().__init__(code)
        self.retryable = retryable
        self.invalid_token = invalid_token
        self.provider_code = provider_code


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

    def _send(self, body):
        request = Request(
            "https://push-api.cloud.huawei.com/v3/" + self.project + "/messages:send",
            data=json.dumps(body, ensure_ascii=False).encode(),
            headers={"Authorization": "Bearer " + self.jwt(), "push-type": "0",
                     "Content-Type": "application/json"},
            method="POST",
        )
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
