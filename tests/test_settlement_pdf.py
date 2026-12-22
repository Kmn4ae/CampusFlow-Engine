"""Settlement PDFs (report, handover, bank, evidence): the Typst data builders, the PDF text itself (read back with
pdfium) and the API. Synthetic data only."""

import asyncio
import json
import re
import tempfile
import threading
import time
import unittest
from datetime import date
from io import BytesIO
from pathlib import Path
from typing import Any
from unittest import mock
from urllib.parse import unquote

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
import pypdfium2 as pdfium
from fastapi import FastAPI
from fastapi.testclient import TestClient
from PIL import Image

from api import settlement_pdf
from api.app import supabase_error, supabase_unreachable
from api.auth import ApiSettings, get_current_user
from engine import settlement_pdf as sp
from engine.settlement_export import build_settlement_report
from tests.test_settlement_export import CATS, ENTRIES, EVENTS, USER, YEAR, FakeSupabase, tables

# every character that means something to Typst, plus an import and a call that would run if it were code
EVIL = '#panic("x") $ [ ] \\ * _ < > @ `raw` // /* */ #import "@preview/x:1" #set page(width: 1pt)'


def text_of(pdf: bytes) -> str:
    doc = pdfium.PdfDocument(pdf)
    try:
        return "".join(page.get_textpage().get_text_range() for page in doc)
    finally:
        doc.close()


def squeeze(s: str) -> str:
    return re.sub(r"\s+", "", s)


def page_count(pdf: bytes) -> int:
    doc = pdfium.PdfDocument(pdf)
    try:
        return len(doc)
    finally:
        doc.close()


def jpeg(color: tuple[int, int, int] = (200, 30, 30), size: tuple[int, int] = (3000, 2000)) -> bytes:
    out = BytesIO()
    Image.new("RGB", size, color).save(out, "JPEG")
    return out.getvalue()


def entry(id: int, kind: str, amount: int, on: str, cat: int | None, **kw: Any) -> dict[str, Any]:
    base = {
        "id": id, "org_id": 1, "fiscal_year_id": 7, "kind": kind, "amount": amount, "occurred_on": on, "category_id": cat,
        "event_id": None, "summary": f"거래{id}", "counterparty": "", "memo": "", "prior_year_correction": False, "evidence_path": "",
    }
    return {**base, **kw}


