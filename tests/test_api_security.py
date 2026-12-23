"""IMP-04: security headers, a narrower CORS method list, and an .env.example without a real project reference.
Also: how much of a body the API takes from a caller who is not logged in, or who is no officer."""

import asyncio
import importlib
import os
import re
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
from fastapi.testclient import TestClient

from api.service import MAX_JSON_BYTES

ORIGIN = "https://app.example"
BASE_ENV = {
    "SUPABASE_URL": "https://x.supabase.co",
    "SUPABASE_PUBLISHABLE_KEY": "sb_publishable_test",
    "CORS_ORIGINS": ORIGIN,
    "ENABLE_HSTS": "false",  # so an ENABLE_HSTS in the developer's own environment cannot change what these tests expect
}
BASE_HEADERS = {
    "x-content-type-options": "nosniff",
    "x-frame-options": "DENY",
    "referrer-policy": "strict-origin-when-cross-origin",
}


def _client(**env: str):
    """A client for a freshly imported api.app (CORS_ORIGINS and ENABLE_HSTS are read at import time)."""
    patch_env = mock.patch.dict(os.environ, {**BASE_ENV, **env})
    patch_engine = mock.patch("engine.ReceiptOcrEngine")
    patch_env.start()
    patch_engine.start()
    import api.app

    module = importlib.reload(api.app)
    client = TestClient(module.app)
    client.__enter__()
    return client, lambda: (client.__exit__(None, None, None), patch_engine.stop(), patch_env.stop())


class TestSecurityHeaders(unittest.TestCase):
    def setUp(self) -> None:
        self.client, stop = _client()
        self.addCleanup(stop)

    def assertHardened(self, response, *, hsts: bool = False) -> None:
        for name, value in BASE_HEADERS.items():
            self.assertEqual(response.headers.get(name), value, name)
        self.assertEqual("strict-transport-security" in response.headers, hsts)

    def test_every_kind_of_response_carries_the_three_headers(self) -> None:
        self.assertHardened(self.client.get("/health"))  # 200
        self.assertHardened(self.client.post("/api/v1/receipts/ocr"))  # 401 from a dependency
        self.assertHardened(self.client.get("/nope"))  # 404 from the router
        self.assertHardened(self.client.post("/api/v1/settlement/export-excel", json={}))  # refused before the route runs

    def test_an_unhandled_error_page_carries_them_too(self) -> None:
        import api.app

        def boom() -> None:
            raise RuntimeError("internal detail")

        api.app.app.add_api_route("/boom-500", boom)
        quiet = TestClient(api.app.app, raise_server_exceptions=False)
        response = quiet.get("/boom-500")
        self.assertEqual(response.status_code, 500)
        self.assertNotIn("internal detail", response.text)
        self.assertHardened(response)

    def test_the_headers_also_reach_cors_preflight_answers(self) -> None:
        pre = self.client.options("/api/v1/receipts/ocr", headers={"Origin": ORIGIN, "Access-Control-Request-Method": "POST"})
        self.assertEqual(pre.status_code, 200)
        self.assertHardened(pre)

    def test_hsts_is_off_by_default(self) -> None:
        self.assertNotIn("strict-transport-security", self.client.get("/health").headers)

    def test_hsts_is_sent_when_enabled(self) -> None:
        client, stop = _client(ENABLE_HSTS="true")
        self.addCleanup(stop)
        response = client.get("/health")
        self.assertEqual(response.headers["strict-transport-security"], "max-age=31536000; includeSubDomains")
        self.assertHardened(response, hsts=True)

    def test_hsts_off_values_stay_off(self) -> None:
        for value in ("false", "0", "", "no"):
            with self.subTest(value=value):
                client, stop = _client(ENABLE_HSTS=value)
                try:
                    self.assertNotIn("strict-transport-security", client.get("/health").headers)
                finally:
                    stop()

    def test_a_misspelled_hsts_switch_stops_the_start(self) -> None:
        with mock.patch.dict(os.environ, {**BASE_ENV, "ENABLE_HSTS": "treu"}), mock.patch("engine.ReceiptOcrEngine"):
            import api.app

            with self.assertRaisesRegex(RuntimeError, "ENABLE_HSTS"):
                importlib.reload(api.app)

    def test_the_headers_are_there_even_without_cors_origins(self) -> None:
        client, stop = _client(CORS_ORIGINS="")
        self.addCleanup(stop)
        self.assertHardened(client.get("/health"))


