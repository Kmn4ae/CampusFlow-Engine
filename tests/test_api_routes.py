import asyncio
import unittest
from io import BytesIO
from types import SimpleNamespace
from typing import Any, cast
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import pypdfium2 as pdfium
from fastapi import FastAPI
from PIL import Image
from fastapi.testclient import TestClient
from api import routes
from api.auth import ApiSettings, CurrentUser, get_current_user
from api.schemas import receipt_from_row
from tests.heic_fixture import heic_bytes
from api.service import MAX_PARALLEL_JPEG, MAX_PDF_PAGES, MAX_UPLOAD_BYTES, UserStores, get_user_stores
from engine.schemas import LineItem, ReceiptData, ReceiptValidation

USER = CurrentUser(user_id="user-1", access_token="tok")


def _receipt() -> ReceiptData:
    return ReceiptData(
        merchant_name="Cafe",
        business_number="1234567890",
        approval_number="A1",
        total_amount=1000,
        items=[LineItem(name="Latte", quantity=1, unit_price=1000, amount=1000)],
        validation=ReceiptValidation(
            items_sum=1000,
            expected_total=1000,
            diff_amount=0,
            is_balanced=True,
            has_low_confidence=False,
            format_status="pass",
        ),
    )


def _png(width: int) -> bytes:
    """A real 1-pixel-high PNG; the width makes the content distinct for the fake engine."""
    buf = BytesIO()
    Image.new("RGB", (width, 1)).save(buf, "PNG")
    return buf.getvalue()


GOOD, BOOM = _png(1), _png(2)

_BY_CONTENT = {GOOD: _receipt}


class FakeEngine:
    def __init__(self) -> None:
        self.scoped_calls: list[dict[str, Any]] = []
        self.ocr_lock: asyncio.Lock | None = None  # set by Env: lets the fake see whether the OCR lock is held
        self.lock_held: dict[str, bool | None] = {}

    def scoped(self, **stores: Any) -> "FakeEngine":
        self.scoped_calls.append(stores)
        return self

    def ocr_pass(self, data: bytes) -> bytes:
        self.lock_held["ocr_pass"] = None if self.ocr_lock is None else self.ocr_lock.locked()
        if data == BOOM:
            raise RuntimeError("secret internal detail")
        return data

    def postprocess(self, found: bytes, *, user_id: str | None = None) -> ReceiptData:
        assert user_id == USER.user_id
        self.lock_held["postprocess"] = None if self.ocr_lock is None else self.ocr_lock.locked()
        return _BY_CONTENT[found]()


class FakeReceipts:
    def __init__(self) -> None:
        self.rows = {
            1: {"id": 1, "merchant_name": "Cafe", "image_path": "u/1.jpg", "total_amount": 1000,
                "items": [{"name": "Latte", "quantity": 1, "unit_price": 1000, "amount": 1000}]},
            2: {"id": 2, "merchant_name": "NoImage", "image_path": "", "items": []},
        }
        self.listed: tuple[int, int] | None = None

    def list_receipts(self, limit: int = 50, offset: int = 0) -> list[dict[str, Any]]:
        self.listed = (limit, offset)
        return [{k: v for k, v in r.items() if k != "items"} for r in self.rows.values()]

    def get_receipt_with_items(self, receipt_id: int) -> dict[str, Any] | None:
        return self.rows.get(receipt_id)

    def delete_receipt(self, receipt_id: int) -> bool:
        return self.rows.pop(receipt_id, None) is not None


class FakeStorage:
    def create_signed_url(self, path: str, *, expires_in: int = 3600) -> str:
        return f"https://signed.example/{path}?e={expires_in}"


class Env:
    def __init__(self, *, settings: ApiSettings | None = None) -> None:
        self.engine = FakeEngine()
        self.receipts = FakeReceipts()
        self.stores = UserStores(
            catalog_read=cast(Any, SimpleNamespace(org_id=None)),
            receipts=cast(Any, self.receipts),
            storage=cast(Any, FakeStorage()),
        )
        app = FastAPI()
        app.include_router(routes.router)
        app.state.engine = self.engine
        app.state.ocr_lock = self.engine.ocr_lock = asyncio.Lock()
        app.state.jpeg_slots = asyncio.Semaphore(MAX_PARALLEL_JPEG)
        app.state.settings = settings or ApiSettings("http://supabase.test", "pk", rate_limit_enabled=False)
        app.dependency_overrides[get_current_user] = lambda: USER
        app.dependency_overrides[get_user_stores] = lambda: self.stores
        self.client = TestClient(app)


def _pdf(pages: int, size: tuple[int, int] = (100, 100)) -> bytes:
    pdf = pdfium.PdfDocument.new()
    for _ in range(pages):
        pdf.new_page(*size)
    buf = BytesIO()
    pdf.save(buf)
    pdf.close()
    return buf.getvalue()