class Pure(unittest.TestCase):
    def report(self, mode: Any = "public", entries: list[dict[str, Any]] | None = None, **kw: Any):
        return build_settlement_report(
            org_name=kw.pop("org_name", "테스트학과"), year=YEAR, date_from=date(2026, 1, 1), date_to=date(2026, 12, 31),
            mode=mode, categories=CATS, events=EVENTS, entries=ENTRIES if entries is None else entries,
        )

    def test_hangul_won_sign_and_table_are_in_the_pdf(self) -> None:
        pdf = sp.render_pdf(sp.report_data(self.report(org_name="₩한글학과"), [sp.signer("학회장", "홍길동")]))
        text = squeeze(text_of(pdf))
        for word in ["수지결산서", "₩한글학과", "기초잔액", "수입합계", "지출합계", "기말잔액", "거래내역", "결재", "학회장", "홍길동", "맛식당", "1/1"]:
            self.assertIn(word, text, word)
        self.assertIn("50,000", text)  # a money cell
        self.assertTrue(pdf.startswith(b"%PDF"))

    def test_text_that_means_something_to_typst_stays_text_in_all_four_documents(self) -> None:
        cats = [{**c, "name": c["name"] + EVIL} if c["id"] == 3 else c for c in CATS]
        ents = [{**e, "summary": EVIL, "counterparty": EVIL, "memo": EVIL} for e in ENTRIES]
        r = build_settlement_report(org_name=EVIL, year={**YEAR, "cabinet_name": EVIL}, date_from=date(2026, 1, 1), date_to=date(2026, 12, 31), mode="internal", categories=cats, events=[{"id": 1, "name": EVIL}], entries=ents)
        closing = {
            "id": 1, "status": "requested", "closing_balance_krw": 5, "closing_note": EVIL, "missing_evidence_count": 0, "duplicate_suspect_count": 0,
            "unlinked_bank_row_count": 0, "bank_ending_balance_krw": None, "balance_diff_krw": None, "reported_bank_balance_krw": None,
            "requested_by": "u1", "requested_at": "2026-12-01T00:00:00+00:00", "approved_by": None, "approved_at": None,
        }
        bank = [{"id": 1, "occurred_at": "2026-03-01T00:00:00+00:00", "type_label": EVIL, "counterparty": EVIL, "in_amount": 1, "out_amount": 0, "balance": 1, "transaction_id": None}]
        picked = sp.pick_evidence([entry(1, "expense", 5, "2026-03-01", 3, summary=EVIL, counterparty=EVIL, evidence_path="a.jpg")], CATS, YEAR, date(2026, 1, 1), date(2026, 12, 31), set())
        docs = {
            "report": sp.report_data(r, [sp.signer(EVIL, EVIL)]),
            "handover": sp.handover_data(EVIL, YEAR, closing, {"u1": EVIL}),
            "bank": sp.bank_data(EVIL, YEAR, date(2026, 1, 1), date(2026, 12, 31), bank, 5, True, [sp.signer(EVIL, EVIL)]),
            "evidence": sp.evidence_data(EVIL, YEAR, date(2026, 1, 1), date(2026, 12, 31), picked, {1: jpeg(size=(60, 40))}, {}),
        }
        for kind, data in docs.items():
            data, images = data if isinstance(data, tuple) else (data, None)
            text = squeeze(text_of(sp.render_pdf(data, images)))
            self.assertIn(squeeze(EVIL), text, kind)
        self.assertEqual(page_count(sp.render_pdf(docs["handover"])), 1)  # `#set page(width: 1pt)` did not run

    def test_a_page_number_on_every_page_and_the_table_header_repeats(self) -> None:
        ents = [entry(i, "expense", 100, "2026-03-01", 3, summary=f"행{i}") for i in range(10, 160)]
        pdf = sp.render_pdf(sp.report_data(self.report(entries=[ENTRIES[0], *ents]), []))
        n = page_count(pdf)
        self.assertGreater(n, 2)
        doc = pdfium.PdfDocument(pdf)
        try:
            for i in range(n):
                t = squeeze(doc[i].get_textpage().get_text_range())
                self.assertIn(f"{i + 1}/{n}", t)
                if i:
                    self.assertIn("번호날짜항목", t)  # the header row, repeated on the page
        finally:
            doc.close()

    def test_empty_period_and_empty_lists_have_a_sentence(self) -> None:
        r = build_settlement_report(org_name="학과", year=YEAR, date_from=date(2026, 1, 1), date_to=date(2026, 12, 31), mode="public", categories=CATS, events=[], entries=[])
        t = squeeze(text_of(sp.render_pdf(sp.report_data(r, []))))
        self.assertIn(squeeze("이 기간에는 거래가 없습니다."), t)
        self.assertIn("없음", t)
        b = squeeze(text_of(sp.render_pdf(sp.bank_data("학과", YEAR, date(2026, 1, 1), date(2026, 12, 31), [], 0, False, []))))
        self.assertIn(squeeze("이 기간에는 은행 거래가 없습니다."), b)
        e = squeeze(text_of(sp.render_pdf(*sp.evidence_data("학과", YEAR, date(2026, 1, 1), date(2026, 12, 31), sp.pick_evidence([], CATS, YEAR, date(2026, 1, 1), date(2026, 12, 31), set()), {}, {}))))
        self.assertIn(squeeze("이 기간에는 붙일 증빙 사진이 없습니다."), e)

    def test_bank_rows_of_one_second_follow_the_balance_chain_not_the_id(self) -> None:
        t = "2026-03-01T00:00:00+00:00"
        rows = [  # 900 -> +100 = 1000 -> -300 = 700 -> -100 = 600, but the ids say otherwise
            {"id": 1, "occurred_at": t, "in_amount": 0, "out_amount": 100, "balance": 600},
            {"id": 2, "occurred_at": t, "in_amount": 100, "out_amount": 0, "balance": 1000},
            {"id": 3, "occurred_at": t, "in_amount": 0, "out_amount": 300, "balance": 700},
            {"id": 0, "occurred_at": "2026-02-28T00:00:00+00:00", "in_amount": 0, "out_amount": 0, "balance": 900},
            {"id": 9, "occurred_at": "2026-02-27T00:00:00+00:00", "in_amount": 0, "out_amount": 0, "balance": 900},  # earlier, higher id
        ]
        self.assertEqual([r["id"] for r in sp.chained(rows)], [9, 0, 2, 3, 1])
        # two rows nobody leads into: the one that starts at the previous balance (900) comes first, not the lower id
        pair = [
            {"id": 1, "occurred_at": t, "in_amount": 100, "out_amount": 0, "balance": 600},
            {"id": 2, "occurred_at": t, "in_amount": 100, "out_amount": 0, "balance": 1000},
            {"id": 0, "occurred_at": "2026-02-28T00:00:00+00:00", "in_amount": 0, "out_amount": 0, "balance": 900},
        ]
        self.assertEqual([r["id"] for r in sp.chained(pair)], [0, 2, 1])
        # three rows start at 1000, two of them can follow it: only one order uses all three (1000 -> 1100 -> 1000 -> 1050)
        trap = [
            {"id": 0, "occurred_at": "2026-02-28T00:00:00+00:00", "in_amount": 0, "out_amount": 0, "balance": 1000},
            {"id": 2, "occurred_at": t, "in_amount": 50, "out_amount": 0, "balance": 1050},
            {"id": 3, "occurred_at": t, "in_amount": 100, "out_amount": 0, "balance": 1100},
            {"id": 4, "occurred_at": t, "in_amount": 0, "out_amount": 100, "balance": 1000},
        ]
        self.assertEqual([r["id"] for r in sp.chained(trap)], [0, 3, 4, 2])
        # no full chain (a row is missing from the file): still every row, in the old greedy order
        broken = [trap[0], trap[1], trap[3]]
        self.assertEqual(sorted(r["id"] for r in sp.chained(broken)), [0, 2, 4])

    def test_bank_sheet_summary_and_names_only_when_asked(self) -> None:
        rows = [
            {"id": 1, "occurred_at": "2026-03-01T01:00:00+00:00", "type_label": "전자금융", "counterparty": "비밀입금자", "in_amount": 1000, "out_amount": 0, "balance": 11000, "transaction_id": None},
            {"id": 2, "occurred_at": "2026-03-02T01:00:00+00:00", "type_label": "체크카드", "counterparty": "비밀가게", "in_amount": 0, "out_amount": 500, "balance": 10500, "transaction_id": 4},
            {"id": 3, "occurred_at": "2026-03-03T01:00:00+00:00", "type_label": "체크카드", "counterparty": "비밀가게2", "in_amount": 0, "out_amount": 200, "balance": 10300, "transaction_id": None},
        ]
        data = sp.bank_data("학과", YEAR, date(2026, 1, 1), date(2026, 12, 31), rows, 10000, False, [])
        self.assertNotIn("비밀", str(data))  # not in the data at all, so not in the PDF
        s = {x["label"]: x["value"] for x in data["summary"]}
        self.assertEqual(s["은행 기초 잔액"], "10,000")
        self.assertEqual(s["은행 기말 잔액"], "10,300")
        self.assertEqual(s["은행 − 장부 차이"], "300")
        self.assertEqual(s["장부와 연결됨"], "1건 (33.3%)")
        self.assertEqual(s["증빙 필요 (연결 없는 출금)"], "1건")
        self.assertEqual(s["연결 안 된 입금"], "1건")
        self.assertIn("2026-03-01 10:00", [r["at"] for r in data["rows"]])  # Korean time
        self.assertIn("비밀입금자", str(sp.bank_data("학과", YEAR, date(2026, 1, 1), date(2026, 12, 31), rows, 0, True, [])))

    def test_evidence_picks_what_the_web_sheet_picks(self) -> None:
        ents = [
            entry(1, "expense", 10, "2026-03-02", 3, evidence_path="a.jpg"),
            entry(2, "expense", 10, "2026-03-01", 3, evidence_path="b.PDF"),
            entry(3, "expense", 10, "2026-03-03", 3),
            entry(4, "expense", 10, "2026-03-04", 4, evidence_path="refund.jpg"),  # a student's money
            entry(5, "expense", 10, "2026-03-05", 3, evidence_path="e.jpg"),
            entry(6, "income", 10, "2026-03-06", 2, evidence_path="income.jpg"),
            entry(7, "expense", 10, "2025-12-31", 3, evidence_path="old.jpg", prior_year_correction=True),  # counts as Jan 1
            entry(8, "expense", 10, "2026-07-01", 3, evidence_path="later.jpg"),
        ]
        p = sp.pick_evidence(ents, CATS, YEAR, date(2026, 1, 1), date(2026, 3, 31), {5})
        self.assertEqual([e["id"] for e in p["images"]], [7, 1])
        self.assertEqual([e["id"] for e in p["pdfs"]], [2])
        self.assertEqual([e["id"] for e in p["missing"]], [3])
        self.assertEqual((p["student_money"], p["excluded"]), (1, 1))

    def test_no_bundled_font_is_an_error_not_a_pdf_without_hangul(self) -> None:
        with mock.patch.object(sp, "FONT_DIR", Path("/nonexistent")):
            with self.assertRaisesRegex(RuntimeError, "Korean font"):
                sp.render_pdf({"kind": "bank"})

    def test_system_fonts_are_not_used(self) -> None:
        with mock.patch("engine.settlement_pdf.typst.compile", return_value=b"%PDF") as compile_:
            sp.render_pdf({"kind": "bank"})
        self.assertTrue(compile_.call_args.kwargs["ignore_system_fonts"])
        self.assertEqual(compile_.call_args.kwargs["font_paths"], [str(sp.FONT_DIR)])


