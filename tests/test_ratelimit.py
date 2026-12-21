import asyncio
import unittest
from typing import Any

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.testclient import TestClient

from api import bank, routes, settlement, settlement_pdf
from api.auth import ApiSettings, CurrentUser, get_current_user
from api.ratelimit import RateLimiter, rate_limit
from tests.test_api_routes import GOOD, Env


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def _acquire(limiter: RateLimiter, user: str = "u", name: str = "x", *, limit: int = 3, window: float = 60, concurrent: int | None = None) -> None:
    limiter.acquire(user, name, limit=limit, window=window, concurrent=concurrent)


class TestRateLimiter(unittest.TestCase):
    def blocked(self, limiter: RateLimiter, **kw: Any) -> HTTPException:
        with self.assertRaises(HTTPException) as ctx:
            _acquire(limiter, **kw)
        self.assertEqual(ctx.exception.status_code, 429)
        return ctx.exception

    def test_the_call_over_the_limit_is_429_with_retry_after_and_the_window_slides(self) -> None:
        clock = Clock()
        limiter = RateLimiter(clock)
        for i in range(3):
            _acquire(limiter)
            limiter.release("u", "x")
            clock.now += 10  # calls at 1000, 1010, 1020
        exc = self.blocked(limiter)  # now 1030: the oldest call leaves the window at 1060
        self.assertEqual(exc.headers, {"Retry-After": "30"})
        clock.now = 1059.9
        self.blocked(limiter)
        clock.now = 1060.0  # exactly `window` after the oldest call: it no longer counts
        _acquire(limiter)

    def test_retry_after_is_at_least_one_second(self) -> None:
        clock = Clock()
        limiter = RateLimiter(clock)
        _acquire(limiter, limit=1)
        clock.now += 59.99
        self.assertEqual(self.blocked(limiter, limit=1).headers, {"Retry-After": "1"})

    def test_a_refused_call_is_not_counted(self) -> None:
        clock = Clock()
        limiter = RateLimiter(clock)
        for _ in range(3):
            _acquire(limiter)
        for _ in range(5):
            self.blocked(limiter)
        clock.now += 60  # had the refusals counted, they would still fill the window
        _acquire(limiter)

    def test_one_user_or_endpoint_does_not_use_up_anothers_allowance(self) -> None:
        limiter = RateLimiter(Clock())
        for _ in range(3):
            _acquire(limiter, "alice")
        self.blocked(limiter, user="alice")
        _acquire(limiter, "bob")
        _acquire(limiter, "alice", "other-endpoint")

    def test_concurrency_cap_blocks_the_same_user_only_until_release(self) -> None:
        limiter = RateLimiter(Clock())
        _acquire(limiter, concurrent=1)
        exc = self.blocked(limiter, concurrent=1)
        self.assertEqual(exc.headers, {"Retry-After": "1"})
        _acquire(limiter, "bob", concurrent=1)  # another user is unaffected
        limiter.release("u", "x")
        _acquire(limiter, concurrent=1)

    def test_a_cap_of_two_lets_two_run_and_refuses_the_third(self) -> None:
        limiter = RateLimiter(Clock())
        _acquire(limiter, limit=10, concurrent=2)
        _acquire(limiter, limit=10, concurrent=2)
        self.blocked(limiter, limit=10, concurrent=2)
        limiter.release("u", "x")  # one of the two finished; the other is still running
        _acquire(limiter, limit=10, concurrent=2)
        self.blocked(limiter, limit=10, concurrent=2)  # so two are running again, not one

    def test_a_refused_call_does_not_hold_a_slot(self) -> None:
        limiter = RateLimiter(Clock())
        _acquire(limiter, limit=1, concurrent=2)
        self.blocked(limiter, limit=1, concurrent=2)  # refused by the window
        limiter.release("u", "x")
        self.assertEqual(limiter._active, {})  # type: ignore[attr-defined]

    def test_no_cap_means_any_number_at_once(self) -> None:
        limiter = RateLimiter(Clock())
        for _ in range(30):
            _acquire(limiter, limit=30, concurrent=None)


def _app(settings: ApiSettings, limiter: RateLimiter | None = None) -> FastAPI:
    app = FastAPI()
    app.state.settings = settings
    if limiter is not None:
        app.state.rate_limiter = limiter
    app.dependency_overrides[get_current_user] = lambda: CurrentUser(user_id="alice", access_token="t")
    return app


