from dataclasses import dataclass
from http.cookiejar import DefaultCookiePolicy
import os

from fastapi import HTTPException, Request
import httpx

from engine.supabase_store import get_supabase_publishable_key


@dataclass(frozen=True)
class ApiSettings:
    supabase_url: str
    publishable_key: str
    secret_key: str = ""  # optional: only the shared-catalog learning store needs it

    @classmethod
    def from_env(cls, env_path: str = ".env") -> "ApiSettings":
        creds = get_supabase_publishable_key(env_path)
        if creds is None:
            raise RuntimeError("SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY must be set")
        url, publishable = creds
        secret = (
            os.environ.get("SUPABASE_SECRET_KEY", "").strip()
            or os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "").strip()
        )
        return cls(url, publishable, secret)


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
