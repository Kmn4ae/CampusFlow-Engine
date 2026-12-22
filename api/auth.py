from dataclasses import dataclass
from http.cookiejar import DefaultCookiePolicy
import os

from fastapi import HTTPException, Request
import httpx

from engine.supabase_store import get_supabase_publishable_key


OCR_TOKEN_MIN_SECRET_BYTES = 32


def env_flag(name: str, default: bool) -> bool:
    """A boolean environment variable: 1/true/yes/on or 0/false/no/off (case-insensitive). Unset or empty = default; any
    other value is a RuntimeError, so a typo in a security switch (`ENABLE_HSTS=treu`) stops the start instead of quietly
    choosing the default."""
    value = os.environ.get(name, "").strip().lower()
    if not value:
        return default
    if value in ("1", "true", "yes", "on"):
        return True
    if value in ("0", "false", "no", "off"):
        return False
    raise RuntimeError(f"{name} must be true or false (got an unrecognized value)")


@dataclass(frozen=True)
class ApiSettings:
    supabase_url: str
    publishable_key: str
    ocr_token_secret: str = ""  # HMAC key of the OCR tokens (api/ocr_token.py)
    ocr_token_enforce: bool = True  # False = log a warning instead of answering 403 (a switch for rolling the tokens out)
    rate_limit_enabled: bool = True
    catalog_learn_enabled: bool = True  # CATALOG_LEARN_ENABLED=false: a rollback switch, confirm teaches nothing

    @classmethod
    def from_env(cls, env_path: str = ".env") -> "ApiSettings":
        creds = get_supabase_publishable_key(env_path)
        if creds is None:
            raise RuntimeError("SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY must be set")
        url, publishable = creds
        ocr_secret = os.environ.get("OCR_TOKEN_SECRET", "").strip()
        enforce = env_flag("OCR_TOKEN_ENFORCE", True)
        if enforce and len(ocr_secret.encode()) < OCR_TOKEN_MIN_SECRET_BYTES:
            # Fail at startup: a short or missing key would sign tokens anyone could forge
            raise RuntimeError(
                f"OCR_TOKEN_SECRET must be at least {OCR_TOKEN_MIN_SECRET_BYTES} bytes while OCR_TOKEN_ENFORCE is on "
                "(generate one with: python -c 'import secrets; print(secrets.token_urlsafe(48))')"
            )
        return cls(
            url,
            publishable,
            ocr_token_secret=ocr_secret,
            ocr_token_enforce=enforce,
            rate_limit_enabled=env_flag("RATE_LIMIT_ENABLED", True),
            catalog_learn_enabled=env_flag("CATALOG_LEARN_ENABLED", True),
        )


@dataclass(frozen=True)
class CurrentUser:
    user_id: str
    access_token: str


_UNAUTHORIZED = {"WWW-Authenticate": "Bearer"}


def new_http_client() -> httpx.AsyncClient:
    """The shared client for GoTrue calls. One client serves every user, so it must never keep a cookie
    a response sets: the next user's request would carry it."""
    client = httpx.AsyncClient(timeout=10.0)
    client.cookies.jar.set_policy(DefaultCookiePolicy(allowed_domains=[]))  # an empty allow-list refuses every domain
    return client


async def get_current_user(request: Request) -> CurrentUser:
    """Resolve the Supabase user behind the Bearer token via GoTrue (so expiry/revocation are honoured)."""
    scheme, _, token = request.headers.get("Authorization", "").partition(" ")
    token = token.strip()
    # A non-ASCII token cannot be a JWT; httpx would raise UnicodeEncodeError (a 500) when it builds the header
    if scheme.lower() != "bearer" or not token or not token.isascii():
        raise HTTPException(401, "Missing bearer token", headers=_UNAUTHORIZED)

    settings: ApiSettings = request.app.state.settings
    try:
        resp = await request.app.state.http.get(
            f"{settings.supabase_url}/auth/v1/user",
            headers={"apikey": settings.publishable_key, "Authorization": f"Bearer {token}"},
        )
    except httpx.HTTPError:
        raise HTTPException(503, "Authentication service unavailable") from None
    if resp.status_code in (401, 403):
        raise HTTPException(401, "Invalid or expired token", headers=_UNAUTHORIZED)
    if resp.status_code != 200:
        raise HTTPException(503, "Authentication service unavailable")
    try:
        user_id = resp.json().get("id")
    except ValueError:  # a 200 that is not JSON (e.g. a proxy page): the auth service is not answering properly
        raise HTTPException(503, "Authentication service unavailable") from None
    if not user_id:
        raise HTTPException(401, "Invalid or expired token", headers=_UNAUTHORIZED)
    return CurrentUser(user_id=str(user_id), access_token=token)
