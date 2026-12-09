import os
import unittest
from unittest import mock

import pytest

pytest.importorskip("fastapi", reason="needs the [api] extra")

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
                pre = client.options(
                    "/api/v1/receipts",
                    headers={"Origin": "https://app.example", "Access-Control-Request-Method": "GET"},
                )
                self.assertEqual(pre.headers.get("access-control-allow-origin"), "https://app.example")
                self.assertEqual(client.get("/api/v1/receipts").status_code, 401)  # no token
                engine = app_module.app.state.engine

                def boom(code: int) -> None:
                    req = httpx.Request("GET", "https://x.supabase.co/rest/v1/receipts?secret=1")
                    raise httpx.HTTPStatusError("x", request=req, response=httpx.Response(code, request=req, text="SQL detail"))

                app_module.app.add_api_route("/boom/{code}", boom)
                for code, expected in ((401, 401), (409, 409), (500, 502), (403, 502)):
                    r = client.get(f"/boom/{code}")
                    self.assertEqual(r.status_code, expected)
                    self.assertNotIn("SQL detail", r.text)
            engine.close.assert_called_once()  # the shared engine is closed on shutdown
            engine.scoped.assert_called_once()  # unwarp model warmed at startup
            engine_cls.assert_called_once()


if __name__ == "__main__":
    unittest.main()
