import asyncio
import base64
import hashlib
import json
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
from api import ocr_token, routes
from api.auth import ApiSettings, CurrentUser, get_current_user
from api.schemas import receipt_from_row
from engine import ArchiveImageError
from tests.heic_fixture import heic_bytes
from api.service import MAX_PARALLEL_JPEG, MAX_PDF_PAGES, MAX_UPLOAD_BYTES, UserStores, get_user_stores
from engine.schemas import LineItem, ReceiptData, ReceiptValidation
from engine.supabase_store import DUPLICATE_RACE_MESSAGE, FILE_CHANGED_MESSAGE, SaveReceiptResult

USER = CurrentUser(user_id="user-1", access_token="tok")


def _receipt(*, balanced: bool = True, status: str = "pass", dup: int | None = None) -> ReceiptData:
    return ReceiptData(
        merchant_name="Cafe",
        business_number="1234567890",
        approval_number="A1",
        total_amount=1000,
        items=[LineItem(name="Latte", quantity=1, unit_price=1000, amount=1000)],
        validation=ReceiptValidation(
            items_sum=1000,
            expected_total=1000,
            diff_amount=0 if balanced else 5,
            is_balanced=balanced,
            has_low_confidence=False,
            format_status=status,
        ),
        duplicate_of_id=dup,
    )


def _png(width: int) -> bytes:
    """A real 1-pixel-high PNG; the width makes the content distinct for the fake engine."""
    buf = BytesIO()
    Image.new("RGB", (width, 1)).save(buf, "PNG")
    return buf.getvalue()


GOOD, UNBALANCED, REJECT, DUP, BOOM, REVIEW = (_png(w) for w in range(1, 7))

_BY_CONTENT = {
    GOOD: lambda: _receipt(),
    UNBALANCED: lambda: _receipt(balanced=False),
    REJECT: lambda: _receipt(status="reject"),
    REVIEW: lambda: _receipt(status="review"),
    DUP: lambda: _receipt(dup=7),
}


class FakeEngine:
    def __init__(self) -> None:
        self.scoped_calls: list[dict[str, Any]] = []
        self.learn_calls: list[tuple[ReceiptData, dict[str, Any]]] = []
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

    def learn(self, receipt: ReceiptData, **kwargs: Any) -> SaveReceiptResult | None:
        self.learn_calls.append((receipt, kwargs))
        return None if kwargs.get("save_receipt") is False else SaveReceiptResult(receipt_id=42)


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


OFFICER_ORG = 7