class Cross(unittest.TestCase):
    """Defects found in cross review of PR #43."""

    @staticmethod
    def leftovers() -> set[Path]:
        return set(Path(tempfile.gettempdir()).glob("campusflow-pdf-*"))

    def sheet(self, names: list[str]) -> tuple[dict[str, Any], dict[str, bytes]]:
        ents = [entry(i, "expense", 1000 * i, "2026-03-01", 3, summary=name, counterparty="가맹점", evidence_path=f"a/{i}.jpg") for i, name in enumerate(names, 1)]
        picked = sp.pick_evidence(ents, CATS, YEAR, date(2026, 1, 1), date(2026, 12, 31), set())
        return sp.evidence_data("학과", YEAR, date(2026, 1, 1), date(2026, 12, 31), picked, {e["id"]: jpeg(size=(300, 400)) for e in picked["images"]}, {})

    def test_photos_go_to_the_compiler_as_files_not_as_numbers_in_the_json(self) -> None:
        data, images = self.sheet(["a"] * 5)
        self.assertEqual(sorted(images), [f"p{i}.jpg" for i in range(1, 6)])
        self.assertEqual([c["img"] for c in data["cells"]], [f"p{i}.jpg" for i in range(1, 6)])
        self.assertLess(len(json.dumps(data)), 5000)  # no byte arrays: 60 photos used to be 70 MB of JSON
        self.assertEqual(page_count(sp.render_pdf(data, images)), 2)  # 4 + 1 cells

    def test_the_compile_folder_is_gone_afterwards_also_when_the_compile_fails(self) -> None:
        before = self.leftovers()
        data, images = self.sheet(["a"] * 2)
        sp.render_pdf(data, images)
        with self.assertRaises(Exception):
            sp.render_pdf(data, {**images, "p1.jpg": b"not a jpeg"})  # Typst cannot decode it
        self.assertEqual(self.leftovers(), before)

    def test_only_server_made_file_names_are_written(self) -> None:
        before = self.leftovers()
        data, images = self.sheet(["a"])
        for bad in ["../p1.jpg", "sub/p1.jpg", "/tmp/p1.jpg", "p1.png", "p.jpg", "p1.jpg.typ", "settlement.typ", "p١.jpg", "p1.jpg\n", " p1.jpg"]:
            with self.assertRaises(ValueError, msg=bad):
                sp.render_pdf(data, {**images, bad: b"x"})
        self.assertEqual(self.leftovers(), before)  # refused before anything was written

    def test_a_photo_name_outside_the_compile_folder_is_not_read(self) -> None:
        data, images = self.sheet(["a"])
        outside = Path(tempfile.gettempdir()) / "campusflow-outside.jpg"
        outside.write_bytes(jpeg(size=(30, 30)))
        try:
            data["cells"][0]["img"] = "../" + outside.name
            with self.assertRaises(Exception):
                sp.render_pdf(data, images)
        finally:
            outside.unlink()

    def test_handover_difference_is_bank_minus_ledger_like_the_database(self) -> None:
        # fiscal_year_closings.balance_diff_krw = bank - ledger (20261231: v_bank_end - v_balance), as in the bank PDF
        closing = {
            "id": 1, "status": "closed", "closing_balance_krw": 1000, "closing_note": "", "missing_evidence_count": 0, "duplicate_suspect_count": 0,
            "unlinked_bank_row_count": 0, "bank_ending_balance_krw": 700, "balance_diff_krw": -300, "reported_bank_balance_krw": 700,
            "requested_by": "u1", "requested_at": "2026-12-01T00:00:00+00:00", "approved_by": "u2", "approved_at": "2026-12-02T00:00:00+00:00",
        }
        data = sp.handover_data("학과", YEAR, closing, {})
        items = {i["label"]: i["value"] for i in data["items"]}
        self.assertEqual(items["은행 − 장부 차이"], "-300")  # bank 700 < ledger 1000: negative
        self.assertNotIn("장부 − 은행 원장 차이", items)
        self.assertGreater(closing["closing_balance_krw"], closing["bank_ending_balance_krw"])
        text = squeeze(text_of(sp.render_pdf(data)))
        self.assertIn(squeeze("은행 − 장부 차이") + "-300", text)

    def test_memo_column_of_the_internal_report_is_left_aligned(self) -> None:
        r = build_settlement_report(
            org_name="학과", year=YEAR, date_from=date(2026, 1, 1), date_to=date(2026, 12, 31), mode="internal", categories=CATS, events=EVENTS,
            entries=[entry(1, "carryover", 1000000, "2026-01-01", None), entry(2, "expense", 5000, "2026-03-01", 3, summary="적요칸", memo="메모칸")],
        )
        doc = pdfium.PdfDocument(sp.render_pdf(sp.report_data(r, [])))
        try:
            page = doc[0]
            tp = page.get_textpage()
            xs = {}
            for word in ["메모", "메모칸", "수입"]:
                found = tp.search(word).get_next()
                assert found is not None, word
                xs[word] = tp.get_charbox(found[0])[0]  # left edge of the first letter
        finally:
            doc.close()
        # the header and the cell start at the same left edge (a right-aligned cell would start further right)
        self.assertAlmostEqual(xs["메모"], xs["메모칸"], delta=1.0)

    def test_a_long_name_cannot_push_the_photo_out_of_its_cell(self) -> None:
        long = "아주 긴 적요 " * 40  # more than the cell can show in many lines
        data, images = self.sheet(["가" * 5000, "짧은 적요", long, "짧은 적요", "가" * 5000])  # the first one: a clipped name, in a cell of the first (shorter) page
        pdf = sp.render_pdf(data, images)
        doc = pdfium.PdfDocument(pdf)
        try:
            self.assertEqual(len(doc), 2)
            for page in doc:
                boxes = [obj.get_bounds() for obj in page.get_objects(filter=[pdfium.raw.FPDF_PAGEOBJ_PATH])]  # type: ignore[attr-defined]
                images_on_page = [obj.get_bounds() for obj in page.get_objects(filter=[pdfium.raw.FPDF_PAGEOBJ_IMAGE])]  # type: ignore[attr-defined]
                self.assertTrue(images_on_page)
                for left, bottom, right, top in images_on_page:
                    holders = [b for b in boxes if b[0] <= left + 0.5 and b[1] <= bottom + 0.5 and b[2] >= right - 0.5 and b[3] >= top - 0.5]
                    self.assertTrue(holders, (left, bottom, right, top))  # some cell border encloses the photo
                    cell = min(holders, key=lambda b: (b[2] - b[0]) * (b[3] - b[1]))
                    self.assertLess((cell[2] - cell[0]) * (cell[3] - cell[1]), 0.3 * page.get_width() * page.get_height())  # a cell, not the page
                # the photo of a long-named cell is smaller than the one of a short-named cell, but never gone or clipped
                heights = sorted(t - b for _, b, _, t in images_on_page)
                self.assertGreater(heights[0], 40)  # points: still readable
        finally:
            doc.close()


