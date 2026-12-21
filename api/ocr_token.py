"""Signed OCR tokens: `/receipts/ocr` and `/receipts/batch` sign what the server read from a file, and
`/receipts/confirm` accepts a receipt only together with that token. A client can still correct the fields it sends
back, but it can no longer present a file the server never read, or a receipt whose format check was `reject`.

Token = `<payload_b64>.<hmac_sha256_b64>` (URL-safe base64, no padding). The payload binds the user, the file hash, the
format verdict and the three fields people tend to edit; it expires after an hour. Standard library only.
shortcut: a token can be confirmed repeatedly until it expires (no jti store); the database's duplicate check decides what
a second save does. Upgrade: remember jti values for TTL seconds if a single OCR must pay for exactly one save.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import json
import secrets
import time
from typing import Any

TOKEN_TTL_SECONDS = 3600
_VERSION = 1
_MAX_TOKEN_CHARS = 2048
FORMAT_STATUSES = frozenset({"pass", "review", "reject"})


class OcrTokenError(Exception):
    """The token cannot be accepted. `reason` is a short code that is safe to log (never a field value)."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


def _b64(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def _sign(secret: str, payload_b64: str) -> str:
    return _b64(hmac.new(secret.encode(), payload_b64.encode("ascii"), hashlib.sha256).digest())


def issue(
    secret: str,
    *,
    user_id: str,
    file_hash: str,
    format_status: str,
    total_amount: int | None,
    business_number: str,
    transaction_date: str,
    now: float | None = None,
) -> str:
    claims = {
        "v": _VERSION,
        "uid": user_id,
        "fh": file_hash,
        "fs": format_status,
        "ta": total_amount,
        "bn": business_number,
        "td": transaction_date,
        "exp": int((time.time() if now is None else now) + TOKEN_TTL_SECONDS),
        "jti": secrets.token_urlsafe(12),
    }
    payload = _b64(json.dumps(claims, separators=(",", ":"), sort_keys=True).encode())
    return f"{payload}.{_sign(secret, payload)}"


def verify(secret: str, token: str, *, user_id: str, now: float | None = None) -> dict[str, Any]:
    """The token's claims, or OcrTokenError. Does not look at the file: the caller compares claims["fh"]."""
    if not secret:  # an empty key would accept anyone's forgery
        raise OcrTokenError("no_secret")
    if not token:
        raise OcrTokenError("missing")
    if len(token) > _MAX_TOKEN_CHARS or not token.isascii():
        raise OcrTokenError("malformed")
    payload_b64, dot, signature = token.partition(".")
    if not dot or "." in signature:
        raise OcrTokenError("malformed")
    if not hmac.compare_digest(signature.encode(), _sign(secret, payload_b64).encode()):
        raise OcrTokenError("signature")
    try:
        claims = json.loads(_unb64(payload_b64))
    except (ValueError, binascii.Error):
        raise OcrTokenError("malformed") from None
    if not isinstance(claims, dict) or claims.get("v") != _VERSION:
        raise OcrTokenError("malformed")
    exp = claims.get("exp")
    if not isinstance(exp, int | float) or (time.time() if now is None else now) >= exp:
        raise OcrTokenError("expired")
    # The signature proves the server wrote these, but a bad type here would still break the caller
    if not isinstance(claims.get("jti"), str) or not isinstance(claims.get("fh"), str) or claims.get("fs") not in FORMAT_STATUSES:
        raise OcrTokenError("malformed")
    if not hmac.compare_digest(str(claims.get("uid", "")).encode(), user_id.encode()):
        raise OcrTokenError("user")
    return claims