class RosterHttp:
    """PostgREST as use_org_catalog() sees it: USER is a current officer of OFFICER_ORG only."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, str], dict[str, str]]] = []

    async def get(self, url: str, *, params: dict[str, str], headers: dict[str, str]) -> Any:
        table = url.rsplit("/", 1)[-1]
        self.calls.append((table, params, headers))
        officer = table != "fiscal_years" or params["org_id"] == f"eq.{OFFICER_ORG}"
        return SimpleNamespace(raise_for_status=lambda: None, json=lambda: [{"id": 1}] if officer else [])


class Env:
    def __init__(self, *, with_catalog_learn: bool = True, settings: ApiSettings | None = None) -> None:
        self.engine = FakeEngine()
        self.receipts = FakeReceipts()
        catalog = SimpleNamespace(org_id=None)  # one store for reading and learning, as get_user_stores makes it
        self.stores = UserStores(
            catalog_read=cast(Any, catalog),
            receipts=cast(Any, self.receipts),
            storage=cast(Any, FakeStorage()),
            catalog_learn=cast(Any, catalog) if with_catalog_learn else None,
        )
        app = FastAPI()
        app.include_router(routes.router)
        app.state.engine = self.engine
        app.state.ocr_lock = self.engine.ocr_lock = asyncio.Lock()
        app.state.jpeg_slots = asyncio.Semaphore(MAX_PARALLEL_JPEG)
        app.state.settings = settings or ApiSettings("http://supabase.test", "pk", ocr_token_enforce=False, rate_limit_enabled=False)
        app.state.http = self.roster = RosterHttp()
        app.dependency_overrides[get_current_user] = lambda: USER
        app.dependency_overrides[get_user_stores] = lambda: self.stores
        self.client = TestClient(app)


def _files(*items: tuple[str, bytes]) -> list[tuple[str, tuple[str, bytes]]]:
    return [("files", item) for item in items]


def _pdf(pages: int, size: tuple[int, int] = (100, 100)) -> bytes:
    pdf = pdfium.PdfDocument.new()
    for _ in range(pages):
        pdf.new_page(*size)
    buf = BytesIO()
    pdf.save(buf)
    pdf.close()
    return buf.getvalue()


_PAYLOAD = {
    "receipt": {
        "merchant_name": "Cafe",
        "business_number": "1234567890",
        "approval_number": "A1",
        "total_amount": 1000,
        "items": [{"name": "Latte", "unit_price": 1000, "amount": 1000}],
    },
    "update_if_duplicate": True,
    "user_id": "attacker",
}


SECRET = "route-test-secret-" + "k" * 24


def _settings(**kw: Any) -> ApiSettings:
    return ApiSettings("http://supabase.test", "pk", ocr_token_secret=SECRET, rate_limit_enabled=False, **kw)


def _token(data: bytes, *, user: str = "user-1", status: str = "pass", now: float | None = None, **claims: Any) -> str:
    fields: dict[str, Any] = dict(total_amount=1000, business_number="1234567890", transaction_date="")  # what the fake engine reads from GOOD
    fields.update(claims)
    return ocr_token.issue(SECRET, user_id=user, file_hash=hashlib.sha256(data).hexdigest(), format_status=status, now=now, **fields)


class TestOcrTokenFlow(unittest.TestCase):
    """PT-04..PT-09: what /receipts/confirm does with the token that /receipts/ocr and /receipts/batch hand out."""

    def setUp(self) -> None:
        self.env = Env(settings=_settings(ocr_token_enforce=True))

    def confirm(self, token: str, *, data: bytes | None = GOOD, receipt: dict[str, Any] | None = None, env: Env | None = None, **extra: Any):
        payload = {**_PAYLOAD, "receipt": {**_PAYLOAD["receipt"], **(receipt or {})}, "ocr_token": token, **extra}
        return (env or self.env).client.post(
            "/api/v1/receipts/confirm",
            data={"payload": json.dumps(payload)},
            files={"file": ("a.png", data)} if data is not None else None,
        )

    def saved(self, env: Env | None = None) -> int:
        return len((env or self.env).engine.learn_calls)

    def test_ocr_signs_what_it_read_and_confirm_accepts_it(self) -> None:
        r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)})
        token = r.json()["ocr_token"]
        claims = ocr_token.verify(SECRET, token, user_id="user-1")
        self.assertEqual((claims["fh"], claims["fs"], claims["ta"], claims["bn"]), (hashlib.sha256(GOOD).hexdigest(), "pass", 1000, "1234567890"))
        self.assertEqual(self.confirm(token).status_code, 200)
        self.assertEqual(self.saved(), 1)

    def test_batch_signs_every_receipt_it_returns_with_its_own_verdict(self) -> None:
        files = _files(("a.png", GOOD), ("b.png", REVIEW), ("c.png", REJECT), ("d.png", DUP))
        out = self.env.client.post("/api/v1/receipts/batch", files=files).json()
        verdicts = [ocr_token.verify(SECRET, o["receipt"]["ocr_token"], user_id="user-1")["fs"] for o in out]
        self.assertEqual(verdicts, ["pass", "review", "reject", "pass"])  # the duplicate is signed too: it can still be confirmed
        hashes = [ocr_token.verify(SECRET, o["receipt"]["ocr_token"], user_id="user-1")["fh"] for o in out]
        self.assertEqual(hashes, [hashlib.sha256(d).hexdigest() for d in (GOOD, REVIEW, REJECT, DUP)])

    def test_no_secret_means_no_token_is_issued(self) -> None:
        env = Env()  # the default fixture: no OCR_TOKEN_SECRET
        self.assertEqual(env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)}).json()["ocr_token"], "")

    def test_a_missing_token_is_403_and_nothing_is_saved(self) -> None:
        for token in ("", "garbage", "a.b"):
            self.assertEqual(self.confirm(token).status_code, 403, token)
        self.assertEqual(self.saved(), 0)
        self.assertEqual(self.env.engine.scoped_calls, [])  # not even a store was opened for it

    def test_a_tampered_token_is_403(self) -> None:
        token = _token(GOOD)
        payload, sig = token.split(".")
        raw = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        raw["fs"], raw["ta"] = "pass", 1
        forged = base64.urlsafe_b64encode(json.dumps(raw).encode()).rstrip(b"=").decode()
        self.assertEqual(self.confirm(f"{forged}.{sig}").status_code, 403)
        self.assertEqual(self.confirm(f"{payload}.{sig[:-2]}AA").status_code, 403)
        self.assertEqual(self.saved(), 0)

    def test_an_expired_token_is_403(self) -> None:
        self.assertEqual(self.confirm(_token(GOOD, now=1)).status_code, 403)
        self.assertEqual(self.saved(), 0)

    def test_another_users_token_is_403(self) -> None:
        self.assertEqual(self.confirm(_token(GOOD, user="user-2")).status_code, 403)
        self.assertEqual(self.saved(), 0)

    def test_a_token_for_a_different_file_is_403(self) -> None:
        # OCR read GOOD; the client uploads another receipt image with fields it typed in
        self.assertEqual(self.confirm(_token(GOOD), data=UNBALANCED).status_code, 403)
        self.assertEqual(self.saved(), 0)

    def test_without_a_file_the_receipt_file_hash_must_match_the_token(self) -> None:
        token, good_hash = _token(GOOD), hashlib.sha256(GOOD).hexdigest()
        self.assertEqual(self.confirm(token, data=None, receipt={"file_hash": good_hash}).status_code, 200)
        self.assertEqual(self.confirm(token, data=None, receipt={"file_hash": "0" * 64}).status_code, 403)
        self.assertEqual(self.confirm(token, data=None).status_code, 403)  # no hash at all
        self.assertEqual(self.saved(), 1)

    def test_a_receipt_the_server_rejected_cannot_be_saved_by_editing_the_fields(self) -> None:
        r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", REJECT)})
        token = r.json()["ocr_token"]
        # The client fills in everything the format check wanted (the fixture's _PAYLOAD receipt passes it)
        sent = self.confirm(token, data=REJECT)
        self.assertEqual(sent.status_code, 422)
        self.assertIn("rejected", sent.json()["detail"])
        self.assertEqual(self.confirm(token, data=REJECT, learn_catalog_only=True).status_code, 422)  # the catalog-only path is closed too
        self.assertEqual(self.confirm(token, data=None, receipt={"file_hash": hashlib.sha256(REJECT).hexdigest()}).status_code, 422)
        self.assertEqual(self.saved(), 0)

    def test_a_review_receipt_may_be_saved_after_a_person_corrects_it(self) -> None:
        self.assertEqual(self.confirm(_token(REVIEW, status="review"), data=REVIEW).status_code, 200)

    def test_edits_to_the_three_fields_are_logged_by_name_without_their_values(self) -> None:
        token = _token(GOOD)
        with self.assertLogs("api.routes", "INFO") as logs:
            self.assertEqual(self.confirm(token, receipt={"total_amount": 777777, "business_number": "9999999999", "transaction_date": "2026-05-05"}).status_code, 200)
        line = next(m for m in logs.output if "ocr_edited" in m)
        jti = ocr_token.verify(SECRET, token, user_id="user-1")["jti"]
        for expected in ("ocr_edited=True", "user=user-1", f"jti={jti}", "total_amount", "business_number", "transaction_date"):
            self.assertIn(expected, line)
        for secret_value in ("777777", "9999999999", "2026-05-05", "Cafe"):
            self.assertNotIn(secret_value, line)

    def test_only_the_edited_field_names_are_logged_and_an_unedited_confirm_logs_nothing(self) -> None:
        token = _token(GOOD)
        with self.assertLogs("api.routes", "INFO") as logs:
            self.confirm(token, receipt={"total_amount": 1200})
        line = next(m for m in logs.output if "ocr_edited" in m)
        self.assertIn("fields=total_amount", line)
        self.assertNotIn("business_number", line)
        with self.assertNoLogs("api.routes", "INFO"):
            self.assertEqual(self.confirm(token).status_code, 200)

    def test_edit_reason_is_accepted_but_not_logged(self) -> None:
        with self.assertLogs("api.routes", "INFO") as logs:
            r = self.confirm(_token(GOOD), receipt={"total_amount": 1200}, edit_reason="thermal paper faded 홍길동")
        self.assertEqual(r.status_code, 200)
        self.assertNotIn("faded", "\n".join(logs.output))

    def test_enforcement_off_only_warns(self) -> None:
        env = Env(settings=_settings(ocr_token_enforce=False))
        with self.assertLogs("api.routes", "WARNING") as logs:
            self.assertEqual(self.confirm("", env=env).status_code, 200)  # no token
        self.assertIn("missing", logs.output[0])
        self.assertIn("user=user-1", logs.output[0])
        with self.assertLogs("api.routes", "WARNING"):
            self.assertEqual(self.confirm(_token(GOOD, user="user-2"), env=env).status_code, 200)
        self.assertEqual(self.saved(env), 2)
        # A valid token is not a block either while the switch is off: even a rejected receipt only gets the old field check
        self.assertEqual(self.confirm(_token(REJECT, status="reject"), data=REJECT, env=env).status_code, 200)

    def test_enforcement_with_no_secret_refuses_everything(self) -> None:
        # Not reachable through ApiSettings.from_env, which stops the start-up: this keeps a hand-built setting safe
        env = Env(settings=ApiSettings("http://supabase.test", "pk", rate_limit_enabled=False))
        self.assertEqual(self.confirm(_token(GOOD), env=env).status_code, 403)
        self.assertEqual(self.saved(env), 0)

    def test_a_token_for_an_empty_hash_does_not_match_a_receipt_without_one(self) -> None:
        # The server never signs an empty hash; if one ever existed, "" == "" must not pass for a confirm that names no file
        token = ocr_token.issue(SECRET, user_id="user-1", file_hash="", format_status="pass", total_amount=1000, business_number="1234567890", transaction_date="")
        self.assertEqual(self.confirm(token, data=None).status_code, 403)
        self.assertEqual(self.saved(), 0)

    def test_a_verdict_the_server_does_not_know_is_signed_as_reject(self) -> None:
        unknown = _png(50)
        with mock.patch.dict(_BY_CONTENT, {unknown: lambda: _receipt(status="")}):
            token = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", unknown)}).json()["ocr_token"]
        self.assertEqual(ocr_token.verify(SECRET, token, user_id="user-1")["fs"], "reject")

    def test_without_a_secret_and_with_enforcement_off_confirm_is_silent(self) -> None:
        env = Env(settings=ApiSettings("http://supabase.test", "pk", rate_limit_enabled=False, ocr_token_enforce=False))
        with self.assertNoLogs("api.routes", "WARNING"):  # tokens are simply not in use: nothing to warn about
            self.assertEqual(self.confirm("", env=env).status_code, 200)

    def test_the_403_does_not_say_why(self) -> None:
        detail = {self.confirm(t, data=d).json()["detail"] for t, d in ((_token(GOOD, now=1), GOOD), (_token(GOOD), UNBALANCED), ("", GOOD))}
        self.assertEqual(len(detail), 1)


class TestBatchTotalLimit(unittest.TestCase):
    def test_the_limit_is_50_mib(self) -> None:
        self.assertEqual(routes.MAX_BATCH_TOTAL_BYTES, 50 * 1024 * 1024)

    def test_a_batch_over_the_total_is_413_and_nothing_is_processed_or_saved(self) -> None:
        env = Env()
        with mock.patch.object(routes, "MAX_BATCH_TOTAL_BYTES", len(GOOD) * 2):
            r = env.client.post("/api/v1/receipts/batch", params={"auto_save": "true"}, files=_files(("a.png", GOOD), ("b.png", GOOD), ("c.png", GOOD)))
        self.assertEqual((r.status_code, r.json()["detail"]), (413, "Batch upload exceeds 50 MB total limit."))
        self.assertEqual((env.engine.scoped_calls, env.engine.learn_calls), ([], []))  # the first two never reached OCR or the database

    def test_a_batch_exactly_at_the_total_is_accepted(self) -> None:
        env = Env()
        with mock.patch.object(routes, "MAX_BATCH_TOTAL_BYTES", len(GOOD) * 2):
            r = env.client.post("/api/v1/receipts/batch", files=_files(("a.png", GOOD), ("b.png", GOOD)))
        self.assertEqual([o["status"] for o in r.json()], ["ok", "ok"])

    def test_files_that_failed_validation_do_not_count_toward_the_total(self) -> None:
        env = Env()
        with mock.patch.object(routes, "MAX_BATCH_TOTAL_BYTES", len(GOOD)):
            r = env.client.post("/api/v1/receipts/batch", files=_files(("bad.txt", b"x" * 500), ("a.png", GOOD)))
        self.assertEqual([o["status"] for o in r.json()], ["error", "ok"])


class TestApiRoutes(unittest.TestCase):
    def setUp(self) -> None:
        self.env = Env()

    def _confirm(self, payload: dict[str, Any], env: Env | None = None, **kwargs: Any):
        return (env or self.env).client.post("/api/v1/receipts/confirm", data={"payload": json.dumps(payload)}, **kwargs)

    def test_single_ocr(self) -> None:
        env = self.env
        r = env.client.post("/api/v1/receipts/ocr", files={"file": ("a.jpg", GOOD)})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["merchant_name"], "Cafe")
        self.assertIsNone(env.engine.scoped_calls[0]["storage_store"])
        self.assertEqual(env.engine.learn_calls, [])

    def test_single_ocr_rejects_bad_extension_and_oversize(self) -> None:
        client = self.env.client
        self.assertEqual(client.post("/api/v1/receipts/ocr", files={"file": ("a.txt", GOOD)}).status_code, 400)
        big = client.post("/api/v1/receipts/ocr", files={"file": ("a.png", b"x" * (MAX_UPLOAD_BYTES + 1))})
        self.assertEqual(big.status_code, 413)

    def test_valid_a4_pdf_passes_upload_check(self) -> None:
        a4 = _pdf(2, (595, 842))
        with mock.patch.dict(_BY_CONTENT, {a4: lambda: _receipt()}):
            r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.pdf", a4)})
        self.assertEqual(r.status_code, 200)

    def test_only_the_ocr_runs_under_the_ocr_lock(self) -> None:
        r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", GOOD)})
        self.assertEqual(r.status_code, 200)
        # catalog and duplicate lookups (postprocess) are network calls: they run after the lock is released
        self.assertEqual(self.env.engine.lock_held, {"ocr_pass": True, "postprocess": False})

    def test_the_lock_is_released_when_ocr_fails(self) -> None:
        r = self.env.client.post("/api/v1/receipts/batch", files=_files(("boom.png", BOOM)))
        self.assertEqual(r.json()[0]["status"], "error")
        self.assertFalse(self.env.client.app.state.ocr_lock.locked())  # type: ignore[attr-defined]
        self.assertNotIn("postprocess", self.env.engine.lock_held)

    def test_heic_upload_passes_the_upload_check(self) -> None:
        raw = heic_bytes((32, 32))
        with mock.patch.dict(_BY_CONTENT, {raw: lambda: _receipt()}):
            r = self.env.client.post("/api/v1/receipts/ocr", files={"file": ("IMG_0001.HEIC", raw)})
        self.assertEqual(r.status_code, 200)

    def test_pdf_check_holds_ocr_lock(self) -> None:
        lock = self.env.client.app.state.ocr_lock  # type: ignore[attr-defined]
        held: list[bool] = []
        fake = {b"%PDF-x": lambda: _receipt()}
        with mock.patch.dict(_BY_CONTENT, fake), mock.patch("api.service._check_decode_budget", side_effect=lambda *_a: held.append(lock.locked())):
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

    def test_batch_isolates_each_file(self) -> None:
        env = self.env
        r = env.client.post(
            "/api/v1/receipts/batch",
            files=_files(
                ("good.jpg", GOOD),
                ("bad.txt", GOOD),
                ("big.png", b"x" * (MAX_UPLOAD_BYTES + 1)),
                ("boom.jpg", BOOM),
                ("dup.jpg", DUP),
            ),
        )
        self.assertEqual(r.status_code, 200)
        out = r.json()
        self.assertEqual([o["status"] for o in out], ["ok", "error", "error", "error", "duplicate"])
        self.assertEqual(out[0]["receipt"]["merchant_name"], "Cafe")
        self.assertIsNone(out[0]["receipt_id"])
        self.assertEqual(out[4]["duplicate_of_id"], 7)
        self.assertTrue(out[3]["error"])
        self.assertNotIn("secret", out[3]["error"])
        self.assertEqual(env.engine.learn_calls, [])

    def test_batch_rejects_more_than_20_files(self) -> None:
        r = self.env.client.post("/api/v1/receipts/batch", files=_files(*[(f"{i}.jpg", GOOD) for i in range(21)]))
        self.assertEqual(r.status_code, 400)

    def test_batch_auto_save_only_balanced_passing_receipts(self) -> None:
        env = self.env
        r = env.client.post(
            "/api/v1/receipts/batch",
            params={"auto_save": "true"},
            files=_files(("a.jpg", GOOD), ("b.jpg", UNBALANCED), ("c.jpg", REJECT), ("d.jpg", DUP), ("e.jpg", REVIEW)),
        )
        out = r.json()
        # "review" (poor image / checksum mismatch) is shown to a person first, never saved or learned unreviewed
        self.assertEqual([o["status"] for o in out], ["ok", "skipped", "skipped", "duplicate", "skipped"])
        self.assertEqual([o["receipt_id"] for o in out], [42, None, None, None, None])
        self.assertEqual(len(env.engine.learn_calls), 1)
        kwargs = env.engine.learn_calls[0][1]
        self.assertEqual(kwargs["user_id"], "user-1")
        self.assertEqual(kwargs["source_file"], GOOD)
        self.assertIs(kwargs["upload_image"], True)

    def test_confirm_saves_with_user_id_from_token(self) -> None:
        env = self.env
        r = self._confirm(_PAYLOAD, files={"file": ("a.jpg", GOOD)})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["receipt_id"], 42)
        receipt, kwargs = env.engine.learn_calls[0]
        self.assertEqual(receipt.merchant_name, "Cafe")
        self.assertEqual(kwargs["user_id"], "user-1")
        self.assertIs(kwargs["update_if_duplicate"], True)
        self.assertEqual(kwargs["source_file"], GOOD)
        self.assertIs(kwargs["upload_image"], True)
        self.assertIsNone(env.engine.scoped_calls[0]["catalog_store"])  # no org_id: saved, nothing learned
        self.assertEqual(env.roster.calls, [])

    def test_confirm_with_org_id_learns_that_orgs_catalog(self) -> None:
        env = self.env
        catalog = env.stores.catalog_learn
        self.assertEqual(self._confirm({**_PAYLOAD, "org_id": OFFICER_ORG}).status_code, 200)
        self.assertIs(env.engine.scoped_calls[0]["catalog_store"], catalog)
        self.assertEqual(cast(Any, catalog).org_id, OFFICER_ORG)
        self.assertEqual([c[0] for c in env.roster.calls], ["fiscal_years", "memberships"])
        for _, _, headers in env.roster.calls:  # as the caller, never with a stronger key
            self.assertEqual(headers, {"apikey": "pk", "Authorization": "Bearer tok"})
        self.assertEqual(env.roster.calls[1][1]["user_id"], "eq.user-1")

    def test_confirm_by_someone_who_is_not_a_current_officer_saves_but_learns_nothing(self) -> None:
        env = self.env
        with self.assertLogs("api.service", "WARNING") as logs:
            r = self._confirm({**_PAYLOAD, "org_id": OFFICER_ORG + 1})
        self.assertEqual((r.status_code, r.json()["receipt_id"]), (200, 42))
        self.assertIsNone(env.engine.scoped_calls[0]["catalog_store"])
        self.assertIn("org=8", logs.output[0])

    def test_learning_switched_off_asks_nothing_and_learns_nothing(self) -> None:
        env = Env(with_catalog_learn=False)
        self.assertEqual(self._confirm({**_PAYLOAD, "org_id": OFFICER_ORG}, env).status_code, 200)
        self.assertIsNone(env.engine.scoped_calls[0]["catalog_store"])
        self.assertEqual(env.roster.calls, [])

    def test_ocr_and_batch_read_the_orgs_catalog(self) -> None:
        for path, files, learns in (
            ("/api/v1/receipts/ocr", {"file": ("a.png", GOOD)}, False),
            ("/api/v1/receipts/batch", _files(("a.png", GOOD)), False),
            ("/api/v1/receipts/batch?auto_save=true", _files(("a.png", GOOD)), True),
        ):
            env = Env()
            url = f"{path}{'&' if '?' in path else '?'}org_id={OFFICER_ORG}"
            self.assertEqual(env.client.post(url, files=files).status_code, 200, path)
            catalog = env.stores.catalog_read
            self.assertEqual((env.engine.scoped_calls[0]["catalog_store"], cast(Any, catalog).org_id), (catalog, OFFICER_ORG), path)
            self.assertEqual(bool(env.roster.calls), learns, path)  # only a request that will write asks
            if learns:
                self.assertIs(env.engine.scoped_calls[1]["catalog_store"], catalog)

    def test_batch_auto_save_without_a_current_office_or_an_org_learns_nothing(self) -> None:
        for query in ("", f"&org_id={OFFICER_ORG + 1}"):
            env = Env()
            r = env.client.post(f"/api/v1/receipts/batch?auto_save=true{query}", files=_files(("a.png", GOOD)))
            self.assertEqual(r.json()[0]["receipt_id"], 42, query)
            self.assertIsNone(env.engine.scoped_calls[-1]["catalog_store"], query)

    def test_stores_use_only_the_callers_token_and_the_publishable_key(self) -> None:
        for enabled in (True, False):
            settings = ApiSettings("http://supabase.test", "pk", catalog_learn_enabled=enabled)
            request = SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(settings=settings)))
            with mock.patch.dict("os.environ", {"SUPABASE_SECRET_KEY": "sb_secret_oops"}):
                gen = cast(Any, get_user_stores(cast(Any, request), USER))
                stores = next(gen)
                self.assertIs(stores.catalog_learn, stores.catalog_read if enabled else None)
                for store in (stores.catalog_read, stores.receipts, stores.storage):
                    headers = cast(Any, store)._client.headers
                    self.assertEqual((headers["apikey"], headers["authorization"]), ("pk", "Bearer tok"))
                gen.close()

    def test_confirm_maps_learn_conflicts_to_409(self) -> None:
        for exc in (ValueError(FILE_CHANGED_MESSAGE), RuntimeError(DUPLICATE_RACE_MESSAGE)):
            with mock.patch.object(self.env.engine, "learn", side_effect=exc):
                r = self._confirm(_PAYLOAD, files={"file": ("a.jpg", GOOD)})
            self.assertEqual(r.status_code, 409)
            self.assertEqual(r.json()["detail"], str(exc))
        with mock.patch.object(self.env.engine, "learn", side_effect=ValueError("other")):
            with self.assertRaises(ValueError):  # unrelated errors are not turned into 409
                self._confirm(_PAYLOAD)

    def test_confirm_maps_an_undecodable_photo_to_400(self) -> None:
        with mock.patch.object(self.env.engine, "learn", side_effect=ArchiveImageError("x")):
            r = self._confirm(_PAYLOAD, files={"file": ("a.heic", heic_bytes((8, 8)))})
        self.assertEqual((r.status_code, r.json()["detail"]), (400, "Unreadable or corrupt file."))

    def test_confirm_without_file_does_not_upload(self) -> None:
        self.assertEqual(self._confirm(_PAYLOAD).status_code, 200)
        kwargs = self.env.engine.learn_calls[0][1]
        self.assertIsNone(kwargs["source_file"])
        self.assertIs(kwargs["upload_image"], False)

    def test_confirm_reject_is_422_and_teaches_nothing(self) -> None:
        env = self.env
        rejected = {**_PAYLOAD, "receipt": {**_PAYLOAD["receipt"], "approval_number": ""}, "org_id": OFFICER_ORG}
        for payload in (rejected, {**rejected, "learn_catalog_only": True}):  # the old catalog-only bypass
            self.assertEqual(self._confirm(payload).status_code, 422)
        self.assertEqual((env.engine.learn_calls, env.engine.scoped_calls, env.roster.calls), ([], [], []))

    def test_confirm_invalid_payload_is_422(self) -> None:
        r = self.env.client.post("/api/v1/receipts/confirm", data={"payload": "{not json"})
        self.assertEqual(r.status_code, 422)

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