class PdfFake(FakeSupabase):
    """FakeSupabase plus Storage objects and the `and=(occurred_at.gte.X,occurred_at.lt.Y)` filter of bank_rows."""

    def __init__(self, data: dict[str, list[dict[str, Any]]], objects: dict[str, bytes] | None = None) -> None:
        super().__init__(data)
        self.objects = objects or {}

    def handler(self, req: httpx.Request) -> httpx.Response:
        if "/storage/v1/object/" in req.url.path:
            self.requests.append(req)
            data = self.objects.get(unquote(req.url.path.split("/receipt-images/", 1)[1]))
            return httpx.Response(404, json={"message": "LEAKED"}) if data is None else httpx.Response(200, content=data)
        return super().handler(req)

    def _match(self, row: dict[str, Any], params: dict[str, str]) -> bool:  # type: ignore[override]
        if "and" in params:
            from datetime import datetime

            lo, hi = re.findall(r"occurred_at\.(?:gte|lt)\.([^,)]+)", params["and"])
            if not datetime.fromisoformat(lo) <= datetime.fromisoformat(row["occurred_at"]) < datetime.fromisoformat(hi):
                return False
        return FakeSupabase._match(row, {k: v for k, v in params.items() if k != "and"})

    def storage_requests(self) -> list[httpx.Request]:
        return [r for r in self.requests if "/storage/" in r.url.path]


def pdf_tables(**over: Any) -> dict[str, list[dict[str, Any]]]:
    base = {
        "memberships": [
            {"id": 1, "org_id": 1, "fiscal_year_id": 7, "user_id": "user-1", "role_id": 2, "status": "active"},
            {"id": 2, "org_id": 1, "fiscal_year_id": 7, "user_id": "user-2", "role_id": 1, "status": "active"},
            {"id": 3, "org_id": 1, "fiscal_year_id": 7, "user_id": "user-3", "role_id": 3, "status": "revoked"},
        ],
        "org_roles": [{"id": 1, "org_id": 1, "name": "학회장", "sort_order": 1}, {"id": 2, "org_id": 1, "name": "총무", "sort_order": 3}, {"id": 3, "org_id": 1, "name": "부학회장", "sort_order": 2}],
        "profiles": [{"id": 1, "user_id": "user-1", "full_name": "김총무"}, {"id": 2, "user_id": "user-2", "full_name": "박학회장"}, {"id": 3, "user_id": "user-3", "full_name": "전임자"}],
        "bank_rows": [],
        "fiscal_year_closings": [],
    }
    return tables(**{**base, **over})


PUB = "https://sb.example/storage/v1/object/authenticated/receipt-images/"
URL = "/api/v1/settlement/export-pdf"


