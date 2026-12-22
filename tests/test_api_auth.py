import asyncio
import inspect
import json
import unittest
from typing import Any

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient
import httpx

from api.auth import ApiSettings, CurrentUser, get_current_user, new_http_client
from api.schemas import ReceiptIn, ReceiptOut, receipt_from_row, receipt_to_out
from engine.supabase_store import SupabaseReceiptStore, SupabaseStorageStore, get_supabase_publishable_key

_SETTINGS = ApiSettings("https://proj.supabase.co", "sb_publishable_x")


def _app(handler: Any) -> tuple[TestClient, list[httpx.Request]]:
    seen: list[httpx.Request] = []

    def record(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return handler(request)

    app = FastAPI()
    app.state.settings = _SETTINGS
    app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(record))

    @app.get("/me")
    def me(user: CurrentUser = Depends(get_current_user)) -> dict[str, str]:
        return {"user_id": user.user_id, "access_token": user.access_token}

    return TestClient(app), seen


def _raise_network(request: httpx.Request) -> httpx.Response:
    raise httpx.ConnectError("down", request=request)


class GetCurrentUserTests(unittest.TestCase):
    def test_valid_token(self) -> None:
        client, seen = _app(lambda r: httpx.Response(200, json={"id": "u-1", "email": "a@b.c"}))
        resp = client.get("/me", headers={"Authorization": "Bearer tok123"})
        self.assertEqual(resp.status_code, 200)
        self.assertEqual(resp.json(), {"user_id": "u-1", "access_token": "tok123"})
        self.assertEqual(str(seen[0].url), "https://proj.supabase.co/auth/v1/user")
        self.assertEqual(seen[0].headers["apikey"], "sb_publishable_x")
        self.assertEqual(seen[0].headers["Authorization"], "Bearer tok123")

    def test_invalid_and_expired_token_401(self) -> None:
        for status in (401, 403):
            client, _ = _app(lambda r, s=status: httpx.Response(s, json={"msg": "bad jwt"}))
            resp = client.get("/me", headers={"Authorization": "Bearer tok123"})
            self.assertEqual(resp.status_code, 401)
            self.assertEqual(resp.headers["WWW-Authenticate"], "Bearer")
            self.assertNotIn("tok123", resp.text)

    def test_missing_or_malformed_header_401_without_upstream_call(self) -> None:
        client, seen = _app(lambda r: httpx.Response(200, json={"id": "u-1"}))
        for headers in ({}, {"Authorization": "Basic abc"}, {"Authorization": "Bearer "}):
            resp = client.get("/me", headers=headers)
            self.assertEqual(resp.status_code, 401)
            self.assertEqual(resp.headers["WWW-Authenticate"], "Bearer")
        self.assertEqual(seen, [])

    def test_non_ascii_token_is_401_without_upstream_call(self) -> None:
        client, seen = _app(lambda r: httpx.Response(200, json={"id": "u-1"}))
        # a raw non-ASCII header value (httpx's test client would refuse to send str, so use bytes)
        resp = client.get("/me", headers=[(b"Authorization", "Bearer 토큰".encode("utf-8"))])
        self.assertEqual(resp.status_code, 401)
        self.assertEqual(seen, [])

    def test_upstream_failure_503(self) -> None:
        client, _ = _app(lambda r: httpx.Response(502))
        self.assertEqual(client.get("/me", headers={"Authorization": "Bearer t"}).status_code, 503)
        client, _ = _app(_raise_network)
        self.assertEqual(client.get("/me", headers={"Authorization": "Bearer t"}).status_code, 503)
        client, _ = _app(lambda r: httpx.Response(200, text="<html>proxy</html>"))
        self.assertEqual(client.get("/me", headers={"Authorization": "Bearer t"}).status_code, 503)

    def test_200_without_id_is_401(self) -> None:
        client, _ = _app(lambda r: httpx.Response(200, json={}))
        self.assertEqual(client.get("/me", headers={"Authorization": "Bearer t"}).status_code, 401)


