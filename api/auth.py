from collections.abc import Callable
from dataclasses import dataclass
from http.cookiejar import DefaultCookiePolicy
import os
import time

from fastapi import Depends, HTTPException, Request
import httpx

from engine.supabase_store import get_supabase_publishable_key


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
    rate_limit_enabled: bool = True

    @classmethod
    def from_env(cls, env_path: str = ".env") -> "ApiSettings":
        creds = get_supabase_publishable_key(env_path)
        if creds is None:
            raise RuntimeError("SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY must be set")
        url, publishable = creds
        return cls(url, publishable, rate_limit_enabled=env_flag("RATE_LIMIT_ENABLED", True))


@dataclass(frozen=True)
class CurrentUser:
    user_id: str
    access_token: str


_UNAUTHORIZED = {"WWW-Authenticate": "Bearer"}


def new_http_client() -> httpx.AsyncClient:
    """The shared client for Supabase calls. One client serves every user, so it must never keep a cookie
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


OFFICER_TTL = 30.0  # seconds a confirmed officer is remembered, from the moment Supabase was asked
MAX_OFFICERS = 1000  # a full cache drops its oldest entry: that person is asked about again, nothing more


class OfficerCache:
    """Users just seen to be officers, so a run of OCR or photo calls asks Supabase once. Only a yes is kept: someone
    who accepts an invitation gets in with their next call. A person whose seat was taken away can still use the gated
    endpoints until their entry expires."""

    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self.clock = clock
        self._until: dict[str, float] = {}  # user id: when the entry expires

    def has(self, user_id: str) -> bool:
        until = self._until.get(user_id)
        return until is not None and self.clock() < until

    def add(self, user_id: str, asked_at: float) -> None:
        """asked_at: clock() before Supabase was asked, so a slow answer does not let anyone stay longer."""
        now = self.clock()
        self._until = {user: until for user, until in self._until.items() if now < until}
        if len(self._until) >= MAX_OFFICERS:
            del self._until[next(iter(self._until))]
        self._until[user_id] = asked_at + OFFICER_TTL


async def require_active_officer(request: Request, user: CurrentUser = Depends(get_current_user)) -> CurrentUser:
    """The caller, if they hold an active seat in an open or pending year of any department; 403 if not. The year has to be
    asked about: closing it leaves its memberships active. These are the people private.my_roster_org_ids() finds, which
    PostgREST cannot call. Asked with the caller's own token and the publishable key, so Row Level Security applies. A call
    that fails is not a "no" and is not remembered: app.py answers 401 for an expired session, else 502."""
    cache: OfficerCache | None = getattr(request.app.state, "officer_cache", None)
    if cache is None:
        cache = request.app.state.officer_cache = OfficerCache()
    if cache.has(user.user_id):
        return user

    settings: ApiSettings = request.app.state.settings
    asked_at = cache.clock()
    resp = await request.app.state.http.get(
        f"{settings.supabase_url}/rest/v1/memberships",
        params={
            "user_id": f"eq.{user.user_id}",
            "status": "eq.active",
            "select": "id,fiscal_years!inner(id)",  # without !inner a seat of another year would still be a row
            "fiscal_years.status": "in.(open,pending)",
            "limit": "1",
        },
        headers={"apikey": settings.publishable_key, "Authorization": f"Bearer {user.access_token}"},
    )
    resp.raise_for_status()
    try:
        seats = resp.json()
    except ValueError:
        seats = None
    if not isinstance(seats, list):  # a 200 that is not PostgREST's answer (e.g. a proxy page)
        raise HTTPException(502, "Upstream Supabase request failed.")
    if not seats:
        raise HTTPException(403, "Active officer membership required")
    cache.add(user.user_id, asked_at)
    return user