def client(fake: PdfFake, authed: bool = True) -> TestClient:
    app = FastAPI()
    app.include_router(settlement_pdf.router)
    app.add_exception_handler(httpx.HTTPStatusError, supabase_error)  # type: ignore[arg-type]
    app.add_exception_handler(httpx.RequestError, supabase_unreachable)  # type: ignore[arg-type]
    app.state.settings = ApiSettings("https://sb.example", "PUB-KEY", rate_limit_enabled=False)
    app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(fake.handler))
    if authed:
        app.dependency_overrides[get_current_user] = lambda: USER
    return TestClient(app)


def post(fake: PdfFake, doc_type: str, **body: Any) -> Any:
    return client(fake).post(URL, json={"doc_type": doc_type, "fiscal_year_id": 7, **body})


PERSONAL = {"students", "student_payments", "student_refunds", "transaction_evidences", "cohort_fees", "bank_rows", "fiscal_year_closings"}


class ApiCommon(unittest.TestCase):
    def test_no_token_is_401_and_nothing_is_read(self) -> None:
        fake = PdfFake(pdf_tables())
        self.assertEqual(client(fake, authed=False).post(URL, json={"doc_type": "report", "fiscal_year_id": 7}).status_code, 401)
        self.assertEqual(fake.requests, [])

    def test_bad_requests_are_422(self) -> None:
        fake = PdfFake(pdf_tables())
        c = client(fake)
        base = {"doc_type": "report", "fiscal_year_id": 7}
        for bad in [{"doc_type": "excel"}, {"fiscal_year_id": 0}, {"mode": "other"}, {"date_from": "2026-05-02", "date_to": "2026-05-01"}, {"date_to": "2027-01-01"}, {"date_from": "2025-12-31"}, {"exclude_ids": list(range(201))}]:
            self.assertEqual(c.post(URL, json={**base, **bad}).status_code, 422, bad)

    def test_a_period_given_by_one_end_must_also_be_inside_the_year(self) -> None:
        for kind in ["report", "handover", "bank", "evidence"]:
            for bad in [{"date_from": "2027-01-01"}, {"date_to": "2025-12-31"}, {"date_from": "2025-12-31"}, {"date_to": "2027-01-01"}]:
                self.assertEqual(post(PdfFake(pdf_tables()), kind, **bad).status_code, 422, (kind, bad))
        self.assertEqual(post(PdfFake(pdf_tables()), "report", date_from="2026-12-31").status_code, 200)  # the last day alone

    def test_unknown_year_is_404(self) -> None:
        for kind in ["report", "handover", "bank", "evidence"]:
            self.assertEqual(post(PdfFake(pdf_tables()), kind, fiscal_year_id=99).status_code, 404, kind)

    def test_the_secret_key_is_never_used_and_every_read_carries_the_callers_token(self) -> None:
        fake = PdfFake(pdf_tables(ledger_entries=[entry(1, "expense", 5, "2026-03-01", 3, evidence_path="u/evidence/a.jpg")]), {"u/evidence/a.jpg": jpeg()})
        with mock.patch.dict("os.environ", {"SUPABASE_SECRET_KEY": "SECRET-KEY"}):  # set on the server by mistake
            for kind in ["report", "handover", "bank", "evidence"]:
                post(fake, kind)
        self.assertTrue(fake.requests)
        for req in fake.requests:
            self.assertEqual(req.headers["authorization"], "Bearer tok")
            self.assertEqual(req.headers["apikey"], "PUB-KEY")
            self.assertNotIn("SECRET-KEY", str(req.headers) + str(req.url))

    def test_pdf_is_built_off_the_event_loop(self) -> None:
        loop_thread: list[int] = []
        fake = PdfFake(pdf_tables())
        original = fake.handler
        fake.handler = lambda req: (loop_thread.append(threading.get_ident()), original(req))[1]  # type: ignore[method-assign]
        built_on: list[int] = []

        def spy(data: Any, images: Any = None) -> bytes:
            built_on.append(threading.get_ident())
            return sp.render_pdf(data, images)

        with mock.patch.object(settlement_pdf, "render_pdf", spy):
            self.assertEqual(post(fake, "report").status_code, 200)
        self.assertTrue(loop_thread and built_on)
        self.assertNotIn(built_on[0], loop_thread)

    def test_a_document_with_too_many_rows_is_413_and_is_not_compiled(self) -> None:
        expenses = [entry(i, "expense", 1, "2026-03-01", 3) for i in range(1, 52)]  # no photo: the evidence sheet lists them all
        bank_rows = [{**ApiBank.ROWS[0], "id": i, "balance": 1000 * i} for i in range(1, 52)]
        full = PdfFake(pdf_tables(ledger_entries=expenses, bank_rows=bank_rows))
        with mock.patch.object(settlement_pdf, "MAX_PDF_ROWS", 50), mock.patch.object(settlement_pdf, "render_pdf", return_value=b"%PDF") as render:
            for kind in ["report", "bank", "evidence"]:
                self.assertEqual(post(full, kind).status_code, 413, kind)
            render.assert_not_called()
            for kind in ["report", "bank", "evidence"]:
                self.assertEqual(post(PdfFake(pdf_tables()), kind).status_code, 200, kind)

    def test_at_most_two_evidence_exports_hold_photos_at_a_time(self) -> None:
        ents = [entry(i, "expense", 1, "2026-03-01", 3, evidence_path=f"u/evidence/{i}.jpg") for i in range(1, 4)]
        fake = PdfFake(pdf_tables(ledger_entries=ents), {f"u/evidence/{i}.jpg": jpeg(size=(100, 100)) for i in range(1, 4)})
        app = FastAPI()
        app.include_router(settlement_pdf.router)
        app.state.settings = ApiSettings("https://sb.example", "PUB-KEY", rate_limit_enabled=False)
        app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(fake.handler))
        app.dependency_overrides[get_current_user] = lambda: USER
        live, peak = 0, 0
        original = settlement_pdf._evidence

        async def spy(*a: Any, **k: Any) -> Any:
            nonlocal live, peak
            live += 1
            peak = max(peak, live)
            try:
                await asyncio.sleep(0.05)
                return await original(*a, **k)
            finally:
                live -= 1

        async def run() -> list[int]:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://t") as c:
                rs = await asyncio.gather(*(c.post(URL, json={"doc_type": "evidence", "fiscal_year_id": 7}) for _ in range(6)))
            return [r.status_code for r in rs]

        with mock.patch.object(settlement_pdf, "_evidence", spy):
            self.assertEqual(asyncio.run(run()), [200] * 6)
        self.assertEqual(peak, 2)

    def test_at_most_two_pdfs_are_compiled_at_a_time(self) -> None:
        fake = PdfFake(pdf_tables())
        app = FastAPI()
        app.include_router(settlement_pdf.router)
        app.state.settings = ApiSettings("https://sb.example", "PUB-KEY", rate_limit_enabled=False)
        app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(fake.handler))
        app.dependency_overrides[get_current_user] = lambda: USER
        live, peak, lock = 0, 0, threading.Lock()

        def slow(data: Any, images: Any = None) -> bytes:
            nonlocal live, peak
            with lock:
                live += 1
                peak = max(peak, live)
            time.sleep(0.15)
            with lock:
                live -= 1
            return b"%PDF-fake"

        async def run() -> list[int]:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://t") as c:
                rs = await asyncio.gather(*(c.post(URL, json={"doc_type": "report", "fiscal_year_id": 7}) for _ in range(6)))
            return [r.status_code for r in rs]

        with mock.patch.object(settlement_pdf, "render_pdf", slow):
            self.assertEqual(asyncio.run(run()), [200] * 6)
        self.assertEqual(peak, 2)