class AsyncAuthClientTests(unittest.TestCase):
    def test_dependency_is_a_coroutine_so_auth_does_not_take_a_worker_thread(self) -> None:
        self.assertTrue(inspect.iscoroutinefunction(get_current_user))

    def test_shared_client_never_keeps_a_cookie(self) -> None:
        sent: list[str | None] = []

        def handler(request: httpx.Request) -> httpx.Response:
            sent.append(request.headers.get("cookie"))
            return httpx.Response(200, json={"id": "u"}, headers={"set-cookie": "sid=user-a-session; Path=/"})

        async def run() -> int:
            client = new_http_client()
            client._transport = httpx.MockTransport(handler)  # type: ignore[attr-defined]
            try:
                await client.get("https://proj.supabase.co/auth/v1/user")
                await client.get("https://proj.supabase.co/auth/v1/user")  # another user's request on the same client
                return len(client.cookies.jar)
            finally:
                await client.aclose()

        self.assertEqual(asyncio.run(run()), 0)
        self.assertEqual(sent, [None, None])

    def test_default_client_would_keep_the_cookie(self) -> None:
        # guards the test above: httpx itself replays a Set-Cookie, so the policy is what stops it
        def handler(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, headers={"set-cookie": "sid=x; Path=/"})

        async def run() -> int:
            async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
                await client.get("https://proj.supabase.co/auth/v1/user")
                return len(client.cookies.jar)

        self.assertEqual(asyncio.run(run()), 1)


class ApiSettingsTests(unittest.TestCase):
    def test_from_env(self) -> None:
        from unittest import mock

        env = {"SUPABASE_URL": "https://p.supabase.co/", "SUPABASE_PUBLISHABLE_KEY": "pub", "SUPABASE_SERVICE_ROLE_KEY": "svc", "OCR_TOKEN_SECRET": "s" * 32}
        with mock.patch.dict("os.environ", env, clear=True):
            s = ApiSettings.from_env("/nonexistent/.env")
            self.assertEqual((s.supabase_url, s.publishable_key), ("https://p.supabase.co", "pub"))
            self.assertNotIn("svc", repr(s))  # the API never reads the secret key
            self.assertEqual((s.ocr_token_secret, s.ocr_token_enforce, s.rate_limit_enabled), ("s" * 32, True, True))
            self.assertIs(s.catalog_learn_enabled, True)
            self.assertEqual(get_supabase_publishable_key("/nonexistent/.env"), ("https://p.supabase.co", "pub"))
        with mock.patch.dict("os.environ", {**env, "CATALOG_LEARN_ENABLED": "false"}, clear=True):
            self.assertIs(ApiSettings.from_env("/nonexistent/.env").catalog_learn_enabled, False)
        with mock.patch.dict("os.environ", {"SUPABASE_URL": "https://p.supabase.co", "OCR_TOKEN_SECRET": "s" * 32}, clear=True):
            with self.assertRaises(RuntimeError):
                ApiSettings.from_env("/nonexistent/.env")
            self.assertIsNone(get_supabase_publishable_key("/nonexistent/.env"))

    def test_ocr_token_secret_is_checked_at_startup(self) -> None:
        from unittest import mock

        base = {"SUPABASE_URL": "https://p.supabase.co", "SUPABASE_PUBLISHABLE_KEY": "pub"}
        for secret in (None, "", "x" * 31, "한" * 10):  # unset, empty, one byte short, 30 bytes in 10 characters
            env = dict(base) if secret is None else {**base, "OCR_TOKEN_SECRET": secret}
            with self.subTest(secret=secret), mock.patch.dict("os.environ", env, clear=True):
                with self.assertRaises(RuntimeError) as ctx:
                    ApiSettings.from_env("/nonexistent/.env")
                self.assertNotIn(secret or "\0", str(ctx.exception))  # the message never repeats the value
        with mock.patch.dict("os.environ", {**base, "OCR_TOKEN_SECRET": "x" * 32}, clear=True):
            self.assertEqual(ApiSettings.from_env("/nonexistent/.env").ocr_token_secret, "x" * 32)
        with mock.patch.dict("os.environ", {**base, "OCR_TOKEN_SECRET": "한" * 11}, clear=True):  # 33 bytes: counted in bytes, not characters
            ApiSettings.from_env("/nonexistent/.env")
        # The switch: with enforcement off a missing secret only means no tokens
        off = {**base, "OCR_TOKEN_ENFORCE": "false", "RATE_LIMIT_ENABLED": "0"}
        with mock.patch.dict("os.environ", off, clear=True):
            s = ApiSettings.from_env("/nonexistent/.env")
            self.assertEqual((s.ocr_token_secret, s.ocr_token_enforce, s.rate_limit_enabled), ("", False, False))
        for name in ("OCR_TOKEN_ENFORCE", "RATE_LIMIT_ENABLED"):  # a typo in a switch stops the start; it does not pick a default
            with mock.patch.dict("os.environ", {**base, "OCR_TOKEN_SECRET": "x" * 32, name: "flase"}, clear=True):
                with self.assertRaisesRegex(RuntimeError, name):
                    ApiSettings.from_env("/nonexistent/.env")
        for value in ("TRUE", " On ", "1", "Yes"):
            with mock.patch.dict("os.environ", {**base, "OCR_TOKEN_SECRET": "x" * 32, "RATE_LIMIT_ENABLED": "0", "OCR_TOKEN_ENFORCE": value}, clear=True):
                self.assertTrue(ApiSettings.from_env("/nonexistent/.env").ocr_token_enforce, value)