class TestBodyBeforeLogin(unittest.TestCase):
    CHUNK, SENT = 64 * 1024, 2 * 1024 * 1024

    def send(self, app, path: str, content_type: str, *headers: tuple[bytes, bytes]) -> tuple[int, int]:
        """(status, bytes the app took) for a 2 MB body with no Content-Length, and no token unless it is in headers."""
        taken = status = 0
        head = b'--b\r\nContent-Disposition: form-data; name="file"; filename="a.jpg"\r\n\r\n' if "multipart" in content_type else b""

        async def receive():
            nonlocal taken
            body = (b"" if taken else head).ljust(self.CHUNK)
            taken += len(body)
            return {"type": "http.request", "body": body, "more_body": taken < self.SENT}

        async def send(message):
            nonlocal status
            status = message.get("status", status)

        sent = [(b"host", b"x"), (b"content-type", content_type.encode()), *headers]
        asyncio.run(app({"type": "http", "http_version": "1.1", "method": "POST", "scheme": "http", "path": path, "query_string": b"", "headers": sent}, receive, send))
        return status, taken

    def test_no_post_route_reads_a_large_body_from_a_caller_without_a_token(self) -> None:
        client, stop = _client()
        self.addCleanup(stop)
        spec = client.app.openapi()  # type: ignore[attr-defined]
        paths = [path for path, methods in spec["paths"].items() if "post" in methods]  # a new route is covered the day it is added
        self.assertIn("/api/v1/receipts/ocr", paths)
        for path in paths:
            for content_type in ("application/json", "multipart/form-data; boundary=b"):
                with self.subTest(path=path, content_type=content_type):
                    status, taken = self.send(client.app, path, content_type)
                    self.assertIn(status, (401, 413))
                    self.assertLessEqual(taken, MAX_JSON_BYTES + self.CHUNK)

    def test_the_three_upload_routes_read_nothing_from_a_signed_in_caller_who_is_no_officer(self) -> None:
        client, stop = _client()
        self.addCleanup(stop)
        app: Any = client.app
        uploads = ("/api/v1/receipts/ocr", "/api/v1/images/to-jpeg", "/api/v1/bank/parse-kb-pdf")
        year = {"doc_type": "handover", "fiscal_year_id": 1, "date_from": "2026-01-01", "date_to": "2026-12-31"}
        seats: list[dict[str, int]] = []
        asked: list[str] = []

        def supabase(request: httpx.Request) -> httpx.Response:
            asked.append(request.url.path)
            return httpx.Response(200, json={"id": "u"} if request.url.path == "/auth/v1/user" else seats)

        def send(path: str) -> tuple[int, int]:
            return self.send(app, path, "multipart/form-data; boundary=b", (b"authorization", b"Bearer t"))

        with mock.patch.object(app.state, "http", httpx.AsyncClient(transport=httpx.MockTransport(supabase))):
            for path in uploads:
                self.assertEqual(send(path), (403, 0), path)
            for path in ("/api/v1/settlement/export-excel", "/api/v1/settlement/export-pdf"):  # no gate: RLS shows this caller no year
                self.assertEqual(client.post(path, json=year, headers={"Authorization": "Bearer t"}).status_code, 404, path)
            seats.append({"id": 1})
            for path in uploads:  # an officer's body is read to the end, and only then found broken
                self.assertEqual(send(path), (400, self.SENT), path)
        self.assertEqual(asked.count("/rest/v1/memberships"), 3 + 1)  # each refusal, then the officer once: the app keeps its own cache


class TestCors(unittest.TestCase):
    def setUp(self) -> None:
        self.client, stop = _client()
        self.addCleanup(stop)

    def preflight(self, method: str, headers: str = "Authorization"):
        return self.client.options(
            "/api/v1/receipts/ocr",
            headers={"Origin": ORIGIN, "Access-Control-Request-Method": method, "Access-Control-Request-Headers": headers},
        )

    def test_the_listed_methods_pass_preflight(self) -> None:
        for method in ("GET", "POST", "OPTIONS"):
            with self.subTest(method):
                r = self.preflight(method)
                self.assertEqual((r.status_code, r.headers["access-control-allow-origin"]), (200, ORIGIN))

    def test_methods_no_route_uses_are_refused_at_preflight(self) -> None:
        for method in ("PUT", "PATCH", "DELETE", "HEAD"):
            with self.subTest(method):
                r = self.preflight(method)
                self.assertEqual((r.status_code, r.text), (400, "Disallowed CORS method"))
                self.assertNotIn(method, r.headers["access-control-allow-methods"])  # what a browser checks before it sends the real request

    def test_the_advertised_methods_are_exactly_the_three(self) -> None:
        allowed = set(self.preflight("GET").headers["access-control-allow-methods"].replace(" ", "").split(","))
        self.assertEqual(allowed, {"GET", "POST", "OPTIONS"})

    def test_an_unlisted_origin_and_header_are_still_refused(self) -> None:
        self.assertNotIn("access-control-allow-origin", self.client.options("/health", headers={"Origin": "https://evil.example", "Access-Control-Request-Method": "GET"}).headers)
        self.assertEqual(self.preflight("GET", "X-Anything").status_code, 400)

    def test_the_file_name_header_is_still_readable_by_the_browser(self) -> None:
        r = self.client.get("/health", headers={"Origin": ORIGIN})
        self.assertEqual(r.headers["access-control-expose-headers"], "Content-Disposition")


class TestEnvExample(unittest.TestCase):
    text = (Path(__file__).resolve().parent.parent / ".env.example").read_text(encoding="utf-8")

    def test_no_real_project_reference(self) -> None:
        self.assertIn("https://<your-project-ref>.supabase.co", self.text)
        # a Supabase project ref is 20 lowercase letters or digits
        self.assertEqual(re.findall(r"https://[a-z0-9]{20}\.supabase\.co", self.text), [])
        self.assertEqual(re.findall(r"(?<![a-z0-9])[a-z]{20}(?![a-z0-9])", re.sub(r"[#=].*", "", self.text)), [])

    def test_the_new_settings_are_documented(self) -> None:
        for name in ("RATE_LIMIT_ENABLED", "ENABLE_HSTS"):
            self.assertRegex(self.text, rf"(?m)^{name}=", name)

    def test_the_example_values_are_the_defaults_the_code_documents(self) -> None:
        defaults = dict(re.findall(r"(?m)^(RATE_LIMIT_ENABLED|ENABLE_HSTS)=(.*)$", self.text))
        self.assertEqual(defaults, {"RATE_LIMIT_ENABLED": "true", "ENABLE_HSTS": "false"})


if __name__ == "__main__":
    unittest.main()
