"""require_active_officer: the three upload endpoints that cost real CPU and memory answer only an officer. The routes, the
login and the gate are the real ones here; only Supabase and the OCR engine are fakes. That a refused upload is not read,
and that the settlement routes have no gate: tests/test_api_security.py, TestBodyBeforeLogin."""

import asyncio
import unittest
from collections.abc import Callable
from typing import Any
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
from fastapi import FastAPI
from fastapi.testclient import TestClient

from api import bank, routes
from api.app import supabase_error, supabase_unreachable
from api.auth import MAX_OFFICERS, OFFICER_TTL, ApiSettings, OfficerCache
from api.service import MAX_PARALLEL_JPEG
from tests.test_api_routes import GOOD, FakeEngine
from tests.test_ratelimit import Clock

OCR, JPEG, BANK = "/api/v1/receipts/ocr", "/api/v1/images/to-jpeg", "/api/v1/bank/parse-kb-pdf"
FILES = {OCR: GOOD, JPEG: GOOD, BANK: b"%PDF-1.7 x"}


def seat(user: str, status: str = "active", year: str = "open") -> dict[str, str]:
    return {"user_id": user, "status": status, "year": year}


class FakeSupabase:
    """GoTrue (a token is its user's id) and the memberships table, filtered as the request asks."""

    def __init__(self, *officers: str) -> None:
        self.seats = [seat(user) for user in officers]
        self.instead: Callable[[httpx.Request], httpx.Response] | None = None  # what PostgREST does when it is in trouble
        self.asked: list[httpx.Request] = []  # calls to PostgREST

    def handler(self, request: httpx.Request) -> httpx.Response:
        if request.url.path == "/auth/v1/user":
            return httpx.Response(200, json={"id": request.headers["authorization"].removeprefix("Bearer ")})
        self.asked.append(request)
        if self.instead is not None:
            return self.instead(request)
        wanted = request.url.params
        rows = [s for s in self.seats if (wanted["user_id"], wanted["status"]) == (f"eq.{s['user_id']}", f"eq.{s['status']}")]
        if "fiscal_years!inner(" in wanted["select"]:  # without !inner PostgREST keeps the seat and only leaves its year out
            rows = [s for s in rows if s["year"] in wanted.get("fiscal_years.status", s["year"])]
        return httpx.Response(200, json=[{"id": i} for i, _ in enumerate(rows, 1)])


class Env:
    def __init__(self, *officers: str, rate_limit_enabled: bool = False) -> None:
        self.supabase = FakeSupabase(*officers)
        self.clock = Clock()
        self.engine = FakeEngine()
        app = FastAPI()
        app.include_router(routes.router)
        app.include_router(bank.router)
        app.add_exception_handler(httpx.HTTPStatusError, supabase_error)  # type: ignore[arg-type]
        app.add_exception_handler(httpx.RequestError, supabase_unreachable)  # type: ignore[arg-type]
        app.state.engine = self.engine
        app.state.ocr_lock = asyncio.Lock()
        app.state.jpeg_slots = asyncio.Semaphore(MAX_PARALLEL_JPEG)
        app.state.settings = ApiSettings("https://sb.example", "PUB-KEY", rate_limit_enabled=rate_limit_enabled)
        app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(self.supabase.handler))
        app.state.officer_cache = OfficerCache(self.clock)
        self.client = TestClient(app)

    def post(self, path: str = OCR, user: str = "kim") -> Any:
        with mock.patch.object(bank, "parse_kb_pdf", return_value=[]):
            return self.client.post(path, files={"file": ("a", FILES[path])}, headers={"Authorization": f"Bearer {user}"})