class AccessTokenHeaderTests(unittest.TestCase):
    def test_apikey_and_authorization_split(self) -> None:
        for cls in (SupabaseReceiptStore, SupabaseStorageStore):
            store = cls("https://p.supabase.co", "pub", access_token="user-jwt")
            try:
                self.assertEqual(store._client.headers["apikey"], "pub")  # type: ignore[attr-defined]
                self.assertEqual(store._client.headers["Authorization"], "Bearer user-jwt")  # type: ignore[attr-defined]
            finally:
                store.close()

    def test_default_uses_api_key_for_both(self) -> None:
        for cls in (SupabaseReceiptStore, SupabaseStorageStore):
            store = cls("https://p.supabase.co", "svc")
            try:
                self.assertEqual(store._client.headers["apikey"], "svc")  # type: ignore[attr-defined]
                self.assertEqual(store._client.headers["Authorization"], "Bearer svc")  # type: ignore[attr-defined]
            finally:
                store.close()


class _Resp:
    def __init__(self, payload: Any) -> None:
        self._payload = payload
        self.content = b"x" if payload is not None else b""

    def raise_for_status(self) -> None:
        pass

    def json(self) -> Any:
        return self._payload


class _FakeClient:
    """Minimal GET/DELETE PostgREST stand-in: eq. filter, order, limit/offset, DELETE return=representation."""

    def __init__(self) -> None:
        self.receipts = [{"id": i, "merchant_name": f"m{i}"} for i in (1, 2, 3)]
        self.items = [
            {"receipt_id": 2, "line_order": 2, "name": "b"},
            {"receipt_id": 2, "line_order": 1, "name": "a"},
            {"receipt_id": 3, "line_order": 1, "name": "other"},
        ]
        self.calls: list[tuple[str, str, dict[str, str], dict[str, str]]] = []

    def get(self, path: str, params: dict[str, str]) -> _Resp:
        self.calls.append(("GET", path, params, {}))
        rows = self.receipts if path == "/receipts" else self.items
        if "items:receipt_items(*)" in params.get("select", ""):
            rows = [{**r, "items": [i for i in self.items if i["receipt_id"] == r["id"]]} for r in rows]
        for col, cond in params.items():
            if cond.startswith("eq."):
                rows = [r for r in rows if str(r[col]) == cond[3:]]
        if params.get("order") == "id.desc":
            rows = sorted(rows, key=lambda r: r["id"], reverse=True)
        if params.get("order") == "line_order.asc":
            rows = sorted(rows, key=lambda r: r["line_order"])
        off = int(params.get("offset", 0))
        return _Resp(rows[off : off + int(params["limit"])] if "limit" in params else rows)

    def delete(self, path: str, params: dict[str, str], headers: dict[str, str]) -> _Resp:
        self.calls.append(("DELETE", path, params, headers))
        gone = [r for r in self.receipts if str(r["id"]) == params["id"][3:]]
        self.receipts = [r for r in self.receipts if r not in gone]
        return _Resp(gone if headers["Prefer"] == "return=representation" else None)


