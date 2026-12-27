import asyncio
import logging
import os
import unittest
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
from fastapi.testclient import TestClient


class TestApiApp(unittest.TestCase):
    def test_lifespan_health_and_cors(self) -> None:
        env = {"SUPABASE_URL": "https://x.supabase.co", "SUPABASE_PUBLISHABLE_KEY": "sb_publishable_test", "CORS_ORIGINS": "https://app.example"}
        with mock.patch.dict(os.environ, env), mock.patch("engine.ReceiptOcrEngine") as engine_cls:
            import importlib

            import api.app

            app_module = importlib.reload(api.app)  # CORS origins are read at import time
            with TestClient(app_module.app) as client:
                self.assertEqual(client.get("/health").json(), {"status": "ok"})
                self.assertTrue(asyncio.iscoroutinefunction(app_module.health))  # a sync route would take a worker thread
                pre = client.options(
                    "/api/v1/receipts/ocr",
                    headers={"Origin": "https://app.example", "Access-Control-Request-Method": "POST"},
                )
                self.assertEqual(pre.headers.get("access-control-allow-origin"), "https://app.example")
                self.assertEqual(client.post("/api/v1/receipts/ocr").status_code, 401)  # no token
                engine = app_module.app.state.engine
                http = app_module.app.state.http
                self.assertIsInstance(http, httpx.AsyncClient)

                def boom(code: int) -> None:
                    req = httpx.Request("GET", "https://x.supabase.co/rest/v1/receipts?secret=1")
                    raise httpx.HTTPStatusError("x", request=req, response=httpx.Response(code, request=req, text="SQL detail"))

                app_module.app.add_api_route("/boom/{code}", boom)
                for code, expected in ((401, 401), (409, 409), (500, 502), (403, 502)):
                    r = client.get(f"/boom/{code}")
                    self.assertEqual(r.status_code, expected)
                    self.assertNotIn("SQL detail", r.text)

                def unreachable() -> None:
                    raise httpx.ConnectError("dns failure", request=httpx.Request("GET", "https://x.supabase.co/rest/v1/receipts?secret=1"))

                app_module.app.add_api_route("/unreachable", unreachable)
                r = client.get("/unreachable")
                self.assertEqual(r.status_code, 502)
                self.assertEqual(r.json(), {"detail": "Upstream Supabase request failed."})
                self.assertIsInstance(app_module.app.state.ocr_lock, asyncio.Lock)
            engine.close.assert_called_once()  # the shared engine is closed on shutdown
            self.assertTrue(http.is_closed)  # and so is the shared auth client
            engine_cls.assert_called_once()

    def test_supabase_urls_stay_out_of_the_log(self) -> None:
        import api.app  # noqa: F401

        root = logging.getLogger()
        before = root.level
        root.setLevel(logging.INFO)  # what importing paddle does
        try:
            self.assertFalse(logging.getLogger("httpx").isEnabledFor(logging.INFO))
        finally:
            root.setLevel(before)


if __name__ == "__main__":
    unittest.main()