class ApiReport(unittest.TestCase):
    def test_public_report_headers_text_and_it_never_touches_personal_tables_or_memos(self) -> None:
        fake = PdfFake(pdf_tables())
        r = post(fake, "report", date_from="2026-01-01", date_to="2026-12-31")
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.headers["content-type"], "application/pdf")
        self.assertEqual(r.headers["cache-control"], "no-store")
        cd = r.headers["content-disposition"]
        self.assertIn('filename="settlement_report_2026_20260101_20261231_public.pdf"', cd)
        self.assertEqual(unquote(cd.split("filename*=UTF-8''")[1]), "수지결산서_2026_20260101_20261231_공개용.pdf")
        self.assertTrue(cd.isascii())
        self.assertFalse(fake.tables_asked() & PERSONAL)
        for req in fake.requests:
            if req.url.path.endswith("ledger_entries"):
                self.assertNotIn("memo", req.url.params["select"])
        text = squeeze(text_of(r.content))
        for word in ["테스트학과", "다온", "맛식당", "박학회장", "김총무", "학회장", "총무"]:
            self.assertIn(word, text, word)
        for secret in ["비밀메모", "개인후원자김", "메모A", "홍길동", "전임자"]:  # a memo, a donor, a student, a revoked officer
            self.assertNotIn(secret, text, secret)
        self.assertLess(text.index("박학회장"), text.index("김총무"))  # the order of the roles (학회장 before 총무)

    def test_whole_year_is_the_default_period(self) -> None:
        r = post(PdfFake(pdf_tables()), "report")
        self.assertIn('settlement_report_2026_20260101_20261231_public.pdf', r.headers["content-disposition"])

    def test_internal_without_roster_right_is_403(self) -> None:
        for mems in ([], [{"id": 1, "user_id": "other", "status": "active", "fiscal_year_id": 7}], [{"id": 1, "user_id": "user-1", "status": "revoked", "fiscal_year_id": 7}]):
            fake = PdfFake(pdf_tables(memberships=mems))
            self.assertEqual(post(fake, "report", mode="internal").status_code, 403, mems)
            self.assertFalse(fake.tables_asked() & {"students", "student_payments", "student_refunds", "ledger_entries"})

    def test_internal_report_has_memos_and_the_student_tables(self) -> None:
        r = post(PdfFake(pdf_tables()), "report", mode="internal")
        self.assertEqual(r.status_code, 200)
        self.assertIn("_internal.pdf", r.headers["content-disposition"])
        self.assertTrue(unquote(r.headers["content-disposition"]).endswith("_내부용.pdf"))
        text = squeeze(text_of(r.content))
        for word in ["비밀메모", "개인후원자김", "내부용", "입학년도별", "환불내역", "2024"]:
            self.assertIn(word, text, word)


class ApiHandover(unittest.TestCase):
    CLOSING = {
        "id": 5, "fiscal_year_id": 7, "status": "requested", "closing_balance_krw": 123456, "closing_note": "소명 메모 #1", "missing_evidence_count": 2,
        "duplicate_suspect_count": 1, "unlinked_bank_row_count": 3, "bank_ending_balance_krw": 120000, "balance_diff_krw": -3456, "reported_bank_balance_krw": 120000,
        "requested_by": "user-1", "requested_at": "2026-12-20T03:00:00+00:00", "approved_by": None, "approved_at": None,
    }

    def test_no_closing_is_404_and_a_cancelled_one_does_not_count(self) -> None:
        self.assertEqual(post(PdfFake(pdf_tables()), "handover").status_code, 404)
        fake = PdfFake(pdf_tables(fiscal_year_closings=[{**self.CLOSING, "status": "cancelled"}]))
        self.assertEqual(post(fake, "handover").status_code, 404)

    def test_requested_closing_is_marked_as_not_final(self) -> None:
        r = post(PdfFake(pdf_tables(fiscal_year_closings=[self.CLOSING])), "handover")
        self.assertEqual(r.status_code, 200)
        self.assertIn("settlement_handover_2026.pdf", r.headers["content-disposition"])
        text = squeeze(text_of(r.content))
        for word in ["연도마감확인서", "확정되지않은마감요청", "123,456", "-3,456", "2건", "소명메모#1", "김총무", "2026-12-2012:00", "요청자", "승인자"]:
            self.assertIn(word, text, word)

    def test_closed_closing_wins_over_a_newer_request_and_shows_the_approver(self) -> None:
        closed = {**self.CLOSING, "id": 6, "status": "closed", "approved_by": "user-2", "approved_at": "2026-12-21T00:00:00+00:00", "closing_balance_krw": 777}
        text = squeeze(text_of(post(PdfFake(pdf_tables(fiscal_year_closings=[self.CLOSING, closed])), "handover").content))
        self.assertIn("마감확정", text)
        self.assertIn("777", text)
        self.assertIn("박학회장", text)
        self.assertNotIn("확정되지않은", text)