class ReceiptStoreReadDeleteTests(unittest.TestCase):
    def setUp(self) -> None:
        self.client = _FakeClient()
        self.store = SupabaseReceiptStore("https://p.supabase.co", "pub", client=self.client)

    def test_list_receipts_pages_newest_first(self) -> None:
        rows = self.store.list_receipts(limit=2, offset=1)
        self.assertEqual([r["id"] for r in rows], [2, 1])
        params = self.client.calls[0][2]
        self.assertEqual((params["order"], params["limit"], params["offset"]), ("id.desc", "2", "1"))
        self.assertNotIn("user_id", params)

    def test_get_receipt_with_items(self) -> None:
        got = self.store.get_receipt_with_items(2)
        assert got is not None
        self.assertEqual(got["merchant_name"], "m2")
        self.assertEqual([i["name"] for i in got["items"]], ["a", "b"])  # fake returns b before a
        self.assertEqual(len(self.client.calls), 1)
        self.assertEqual(self.client.calls[0][:2], ("GET", "/receipts"))
        self.assertIn("items:receipt_items(*)", self.client.calls[0][2]["select"])
        self.assertIsNone(self.store.get_receipt_with_items(99))

    def test_delete_receipt(self) -> None:
        self.assertTrue(self.store.delete_receipt(2))
        self.assertEqual(self.client.calls[0][3]["Prefer"], "return=representation")
        self.assertFalse(self.store.delete_receipt(2))
        self.assertFalse(self.store.delete_receipt(99))


class SchemaRoundTripTests(unittest.TestCase):
    def test_receipt_in_to_data_to_out(self) -> None:
        body = {
            "merchant_name": "카페",
            "raw_merchant_name": "카폐",
            "business_number": "220-81-62517",
            "transaction_date": "2025-01-02",
            "subtotal": 9091,
            "tax": 909,
            "total_amount": 10000,
            "discount_amount": 0,
            "representative": "홍길동",
            "approval_number": "12345678",
            "file_hash": "abc",
            "items": [
                {"name": "라떼", "quantity": 2, "unit_price": 4000, "amount": 8000, "raw_name": "라떼x"},
                {"name": "쿠키", "amount": 2000},
            ],
        }
        data = ReceiptIn.model_validate(body).to_receipt_data()
        self.assertEqual(data.items[0].raw_name, "라떼x")
        assert data.validation is not None
        self.assertTrue(data.validation.is_balanced)
        self.assertTrue(data.validation.business_number_valid)

        out = receipt_to_out(data)
        self.assertIsInstance(out, ReceiptOut)
        dumped = json.loads(out.model_dump_json())
        for key, val in body.items():
            if key != "items":
                self.assertEqual(dumped[key], val)
        self.assertEqual([i["name"] for i in dumped["items"]], ["라떼", "쿠키"])
        self.assertEqual(dumped["items"][0]["raw_name"], "라떼x")
        self.assertTrue(dumped["validation"]["is_balanced"])
        self.assertNotIn("raw_lines", dumped)
        self.assertNotIn("bbox", dumped["items"][0])

        # Round trip: the editable part of the output validates as input and yields the same data
        again = ReceiptIn.model_validate(dumped).to_receipt_data()
        self.assertEqual(again.items, data.items)
        self.assertEqual(again.total_amount, data.total_amount)

    def test_receipt_from_row(self) -> None:
        row = {
            "merchant_name": "카페", "total_amount": 10000, "approval_number": None, "discount_amount": None,
            "items": [{"line_order": 1, "name": "라떼", "quantity": 2, "unit_price": 4000, "amount": 8000, "confidence": 0.9}],
        }
        data = receipt_from_row(row)
        self.assertEqual((data.merchant_name, data.approval_number, data.discount_amount), ("카페", "", None))
        self.assertEqual((data.items[0].name, data.items[0].quantity, data.items[0].confidence), ("라떼", 2, 0.9))


if __name__ == "__main__":
    unittest.main()