class TestApiRoutes(unittest.TestCase):
    def setUp(self) -> None:
        self.env = Env()

    def test_single_ocr(self) -> None:
        env = self.env
        r = env.client.post("/api/v1/receipts/ocr", files={"file": ("a.jpg", GOOD)})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["merchant_name"], "Cafe")
        self.assertIsNone(env.engine.scoped_calls[0]["storage_store"])

    def test_single_ocr_judges_the_content_not_the_file_name_and_refuses_oversize(self) -> None:
        client = self.env.client
        self.assertEqual(client.post("/api/v1/receipts/ocr", files={"file": ("a.txt", GOOD)}).status_code, 200)
        gif = BytesIO()
        Image.new("RGB", (4, 4)).save(gif, "GIF")
        self.assertEqual(client.post("/api/v1/receipts/ocr", files={"file": ("a.jpg", gif.getvalue())}).status_code, 400)
        big = client.post("/api/v1/receipts/ocr", files={"file": ("a.png", b"x" * (MAX_UPLOAD_BYTES + 1))})
        self.assertEqual(big.status_code, 413)

    def test_an_upload_without_a_length_is_read_and_stopped_at_the_limit(self) -> None:
        def send(data: bytes) -> int:
            head = b'--b\r\nContent-Disposition: form-data; name="file"; filename="a.png"\r\n\r\n'
            r = self.env.client.post(
                "/api/v1/receipts/ocr",
                content=iter([head, data, b"\r\n--b--\r\n"]),  # an iterator is sent chunked: no Content-Length
                headers={"content-type": "multipart/form-data; boundary=b"},
            )
            self.assertNotIn("content-length", r.request.headers)
            return r.status_code

        self.assertEqual(send(GOOD), 200)
        self.assertEqual(send(b"x" * (MAX_UPLOAD_BYTES + 100 * 1024)), 413)

    def test_docs_offer_the_file_of_the_ocr_endpoint(self) -> None:
        paths = self.env.client.get("/openapi.json").json()["paths"]
        body = paths["/api/v1/receipts/ocr"]["post"]["requestBody"]
        self.assertEqual(body["content"]["multipart/form-data"]["schema"]["required"], ["file"])

    def test_valid_a4_pdf_passes_upload_check(self) -> None:
        a4 = _pdf(2, (595, 842))
        with mock.patch.dict(_BY_CONTENT, {a4: _receipt}):
            r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.pdf", a4)})
        self.assertEqual(r.status_code, 200)

    def test_only_the_ocr_runs_under_the_ocr_lock(self) -> None:
        r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)})
        self.assertEqual(r.status_code, 200)
        # catalog and duplicate lookups (postprocess) are network calls: they run after the lock is released
        self.assertEqual(self.env.engine.lock_held, {"ocr_pass": True, "postprocess": False})

    def test_the_lock_is_released_when_ocr_fails(self) -> None:
        with self.assertRaises(RuntimeError):
            self.env.client.post("/api/v1/receipts/ocr", files={"file": ("boom.png", BOOM)})
        self.assertFalse(self.env.client.app.state.ocr_lock.locked())  # type: ignore[attr-defined]
        self.assertNotIn("postprocess", self.env.engine.lock_held)

    def test_heic_upload_passes_the_upload_check(self) -> None:
        raw = heic_bytes((32, 32))
        with mock.patch.dict(_BY_CONTENT, {raw: _receipt}):
            r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("IMG_0001.HEIC", raw)})
        self.assertEqual(r.status_code, 200)

    def test_pdf_check_holds_ocr_lock(self) -> None:
        lock = self.env.client.app.state.ocr_lock  # type: ignore[attr-defined]
        held: list[bool] = []
        with mock.patch.dict(_BY_CONTENT, {b"%PDF-x": _receipt}), mock.patch("api.service._check_pdf_budget", side_effect=lambda _d: held.append(lock.locked())):
            self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.pdf", b"%PDF-x")})
        self.assertEqual(held, [True])

    def test_upload_decode_budget_is_enforced(self) -> None:
        client = self.env.client
        too_many = client.post("/api/v1/receipts/ocr", files={"file": ("a.pdf", _pdf(MAX_PDF_PAGES + 1))})
        self.assertEqual(too_many.status_code, 400)
        corrupt = client.post("/api/v1/receipts/ocr", files={"file": ("a.jpg", b"not an image")})
        self.assertEqual(corrupt.status_code, 400)
        self.assertEqual(client.post("/api/v1/receipts/ocr", files={"file": ("a.pdf", b"%PDF-broken")}).status_code, 400)
        self.assertEqual(self.env.engine.scoped_calls, [])  # rejected before OCR

    def test_ocr_reads_the_catalog_of_the_org_it_is_given(self) -> None:
        catalog = cast(Any, self.env.stores.catalog_read)
        for query, org in (("?org_id=7", 7), ("", None)):  # no org: the global seeds only
            self.assertEqual(self.env.client.post(f"/api/v1/receipts/ocr{query}", files={"file": ("a.png", GOOD)}).status_code, 200)
            self.assertEqual((self.env.engine.scoped_calls[-1]["catalog_store"], catalog.org_id), (catalog, org))

    def test_stores_use_only_the_callers_token_and_the_publishable_key(self) -> None:
        request = SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(settings=ApiSettings("http://supabase.test", "pk"))))
        with mock.patch.dict("os.environ", {"SUPABASE_SECRET_KEY": "sb_secret_oops"}):
            gen = cast(Any, get_user_stores(cast(Any, request), USER))
            stores = next(gen)
            for store in (stores.catalog_read, stores.receipts, stores.storage):
                headers = cast(Any, store)._client.headers
                self.assertEqual((headers["apikey"], headers["authorization"]), ("pk", "Bearer tok"))
            gen.close()

    def test_list_get_delete(self) -> None:
        env = self.env
        r = env.client.get("/api/v1/receipts", params={"limit": 5, "offset": 2})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(len(r.json()), 2)
        self.assertEqual(env.receipts.listed, (5, 2))
        self.assertEqual(env.client.get("/api/v1/receipts", params={"limit": 101}).status_code, 422)

        self.assertEqual(env.client.get("/api/v1/receipts/1").json()["items"][0]["name"], "Latte")
        self.assertEqual(env.client.get("/api/v1/receipts/999").status_code, 404)

        self.assertEqual(env.client.delete("/api/v1/receipts/1").status_code, 204)
        self.assertEqual(env.client.delete("/api/v1/receipts/1").status_code, 404)
        self.assertEqual(env.client.get("/api/v1/receipts/1").status_code, 404)

    def test_image_url(self) -> None:
        client = self.env.client
        r = client.get("/api/v1/receipts/1/image-url")
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json(), {"url": "https://signed.example/u/1.jpg?e=3600", "expires_in": 3600})
        self.assertEqual(client.get("/api/v1/receipts/2/image-url").status_code, 404)
        self.assertEqual(client.get("/api/v1/receipts/999/image-url").status_code, 404)

    def test_image_url_with_an_unsafe_stored_path_is_404(self) -> None:
        self.env.receipts.rows[1]["image_path"] = "../other-bucket/x.jpg"  # a row the owner wrote directly through RLS
        with mock.patch.object(
            self.env.stores.storage, "create_signed_url", side_effect=ValueError("Unsafe storage path.")
        ):
            self.assertEqual(self.env.client.get("/api/v1/receipts/1/image-url").status_code, 404)

    def test_export_excel_returns_xlsx(self) -> None:
        r = self.env.client.post("/api/v1/receipts/export-excel", json={"receipt_ids": [1, 2]})
        self.assertEqual(r.status_code, 200)
        self.assertTrue(r.content.startswith(b"PK"))
        self.assertEqual(
            r.headers["content-type"], "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        )
        self.assertIn("attachment", r.headers["content-disposition"])

    def test_export_excel_404_if_any_missing(self) -> None:
        client = self.env.client
        self.assertEqual(client.post("/api/v1/receipts/export-excel", json={"receipt_ids": [1, 999]}).status_code, 404)
        self.assertEqual(client.post("/api/v1/receipts/export-excel", json={"receipt_ids": []}).status_code, 422)

    def test_quantity_zero_is_preserved(self) -> None:
        rows = [{"name": "Free", "quantity": 0, "amount": 0}, {"name": "Unset", "quantity": None, "amount": 5}]
        items = receipt_from_row({"items": rows}).items
        self.assertEqual([it.quantity for it in items], [0, 1])

        self.env.receipts.rows[3] = {"id": 3, "merchant_name": "Zero", "items": rows[:1]}
        with mock.patch.object(routes, "export_excel", return_value=b"PK") as export:
            r = self.env.client.post("/api/v1/receipts/export-excel", json={"receipt_ids": [3]})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(export.call_args.args[0][0].items[0].quantity, 0)

    def test_requests_without_valid_auth_are_401(self) -> None:
        class FakeHttp:
            async def get(self, *_a: Any, **_k: Any) -> Any:
                return SimpleNamespace(status_code=401)

        app = FastAPI()
        app.include_router(routes.router)
        app.state.settings = ApiSettings("http://supabase.test", "pk")
        app.state.http = FakeHttp()
        client = TestClient(app)
        self.assertEqual(client.get("/api/v1/receipts").status_code, 401)
        self.assertEqual(client.get("/api/v1/receipts", headers={"Authorization": "Bearer nope"}).status_code, 401)


if __name__ == "__main__":
    unittest.main()