class ApiBank(unittest.TestCase):
    ROWS = [
        {"id": 1, "org_id": 1, "occurred_at": "2026-03-01T01:00:00+00:00", "type_label": "전자금융", "counterparty": "비밀입금자", "in_amount": 1000, "out_amount": 0, "balance": 11000, "transaction_id": None},
        {"id": 2, "org_id": 1, "occurred_at": "2026-03-02T01:00:00+00:00", "type_label": "체크카드", "counterparty": "비밀가게", "in_amount": 0, "out_amount": 500, "balance": 10500, "transaction_id": 4},
        {"id": 3, "org_id": 1, "occurred_at": "2026-07-02T01:00:00+00:00", "type_label": "체크카드", "counterparty": "여름가게", "in_amount": 0, "out_amount": 100, "balance": 10400, "transaction_id": None},
        {"id": 4, "org_id": 2, "occurred_at": "2026-03-02T01:00:00+00:00", "type_label": "다른학과", "counterparty": "다른조직", "in_amount": 9, "out_amount": 0, "balance": 9, "transaction_id": None},
    ]

    def test_without_roster_right_is_403_and_no_bank_row_is_read(self) -> None:
        fake = PdfFake(pdf_tables(memberships=[], bank_rows=self.ROWS))
        self.assertEqual(post(fake, "bank").status_code, 403)
        self.assertNotIn("bank_rows", fake.tables_asked())

    def test_period_org_and_names(self) -> None:
        fake = PdfFake(pdf_tables(bank_rows=self.ROWS))
        r = post(fake, "bank", date_from="2026-03-01", date_to="2026-03-31")
        self.assertEqual(r.status_code, 200)
        self.assertIn("settlement_bank_2026_20260301_20260331.pdf", r.headers["content-disposition"])
        text = squeeze(text_of(r.content))
        for word in ["은행대조표", "전자금융", "체크카드", "증빙필요", "연결됨", "10,500"]:
            self.assertIn(word, text, word)
        for word in ["여름가게", "다른조직", "다른학과"]:  # outside the period, another org
            self.assertNotIn(word, text, word)
        self.assertNotIn("비밀", text)  # names only when asked for
        bank_reqs = [x for x in fake.requests if x.url.path.endswith("bank_rows")]
        self.assertTrue(all("counterparty" not in x.url.params["select"] for x in bank_reqs))
        named = squeeze(text_of(post(fake, "bank", date_from="2026-03-01", date_to="2026-03-31", with_counterparty=True).content))
        self.assertIn("비밀입금자", named)
        self.assertIn("비밀가게", named)

    def test_period_edges_are_korean_midnights(self) -> None:
        rows = [
            {**self.ROWS[0], "id": 1, "occurred_at": "2026-02-28T15:00:00+00:00", "type_label": "첫날자정", "balance": 1},  # 2026-03-01 00:00 KST
            {**self.ROWS[0], "id": 2, "occurred_at": "2026-02-28T14:59:59+00:00", "type_label": "전날끝", "balance": 2},
            {**self.ROWS[0], "id": 3, "occurred_at": "2026-03-01T14:59:59+00:00", "type_label": "마지막날끝", "balance": 3},
            {**self.ROWS[0], "id": 4, "occurred_at": "2026-03-01T15:00:00+00:00", "type_label": "다음날", "balance": 4},
        ]
        text = squeeze(text_of(post(PdfFake(pdf_tables(bank_rows=rows)), "bank", date_from="2026-03-01", date_to="2026-03-01").content))
        self.assertIn("첫날자정", text)
        self.assertIn("마지막날끝", text)
        self.assertNotIn("전날끝", text)
        self.assertNotIn("다음날", text)