class TestRateLimitDependency(unittest.TestCase):
    def test_a_route_is_limited_per_user_and_the_switch_turns_it_off(self) -> None:
        for enabled, expected in ((True, [200, 200, 429, 429]), (False, [200, 200, 200, 200])):
            with self.subTest(enabled=enabled):
                app = _app(ApiSettings("http://s", "k", rate_limit_enabled=enabled))

                @app.get("/x", dependencies=[rate_limit("x", 2)])
                def x() -> dict[str, int]:
                    return {}

                client = TestClient(app)
                codes = [client.get("/x").status_code for _ in range(4)]
                self.assertEqual(codes, expected)
                if enabled:
                    self.assertEqual(client.get("/x").headers["retry-after"], "60")

    def test_the_limit_is_checked_for_the_verified_user_before_the_handler_runs(self) -> None:
        ran: list[str] = []
        app = _app(ApiSettings("http://s", "k"))
        users = iter(["alice", "alice", "bob"])
        app.dependency_overrides[get_current_user] = lambda: CurrentUser(user_id=next(users), access_token="t")

        @app.get("/x", dependencies=[rate_limit("x", 1)])
        def x(request: Request) -> None:
            ran.append("ran")

        client = TestClient(app)
        self.assertEqual([client.get("/x").status_code for _ in range(3)], [200, 429, 200])  # bob has his own allowance
        self.assertEqual(ran, ["ran", "ran"])

    def test_a_second_simultaneous_request_is_refused_then_allowed_after_the_first_finishes(self) -> None:
        async def run() -> list[int]:
            entered, gate = asyncio.Event(), asyncio.Event()
            app = _app(ApiSettings("http://s", "k"))

            @app.get("/slow", dependencies=[rate_limit("slow", 10, concurrent=1)])
            async def slow() -> dict[str, int]:
                entered.set()
                await gate.wait()
                return {}

            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://t") as client:
                first = asyncio.create_task(client.get("/slow"))
                await entered.wait()
                second = await client.get("/slow")  # alice is still inside her first call
                gate.set()
                done = await first
                third = await client.get("/slow")
                return [second.status_code, done.status_code, third.status_code]

        self.assertEqual(asyncio.run(run()), [429, 200, 200])

    def test_the_slot_is_freed_when_the_handler_fails(self) -> None:
        app = _app(ApiSettings("http://s", "k"))

        @app.get("/boom", dependencies=[rate_limit("boom", 10, concurrent=1)])
        def boom() -> None:
            raise HTTPException(400, "bad input")

        client = TestClient(app)
        self.assertEqual([client.get("/boom").status_code for _ in range(3)], [400, 400, 400])  # never 429

    def test_the_limiter_lives_in_app_state_so_a_test_can_isolate_it(self) -> None:
        mine = RateLimiter()
        app = _app(ApiSettings("http://s", "k"), mine)

        @app.get("/x", dependencies=[rate_limit("x", 1)])
        def x() -> None: ...

        TestClient(app).get("/x")
        self.assertIs(app.state.rate_limiter, mine)
        self.assertIn(("alice", "x"), mine._hits)  # type: ignore[attr-defined]


class _Recorder(RateLimiter):
    def __init__(self) -> None:
        super().__init__()
        self.calls: list[tuple[str, int, float, int | None]] = []

    def acquire(self, user_id: str, name: str, *, limit: int, window: float, concurrent: int | None) -> None:
        self.calls.append((name, limit, window, concurrent))


class TestEndpointLimits(unittest.TestCase):
    def test_each_endpoint_carries_its_agreed_limit(self) -> None:
        env = Env(settings=ApiSettings("http://supabase.test", "pk", ocr_token_enforce=False))
        app = env.client.app
        for module in (bank, settlement, settlement_pdf):
            app.include_router(module.router)  # type: ignore[attr-defined]
        recorder = app.state.rate_limiter = _Recorder()  # type: ignore[attr-defined]
        client = TestClient(app, raise_server_exceptions=False)  # the Supabase-backed routes fail after the limit check: only the check matters
        year = {"fiscal_year_id": 1, "date_from": "2026-01-01", "date_to": "2026-12-31"}
        sent = {
            "/api/v1/receipts/ocr": client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)}),
            "/api/v1/receipts/batch": client.post("/api/v1/receipts/batch", files=[("files", ("a.png", GOOD))]),
            "/api/v1/receipts/confirm": client.post("/api/v1/receipts/confirm", data={"payload": "{}"}),
            "/api/v1/images/to-jpeg": client.post("/api/v1/images/to-jpeg", files={"file": ("a.png", GOOD)}),
            "/api/v1/bank/parse-kb-pdf": client.post("/api/v1/bank/parse-kb-pdf", files={"file": ("a.pdf", b"%PDF")}),
            "/api/v1/settlement/export-excel": client.post("/api/v1/settlement/export-excel", json=year),
            "/api/v1/settlement/export-pdf": client.post("/api/v1/settlement/export-pdf", json={"doc_type": "handover", "fiscal_year_id": 1}),
        }
        for path, response in sent.items():
            self.assertNotEqual(response.status_code, 429, path)
        self.assertEqual(
            recorder.calls,
            [
                ("receipts.ocr", 10, 60.0, 1),
                ("receipts.batch", 3, 60.0, 1),
                ("receipts.confirm", 30, 60.0, None),
                ("images.to-jpeg", 30, 60.0, 2),
                ("bank.parse-kb-pdf", 10, 60.0, 1),
                ("settlement.export-excel", 10, 60.0, 1),
                ("settlement.export-pdf", 10, 60.0, 1),
            ],
        )

    def test_the_real_limiter_stops_the_eleventh_ocr_but_not_the_other_endpoints(self) -> None:
        env = Env(settings=ApiSettings("http://supabase.test", "pk", ocr_token_enforce=False))
        codes = [env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)}).status_code for _ in range(11)]
        self.assertEqual(codes, [200] * 10 + [429])
        self.assertEqual(env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)}).headers["retry-after"].isdigit(), True)
        self.assertEqual(env.client.post("/api/v1/images/to-jpeg", files={"file": ("a.png", GOOD)}).status_code, 200)


if __name__ == "__main__":
    unittest.main()