class TestOfficerGate(unittest.TestCase):
    def test_an_officer_can_use_all_three_endpoints(self) -> None:
        for path in FILES:
            for years in (["open"], ["pending"], ["closed", "open"]):
                with self.subTest(path=path, years=years):
                    env = Env()
                    env.supabase.seats = [seat("kim", year=year) for year in years]
                    self.assertEqual(env.post(path).status_code, 200)

    def test_anyone_else_is_refused_and_nothing_runs(self) -> None:
        for path in FILES:
            # nobody, a removed officer, somebody else, an officer of a closed year only
            for seats in ([], [seat("kim", "revoked")], [seat("lee")], [seat("kim", year="closed")]):
                with self.subTest(path=path, seats=seats):
                    env = Env()
                    env.supabase.seats = seats
                    r = env.post(path)
                    self.assertEqual((r.status_code, r.json()), (403, {"detail": "Active officer membership required"}))
                    self.assertEqual(env.engine.scoped_calls, [])

    def test_supabase_is_asked_as_the_caller_and_about_the_caller(self) -> None:
        env = Env("kim")
        with mock.patch.dict("os.environ", {"SUPABASE_SECRET_KEY": "sb_secret_oops"}):
            env.post()
        (asked,) = env.supabase.asked
        self.assertEqual((asked.method, asked.url.copy_with(query=None)), ("GET", "https://sb.example/rest/v1/memberships"))
        self.assertEqual(dict(asked.url.params), {
            "user_id": "eq.kim", "status": "eq.active", "limit": "1",
            "select": "id,fiscal_years!inner(id)", "fiscal_years.status": "in.(open,pending)",
        })
        self.assertEqual((asked.headers["apikey"], asked.headers["authorization"]), ("PUB-KEY", "Bearer kim"))

    def test_without_a_login_supabase_is_not_asked_about_a_seat(self) -> None:
        env = Env("kim")
        for path in FILES:
            self.assertEqual(env.client.post(path, files={"file": ("a", FILES[path])}).status_code, 401)
        self.assertEqual(env.supabase.asked, [])

    def test_an_officer_is_asked_about_once_every_30_seconds(self) -> None:
        env = Env("kim")
        for path in FILES:
            env.post(path)
        env.clock.now += OFFICER_TTL - 0.1
        self.assertEqual((env.post().status_code, len(env.supabase.asked)), (200, 1))
        env.clock.now += 0.1  # exactly 30 seconds after the question; the calls in between did not prolong it
        self.assertEqual((env.post().status_code, len(env.supabase.asked)), (200, 2))
        self.assertEqual(OFFICER_TTL, 30)

    def test_someone_who_loses_the_seat_is_refused_once_the_entry_expires(self) -> None:
        env = Env("kim")
        env.post()
        env.supabase.seats.clear()
        self.assertEqual(env.post().status_code, 200)  # the price of the cache
        env.clock.now += OFFICER_TTL
        self.assertEqual([env.post().status_code for _ in range(2)], [403, 403])

    def test_a_slow_answer_does_not_prolong_the_30_seconds(self) -> None:
        env = Env()

        def slow(_request: httpx.Request) -> httpx.Response:
            env.clock.now += 9
            return httpx.Response(200, json=[{"id": 1}])

        asked_at, env.supabase.instead = env.clock.now, slow
        self.assertEqual(env.post().status_code, 200)
        env.supabase.instead = None  # the seat is gone by the time the answer arrives
        for seconds, expected in ((29.9, 200), (30, 403)):
            env.clock.now = asked_at + seconds
            self.assertEqual(env.post().status_code, expected, seconds)

    def test_someone_who_just_accepted_an_invitation_gets_in_with_the_next_call(self) -> None:
        env = Env()
        self.assertEqual(env.post().status_code, 403)
        env.supabase.seats.append(seat("kim"))
        self.assertEqual(env.post().status_code, 200)  # the clock has not moved: the refusal was not remembered

    def test_one_officer_does_not_let_another_person_in(self) -> None:
        env = Env("kim")
        self.assertEqual([env.post(user=user).status_code for user in ("kim", "lee", "kim")], [200, 403, 200])

    def test_a_check_that_fails_is_no_answer_and_is_not_remembered(self) -> None:
        def unreachable(request: httpx.Request) -> httpx.Response:
            raise httpx.ConnectError("down", request=request)

        def timeout(request: httpx.Request) -> httpx.Response:
            raise httpx.ReadTimeout("slow", request=request)

        failures: dict[str, tuple[Callable[[httpx.Request], httpx.Response], int]] = {
            "unreachable": (unreachable, 502),
            "timeout": (timeout, 502),
            "500": (lambda _r: httpx.Response(500, json={"message": "LEAKED"}), 502),
            "503": (lambda _r: httpx.Response(503, text="LEAKED"), 502),
            "403": (lambda _r: httpx.Response(403, json={"message": "LEAKED"}), 502),  # a missing grant: ours to fix, not the caller's
            "redirect": (lambda _r: httpx.Response(302, headers={"location": "https://elsewhere.example"}), 502),
            "a proxy page": (lambda _r: httpx.Response(200, text="<html>LEAKED</html>"), 502),
            "an object": (lambda _r: httpx.Response(200, json={"message": "LEAKED"}), 502),
            "null": (lambda _r: httpx.Response(200, json=None), 502),
            "an expired session": (lambda _r: httpx.Response(401, json={"message": "LEAKED"}), 401),
        }
        for name, (instead, expected) in failures.items():
            with self.subTest(name):
                env = Env("kim")
                env.supabase.instead = instead
                answers = [env.post(), env.post()]
                self.assertEqual([r.status_code for r in answers], [expected, expected])
                self.assertNotIn("LEAKED", answers[0].text)
                self.assertEqual(answers[0].headers.get("www-authenticate"), "Bearer" if expected == 401 else None)
                env.supabase.instead = None
                self.assertEqual(env.post(user="lee").status_code, 403)
                self.assertEqual(env.post().status_code, 200)
                self.assertEqual(len(env.supabase.asked), 4)  # every call was asked about again
                self.assertEqual(len(env.engine.scoped_calls), 1)  # and only the last one ran

    def test_refused_calls_use_up_the_callers_limit_and_free_their_slot(self) -> None:
        env = Env(rate_limit_enabled=True)
        self.assertEqual([env.post().status_code for _ in range(12)], [403] * 10 + [429] * 2)
        self.assertEqual(len(env.supabase.asked), 10)  # so a non-officer cannot make the API query Supabase without end


class TestOfficerCache(unittest.TestCase):
    def setUp(self) -> None:
        self.clock = Clock()
        self.cache = OfficerCache(self.clock)

    def test_it_never_holds_more_than_its_cap_and_drops_the_oldest(self) -> None:
        for i in range(MAX_OFFICERS + 5):
            self.cache.add(str(i), self.clock.now)
        self.assertEqual(len(self.cache._until), MAX_OFFICERS)
        self.assertEqual([self.cache.has(str(i)) for i in (0, 4, 5, MAX_OFFICERS + 4)], [False, False, True, True])

    def test_expired_entries_go_when_someone_is_added(self) -> None:
        for user, seconds in (("a", 10), ("b", OFFICER_TTL - 10), ("c", 0)):
            self.cache.add(user, self.clock.now)
            self.clock.now += seconds
        self.assertEqual(list(self.cache._until), ["b", "c"])


if __name__ == "__main__":
    unittest.main()