class ApiEvidence(unittest.TestCase):
    def fake(self, objects: dict[str, bytes], **extra: Any) -> PdfFake:
        ents = [
            entry(10, "expense", 11000, "2026-03-01", 3, counterparty="맛식당", summary="식비", evidence_path="u/evidence/ok.jpg"),
            entry(11, "expense", 22000, "2026-03-02", 3, summary="찢어진 사진", evidence_path="u/evidence/broken.jpg"),
            entry(12, "expense", 33000, "2026-03-03", 3, summary="사라진 사진", evidence_path="u/evidence/gone.jpg"),
            entry(13, "expense", 44000, "2026-03-04", 3, summary="계약서", evidence_path="u/evidence/doc.pdf"),
            entry(14, "expense", 55000, "2026-03-05", 3, summary="증빙 없는 건"),
            entry(15, "expense", 66000, "2026-03-06", 4, summary="학생 환불", evidence_path="u/evidence/refund.jpg"),
            entry(16, "income", 77000, "2026-03-07", 2, summary="수입", evidence_path="u/evidence/income.jpg"),
            entry(17, "expense", 88000, "2026-03-08", 3, summary="나중에 뺄 건", evidence_path="u/evidence/skip.jpg"),
        ]
        objs = {"u/evidence/ok.jpg": jpeg(), "u/evidence/broken.jpg": b"not an image at all", "u/evidence/refund.jpg": jpeg(), "u/evidence/skip.jpg": jpeg(), **objects}
        return PdfFake(pdf_tables(ledger_entries=extra.get("ledger_entries", ents)), objs)

    def test_four_up_sheet_lists_what_is_missing_and_never_reads_a_students_receipt(self) -> None:
        fake = self.fake({})
        r = post(fake, "evidence", exclude_ids=[17])
        self.assertEqual(r.status_code, 200)
        self.assertIn("settlement_evidence_2026_20260101_20261231.pdf", r.headers["content-disposition"])
        text = squeeze(text_of(r.content))
        for word in ["증빙철", "No.10", "2026-03-01", "11,000", "맛식당", "PDF증빙", "계약서", "44,000", "증빙이없거나읽지못한건", "증빙없음", "55,000", "내려받지못함", "사진을읽지못함", "찢어진사진", "사라진사진"]:
            self.assertIn(word, text, word)
        self.assertNotIn("학생환불", text)
        self.assertNotIn("나중에뺄건", text)
        self.assertIn("제외", text)
        asked = {unquote(x.url.path.split("/receipt-images/")[1]) for x in fake.storage_requests()}
        self.assertEqual(asked, {"u/evidence/ok.jpg", "u/evidence/broken.jpg", "u/evidence/gone.jpg"})  # not the refund, income, PDF or excluded one
        for req in fake.storage_requests():
            self.assertEqual(req.headers["authorization"], "Bearer tok")
            self.assertEqual(req.headers["apikey"], "PUB-KEY")
            self.assertTrue(str(req.url).startswith(PUB))

    def test_the_photo_is_shrunk_before_it_goes_into_the_pdf(self) -> None:
        r = post(self.fake({}), "evidence")  # the stored photo is 3000 x 2000
        doc = pdfium.PdfDocument(r.content)
        try:
            sizes = [obj.get_px_size() for page in doc for obj in page.get_objects(filter=[pdfium.raw.FPDF_PAGEOBJ_IMAGE])]  # type: ignore[attr-defined]
        finally:
            doc.close()
        self.assertTrue(sizes)
        self.assertEqual({max(s) for s in sizes}, {900})

    def test_more_than_sixty_photos_is_413_and_nothing_is_downloaded(self) -> None:
        ents = [entry(i, "expense", 1, "2026-03-01", 3, evidence_path=f"u/evidence/{i}.jpg") for i in range(1, 62)]
        fake = self.fake({}, ledger_entries=ents)
        self.assertEqual(post(fake, "evidence").status_code, 413)
        self.assertEqual(fake.storage_requests(), [])
        self.assertEqual(post(fake, "evidence", exclude_ids=[1]).status_code, 200)  # 60 are fine

    def test_an_object_over_the_size_limit_is_listed_not_embedded(self) -> None:
        one = [entry(10, "expense", 11000, "2026-03-01", 3, counterparty="맛식당", evidence_path="u/evidence/ok.jpg")]
        fake = self.fake({}, ledger_entries=one)
        size = len(fake.objects["u/evidence/ok.jpg"])
        for limit, embedded in [(size, True), (size - 1, False)]:  # exactly the limit is fine, one byte more is not
            with mock.patch.object(settlement_pdf, "MAX_UPLOAD_BYTES", limit):
                pdf = post(fake, "evidence").content
            doc = pdfium.PdfDocument(pdf)
            try:
                images = [o for page in doc for o in page.get_objects(filter=[pdfium.raw.FPDF_PAGEOBJ_IMAGE])]  # type: ignore[attr-defined]
            finally:
                doc.close()
            self.assertEqual(bool(images), embedded, limit)
            self.assertEqual("내려받지못함" in squeeze(text_of(pdf)), not embedded, limit)

    def test_an_unsafe_storage_path_is_not_requested(self) -> None:
        ents = [entry(1, "expense", 5, "2026-03-01", 3, summary="나쁜경로", evidence_path="../other/x.jpg"), entry(2, "expense", 5, "2026-03-02", 3, summary="나쁜경로2", evidence_path="u/evidence/a.jpg?x=1")]
        fake = self.fake({}, ledger_entries=ents)
        text = squeeze(text_of(post(fake, "evidence").content))
        self.assertEqual(fake.storage_requests(), [])
        self.assertIn("내려받지못함", text)

    def test_an_expired_token_is_401_not_a_missing_photo(self) -> None:
        fake = self.fake({})
        original = fake.handler

        def handler(req: httpx.Request) -> httpx.Response:
            return httpx.Response(401, json={}) if "/storage/" in req.url.path else original(req)

        fake.handler = handler  # type: ignore[method-assign]
        self.assertEqual(post(fake, "evidence").status_code, 401)

    def test_a_few_photos_in_flight_at_a_time(self) -> None:
        ents = [entry(i, "expense", 1, "2026-03-01", 3, evidence_path=f"u/evidence/{i}.jpg") for i in range(1, 21)]
        fake = self.fake({f"u/evidence/{i}.jpg": jpeg(size=(200, 200)) for i in range(1, 21)}, ledger_entries=ents)
        live, peak = 0, 0
        original = settlement_pdf._Rest.download

        async def spy(self: Any, bucket: str, path: str, limit: int) -> bytes | None:
            nonlocal live, peak
            live += 1
            peak = max(peak, live)
            await asyncio.sleep(0.01)
            try:
                return await original(self, bucket, path, limit)
            finally:
                live -= 1

        with mock.patch.object(settlement_pdf._Rest, "download", spy):
            self.assertEqual(post(fake, "evidence").status_code, 200)
        self.assertEqual(peak, 4)

    def test_empty_period_is_a_sheet_with_a_sentence(self) -> None:
        r = post(self.fake({}), "evidence", date_from="2026-11-01", date_to="2026-11-30")
        self.assertEqual(r.status_code, 200)
        self.assertIn("이 기간에는 붙일 증빙 사진이 없습니다.".replace(" ", ""), squeeze(text_of(r.content)))


if __name__ == "__main__":
    unittest.main()
