"""Per-user limits for the endpoints that cost real CPU or memory (OCR, PDF, images): a sliding window of calls plus a
cap on calls running at the same time. Keyed by the verified user id, so one account cannot starve the others.

NOTE: counters live in this process's memory, so with N uvicorn workers a user gets N times the limit, and an idle
user's empty counter stays until restart. Fine for the one-worker deployment.
TODO: move to a shared store (Redis or a Postgres sliding-window function) before running several workers or opening
sign-up — otherwise the per-user limit is multiplied by the worker count and is effectively unenforced.
The upload routes read their body after this check. A JSON body is read before it, so those routes set max_body_size.
"""

from __future__ import annotations

import math
import time
from collections import deque
from collections.abc import AsyncIterator, Callable

from fastapi import Depends, HTTPException, Request

from api.auth import CurrentUser, get_current_user


class RateLimiter:
    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self._clock = clock
        self._hits: dict[tuple[str, str], deque[float]] = {}
        self._active: dict[tuple[str, str], int] = {}

    def acquire(self, user_id: str, name: str, *, limit: int, window: float, concurrent: int | None) -> None:
        """Count one call, or raise 429 with Retry-After. No await between the checks and the count, so two calls cannot
        both pass the same check."""
        key = (user_id, name)
        now = self._clock()
        if concurrent is not None and self._active.get(key, 0) >= concurrent:
            raise HTTPException(429, "Another request of yours is still running. Try again when it finishes.", headers={"Retry-After": "1"})
        hits = self._hits.setdefault(key, deque())
        while hits and now - hits[0] >= window:
            hits.popleft()
        if len(hits) >= limit:
            wait = math.ceil(window - (now - hits[0]))  # the window is still open, so this is at least 1
            raise HTTPException(429, "Too many requests. Try again later.", headers={"Retry-After": str(wait)})
        hits.append(now)
        self._active[key] = self._active.get(key, 0) + 1

    def release(self, user_id: str, name: str) -> None:
        key = (user_id, name)
        left = self._active.get(key, 0) - 1
        if left > 0:
            self._active[key] = left
        else:
            self._active.pop(key, None)


def rate_limit(name: str, limit: int, window: float = 60.0, concurrent: int | None = None):
    """A route dependency: `limit` calls per `window` seconds and at most `concurrent` at once (None = no cap) for each
    user. `RATE_LIMIT_ENABLED=false` turns it off. The limiter is app.state.rate_limiter, so a test can swap it."""

    async def dependency(request: Request, user: CurrentUser = Depends(get_current_user)) -> AsyncIterator[None]:
        if not request.app.state.settings.rate_limit_enabled:
            yield
            return
        limiter: RateLimiter | None = getattr(request.app.state, "rate_limiter", None)
        if limiter is None:
            limiter = request.app.state.rate_limiter = RateLimiter()
        limiter.acquire(user.user_id, name, limit=limit, window=window, concurrent=concurrent)
        try:
            yield
        finally:
            limiter.release(user.user_id, name)

    return Depends(dependency)
