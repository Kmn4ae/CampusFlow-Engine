"""KB statement parsing. Cells are laid out like the real (anonymised) layout dump: 8 header cells at fixed x, every
column centred under its header, rows ~22.7 pt apart, 보낸분/받는분 wrapped a few points above and below the date, a
lone "-" for an empty 송금메모, a page number and "*" notes under the table, and the account number above the header on
page 1. The names, memos and amounts are made up."""

import asyncio
import unittest
from types import SimpleNamespace
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

from fastapi import FastAPI, HTTPException
from starlette.datastructures import Headers
from fastapi.testclient import TestClient

from api import bank
from api.auth import ApiSettings, CurrentUser, get_current_user, require_active_officer
from engine import bank_pdf
from engine.bank_pdf import BankPdfError, Cell, parse_pages

CENTRES = [70.8, 139.2, 210.2, 282.9, 346.9, 410.5, 485.3, 550.2]  # header centres in the dump
PITCH = 22.7


def cell(cx: float, y: float, text: str, h: float = 7.4) -> Cell:
    w = 5.0 * len(text)
    return Cell(cx - w / 2, y - h / 2, cx + w / 2, y + h / 2, text)


def header(y: float) -> list[Cell]:
    return [cell(c, y, n, 9.0) for c, n in zip(CENTRES, bank_pdf.HEADERS)]


def row(y: float, when: str, label: str, who: str | list[str], out: int, inn: int, bal: int, memo: str = "-") -> list[Cell]:
    lines = [who] if isinstance(who, str) else who
    cells = [cell(CENTRES[0], y, when), cell(CENTRES[1], y, label), cell(CENTRES[3], y, f"{out:,}"),
             cell(CENTRES[4], y, f"{inn:,}"), cell(CENTRES[5] - 3, y, f"{bal:,}"), cell(CENTRES[6], y + 0.35, memo),
             cell(CENTRES[7] - 2, y, "가가가")]  # 거래점 is dropped
    if len(lines) == 1:
        cells.append(cell(CENTRES[2], y, lines[0]))
    else:  # wrapped: one line above and one below the date line
        cells += [cell(CENTRES[2], y + 4.4, lines[0]), cell(CENTRES[2], y - 6.8, lines[1])]
    return cells


def footer() -> list[Cell]:
    return [Cell(544.9, 119.1, 559.6, 128.1, "1/2"), Cell(38.3, 85.4, 413.2, 95.1, "*가 가가가가 가가가 가가"),
            Cell(38.3, 71.8, 569.8, 82.3, "*가가 가가가가가 가가 AAA.AAAAAA.AAA")]


# oldest first: (when, label, who, out, in, balance after, memo); the account starts at 1,000,000
R1 = ("2026.03.0209:00:00", "전자금융", "가나다", 0, 300000, 1300000, "김가나2021000001")
R2 = ("2026.03.0209:00:00", "체크카드", "편의점", 5500, 0, 1294500, "-")  # same second as R1
R3 = ("2026.03.0310:00:00", "전자금융", ["김가나다라마바 ,", "사아"], 0, 300000, 1594500, "-")
R4 = ("2026.03.0412:30:00", "체크카드", "인쇄소", 20000, 0, 1574500, "-")
R5 = ("2026.03.0508:00:00", "체크카드", "식당", 4500, 0, 1570000, "-")


def pdf_pages(rows=(R5, R4, R3, R2, R1), split=3) -> list[list[Cell]]:
    """Newest first like KB: page 1 has a title and the account number above its header, page 2 repeats the header."""
    p1 = [Cell(40, 700, 300, 710, "계좌번호 99-99-999999"), *header(615.8)]
    y = 594.0
    for r in rows[:split]:
        p1 += row(y, *r)
        y -= PITCH
    p2 = header(734.9)
    y = 713.0
    for r in rows[split:]:
        p2 += row(y, *r)
        y -= PITCH
    return [p1 + footer(), p2 + footer()]


def expected(r):
    when, label, who, out, inn, bal, m = r
    who = who if isinstance(who, str) else " ".join(who)
    return bank_pdf.BankRow(when[:10].replace(".", "-") + " " + when[10:], label, who, "" if m == "-" else m, out, inn, bal)


class ParsePages(unittest.TestCase):
    def test_rows_oldest_first(self) -> None:
        rows = parse_pages(pdf_pages())
        self.assertEqual(rows, [expected(r) for r in (R1, R2, R3, R4, R5)])

    def test_wrapped_name_is_one_cell_joined_top_to_bottom(self) -> None:
        self.assertEqual(parse_pages(pdf_pages())[2].counterparty, "김가나다라마바 , 사아")

    def test_dash_memo_is_empty_and_memo_text_is_kept(self) -> None:
        rows = parse_pages(pdf_pages())
        self.assertEqual((rows[0].remit_memo, rows[1].remit_memo), ("김가나2021000001", ""))

    def test_nothing_else_of_the_page_reaches_the_rows(self) -> None:
        text = repr(parse_pages(pdf_pages()))
        for leaked in ("99-99", "계좌", "AAA", "가가가", "1/2", "*"):
            self.assertNotIn(leaked, text)

    def test_memo_that_looks_like_a_footer_is_kept(self) -> None:
        for memo in ("* 장학금", "1/2"):
            with self.subTest(memo=memo):
                rows = parse_pages(pdf_pages((R5, R4, R3, R2, (*R1[:6], memo))))
                self.assertEqual(rows[0].remit_memo, memo)

    def test_a_page_number_beside_the_last_row_lands_in_the_dropped_column(self) -> None:
        pages = pdf_pages()
        last = [c for c in pages[1] if c.text == "가가가"][-1]  # the last row's 거래점 cell
        pages[1].append(Cell(544.9, last.bottom - 1.0, 559.6, last.top - 1.0, "2/2"))
        self.assertEqual(parse_pages(pages), [expected(r) for r in (R1, R2, R3, R4, R5)])

    def test_text_between_rows_out_of_reach_of_both_is_ignored(self) -> None:
        pages = pdf_pages()
        last = [c for c in pages[1] if c.text == R1[1]][0]
        pages[1].append(cell(CENTRES[1], last.mid_y - 14.0, "가나"))  # 14 pt below the last row, past its reach
        self.assertEqual(parse_pages(pages)[0].type_label, "전자금융")

    def test_a_date_above_the_header_is_not_a_row(self) -> None:
        pages = pdf_pages()
        pages[0] += [cell(CENTRES[0], 780.0, "2026.12.16"), cell(CENTRES[1], 780.0, "10:00:00"),
                     cell(CENTRES[0], 760.0, "2026.12.1610:00:00")]
        self.assertEqual(len(parse_pages(pages)), 5)

    def test_a_page_whose_every_date_is_split_is_not_dropped(self) -> None:
        pages = pdf_pages()
        for c in [c for c in pages[1] if c.text in (R2[0], R1[0])]:
            pages[1].remove(c)
            pages[1] += [cell(CENTRES[0], c.mid_y + 3, "2026.03.02"), cell(CENTRES[0], c.mid_y - 3, "09:00:00")]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")

    def test_dates_on_a_page_without_the_header(self) -> None:
        pages = pdf_pages()
        pages[1] = [c for c in pages[1] if c.text not in bank_pdf.HEADERS and c.text not in (R2[0], R1[0])]
        pages[1] += [cell(CENTRES[0], 600, "2026.03.02")]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")

    def test_a_memo_that_looks_like_a_date_is_a_memo(self) -> None:
        for memo in ("2026.03.02 회비", "2026.03.0214:22:10", "14:22:10"):
            with self.subTest(memo=memo):
                rows = parse_pages(pdf_pages((R5, R4, R3, R2, (*R1[:6], memo))))
                self.assertEqual((len(rows), rows[0].remit_memo), (5, memo))

    def test_time_going_backwards_with_balances_that_chain(self) -> None:
        early = ("2026.03.0108:00:00", *R3[1:])  # chains after R2 but is dated before it
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages((R5, R4, early, R2, R1)))
        self.assertEqual((cm.exception.code, cm.exception.line), ("chain", 3))

    def test_chain_line_of_a_statement_printed_oldest_first(self) -> None:
        bad = (*R3[:5], R3[5] + 1, R3[6])
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages((R1, R2, bad, R4, R5)))
        self.assertEqual((cm.exception.code, cm.exception.line), ("chain", 3))

    def test_a_page_with_more_dates_than_the_row_limit_is_refused_early(self) -> None:
        pages = pdf_pages()
        pages[0] += [cell(CENTRES[0], 300.0 - i * 0.01, "2026.03.0410:00:00") for i in range(bank_pdf.MAX_ROWS + 1)]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "too_many_rows")

    def test_the_newest_or_oldest_row_with_an_unreadable_date_is_not_dropped(self) -> None:
        for page, rowdata in ((0, R5), (1, R1)):  # the first row and the last row of the statement: the chain survives
            with self.subTest(row=rowdata[0]):
                pages = pdf_pages()
                pages[page] = [c for c in pages[page] if c.text != rowdata[0]]
                with self.assertRaises(BankPdfError) as cm:
                    parse_pages(pages)
                self.assertEqual(cm.exception.code, "layout")

    def test_a_page_whose_dates_are_all_unreadable(self) -> None:
        pages = pdf_pages()
        pages[1] = [c for c in pages[1] if not c.text.startswith("2026.")]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")

    def test_a_leading_space_glyph(self) -> None:
        g = [(" ", 100, 500, 105, 508), ("9", 105, 500, 110, 508)]
        self.assertEqual([c.text for c in bank_pdf._cells_of_page(FakeTextPage(g))], ["9"])

    def test_a_date_with_a_space_before_the_time_is_read(self) -> None:
        r1 = ("2026.03.02 09:00:00", *R1[1:])
        self.assertEqual(parse_pages(pdf_pages((R5, R4, R3, R2, r1)))[0].occurred_at, "2026-03-02 09:00:00")

    def test_a_statement_printed_oldest_first_is_accepted(self) -> None:
        self.assertEqual(parse_pages(pdf_pages((R1, R2, R3, R4, R5))), parse_pages(pdf_pages()))

    def test_chain_break_names_the_pdf_line(self) -> None:
        bad = (*R3[:5], R3[5] + 1, R3[6])
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages((R5, R4, bad, R2, R1)))
        self.assertEqual((cm.exception.code, cm.exception.line), ("chain", 3))

    def test_chain_break_line_counts_from_the_top_of_the_pdf(self) -> None:
        bad = (*R2[:5], R2[5] + 1, R2[6])
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages((R5, R4, R3, bad, R1)))
        self.assertEqual((cm.exception.code, cm.exception.line), ("chain", 4))

    def test_a_row_lost_to_a_split_date_is_refused(self) -> None:
        pages = pdf_pages()
        lost = [c for c in pages[0] if c.text == R4[0]][0]  # R4's date cell becomes two cells
        pages[0].remove(lost)
        pages[0] += [cell(CENTRES[0], lost.mid_y + 3, "2026.03.04"), cell(CENTRES[0], lost.mid_y - 3, "12:30:00")]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")  # it has no anchor and would vanish

    def test_the_oldest_row_with_a_split_date_is_not_dropped_silently(self) -> None:
        pages = pdf_pages()
        lost = [c for c in pages[1] if c.text == R1[0]][0]  # the last row: the rest still chains
        pages[1].remove(lost)
        pages[1] += [cell(CENTRES[0], lost.mid_y + 3, "2026.03.02"), cell(CENTRES[0], lost.mid_y - 3, "09:00:00")]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")

    def test_extra_text_in_the_date_column_of_a_row(self) -> None:
        pages = pdf_pages()
        anchor = [c for c in pages[0] if c.text == R4[0]][0]
        pages[0].append(cell(CENTRES[0], anchor.mid_y - 6.8, "가나"))
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual((cm.exception.code, cm.exception.line), ("layout", 2))

    def test_amount_that_is_not_a_number_or_both_sides_filled(self) -> None:
        for bad in ((*R2[:3], 5500, 100, R2[5], R2[6]), (*R2[:3], 0, 0, R2[5], R2[6])):
            with self.subTest(bad=bad), self.assertRaises(BankPdfError) as cm:
                parse_pages(pdf_pages((R5, R4, R3, bad, R1)))
            self.assertEqual((cm.exception.code, cm.exception.line), ("row", 4))
        pages = pdf_pages()
        victim = [c for c in pages[1] if c.text == "5,500"][0]
        pages[1][pages[1].index(victim)] = cell(CENTRES[3], victim.mid_y, "5.500원")
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual((cm.exception.code, cm.exception.line), ("row", 4))

    def test_impossible_date(self) -> None:
        bad = ("2026.13.0209:00:00", *R1[1:])
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages((R5, R4, R3, R2, bad)))
        self.assertEqual((cm.exception.code, cm.exception.line), ("row", 5))

    def test_a_page_with_rows_but_no_header(self) -> None:
        pages = pdf_pages()
        pages[1] = [c for c in pages[1] if c.text not in bank_pdf.HEADERS]
        with self.assertRaises(BankPdfError) as cm:
            parse_pages(pages)
        self.assertEqual(cm.exception.code, "layout")

    def test_no_rows(self) -> None:
        with self.assertRaises(BankPdfError) as cm:
            parse_pages([header(615.8) + footer(), []])
        self.assertEqual(cm.exception.code, "no_rows")

    def test_row_limit(self) -> None:
        with mock.patch.object(bank_pdf, "MAX_ROWS", 4), self.assertRaises(BankPdfError) as cm:
            parse_pages(pdf_pages())
        self.assertEqual(cm.exception.code, "too_many_rows")


class FakeTextPage:
    """Glyphs as (char, left, bottom, right, top)."""

    def __init__(self, glyphs) -> None:
        self.g = glyphs

    def count_chars(self) -> int:
        return len(self.g)

    def get_text_range(self, i: int, _n: int) -> str:
        return self.g[i][0]

    def get_charbox(self, i: int):
        return self.g[i][1:]


class CellsOfPage(unittest.TestCase):
    def test_gap_line_break_and_low_punctuation(self) -> None:
        def word(text, x, y):
            return [(ch, x + 5 * i, y, x + 5 * i + 5, y + 8) for i, ch in enumerate(text)]

        g = word("3", 100, 500)
        g += [(",", 105, 498, 107, 502)]  # a comma sits low in its box but stays on the line
        g += word("000", 107, 500)
        g += word("9", 160, 500)  # a column gap: a new cell
        g += [("\r", 0, 0, 0, 0), ("\n", 0, 0, 0, 0)] + word("가", 100, 480)
        cells = bank_pdf._cells_of_page(FakeTextPage(g))
        self.assertEqual([c.text for c in cells], ["3,000", "9", "가"])


class BlankGlyphs(unittest.TestCase):
    """pdfium reports a space it did not draw with an empty box (0, 0, 0, 0)."""

    @staticmethod
    def cells(glyphs):
        return [(c.text, c.left, c.right) for c in bank_pdf._cells_of_page(FakeTextPage(glyphs))]

    @staticmethod
    def word(text, x, y=100):
        return [(ch, x + 5 * i, y, x + 5 * i + 5, y + 8) for i, ch in enumerate(text)]

    def test_empty_box_blank_joins_the_cell_without_moving_its_edges(self) -> None:
        g = self.word("AB", 10) + [(" ", 0, 0, 0, 0)] + self.word("CD", 20)
        self.assertEqual(self.cells(g), [("AB CD", 10, 30)])

    def test_two_empty_box_blanks_still_end_the_cell(self) -> None:
        g = self.word("AB", 10) + [(" ", 0, 0, 0, 0)] * 2 + self.word("CD", 25)
        self.assertEqual([t for t, *_ in self.cells(g)], ["AB", "CD"])

    def test_blank_with_a_real_box_behaves_as_before(self) -> None:
        g = self.word("AB", 10) + [(" ", 20, 100, 25, 108)] + self.word("CD", 25)
        self.assertEqual(self.cells(g), [("AB CD", 10, 35)])

    def test_a_trailing_empty_box_blank_is_not_left_in_the_cell_text(self) -> None:
        for after in (self.word("9", 160), [("\n", 0, 0, 0, 0)] + self.word("9", 10, 80)):
            g = self.word("3", 100) + [(",", 105, 98, 107, 102)] + self.word("000", 107) + [(" ", 0, 0, 0, 0)] + after
            self.assertEqual([t for t, *_ in self.cells(g)], ["3,000", "9"])

    def test_a_leading_empty_box_blank_does_not_start_a_cell(self) -> None:
        self.assertEqual(self.cells([(" ", 0, 0, 0, 0)] + self.word("A", 10)), [("A", 10, 15)])


class HeaderRow(unittest.TestCase):
    def test_a_memo_reading_like_a_header_name_does_not_hide_the_real_header(self) -> None:
        memo = cell(CENTRES[6], 590.0, "거래일시")  # a data cell below the header
        found = bank_pdf._header_centres(header(615.8) + [memo])
        assert found is not None
        self.assertEqual(found[0], CENTRES)

    def test_only_a_row_holding_all_eight_names_is_the_header(self) -> None:
        stray = [cell(CENTRES[0], 700.0, "거래일시"), cell(CENTRES[1], 700.0, "적요")]  # above, but not a header row
        found = bank_pdf._header_centres(stray + header(615.8))
        assert found is not None
        self.assertAlmostEqual(found[1], 615.8 - 4.5)

    def test_the_topmost_full_row_wins_and_a_page_without_one_has_no_header(self) -> None:
        upper, lower = header(700.0), header(500.0)
        found = bank_pdf._header_centres(lower + upper)
        assert found is not None
        self.assertAlmostEqual(found[1], 700.0 - 4.5)
        self.assertIsNone(bank_pdf._header_centres(header(615.8)[:7]))

    def test_the_memo_does_not_break_a_whole_statement(self) -> None:
        pages = pdf_pages()
        pages[0] = pages[0] + [cell(CENTRES[6], 400.0, "거래일시")]
        self.assertEqual(len(parse_pages(pages)), len(parse_pages(pdf_pages())))


class ReadCells(unittest.TestCase):
    def raises(self, doc, password=None) -> str:
        with mock.patch.object(bank_pdf.pdfium, "PdfDocument", doc), self.assertRaises(BankPdfError) as cm:
            bank_pdf.read_cells(b"%PDF", password)
        return cm.exception.code

    def test_encrypted_file_asks_for_a_password_then_refuses_a_wrong_one(self) -> None:
        err = bank_pdf.pdfium.PdfiumError("password", bank_pdf.pdfium_c.FPDF_ERR_PASSWORD)
        self.assertEqual(self.raises(mock.Mock(side_effect=err)), "password_required")
        self.assertEqual(self.raises(mock.Mock(side_effect=err), "wrong"), "password_wrong")

    def test_other_failures_are_unreadable_without_details(self) -> None:
        for exc in (bank_pdf.pdfium.PdfiumError("format", 3), RuntimeError("secret detail")):
            self.assertEqual(self.raises(mock.Mock(side_effect=exc)), "unreadable")

    def test_a_glyph_bomb_is_refused_before_it_is_read(self) -> None:
        doc = mock.MagicMock()
        doc.__len__.return_value = 2
        doc.__getitem__.return_value.get_textpage.return_value.count_chars.return_value = bank_pdf.MAX_CHARS // 2 + 1
        with mock.patch.object(bank_pdf, "_cells_of_page", return_value=[]) as cells:
            self.assertEqual(self.raises(mock.Mock(return_value=doc)), "too_large")
        self.assertEqual(cells.call_count, 1)  # the second page was counted, not read
        doc.close.assert_called_once()

    def test_page_limit(self) -> None:
        doc = mock.MagicMock()
        doc.__len__.return_value = bank_pdf.MAX_PAGES + 1
        self.assertEqual(self.raises(mock.Mock(return_value=doc)), "too_many_pages")
        doc.close.assert_called_once()


class Endpoint(unittest.TestCase):
    def setUp(self) -> None:
        app = FastAPI()
        app.include_router(bank.router)
        app.state.ocr_lock = asyncio.Lock()
        app.state.settings = ApiSettings("http://supabase.test", "pk", rate_limit_enabled=False)
        app.dependency_overrides[get_current_user] = app.dependency_overrides[require_active_officer] = lambda: CurrentUser("u", "t")
        self.client = TestClient(app)

    def post(self, data: bytes, **form):
        return self.client.post("/api/v1/bank/parse-kb-pdf", files={"file": ("x.pdf", data, "application/pdf")}, data=form)

    def test_the_statement_stays_in_memory(self) -> None:
        self.assertGreater(bank._MemoryForm.spool_max_size, bank.MAX_UPLOAD_BYTES + bank._FORM_OVERHEAD)
        seen = []

        def fake(data, _password):
            seen.append(len(data))
            return []

        big = b"%PDF-1.7 " + b"x" * (2 * 1024 * 1024)  # over starlette's 1 MB default spool size
        with mock.patch.object(bank, "parse_kb_pdf", side_effect=fake), \
             mock.patch("tempfile.SpooledTemporaryFile.rollover", side_effect=AssertionError("spilled to disk")):
            self.assertEqual(self.post(big).status_code, 200)
        self.assertEqual(seen, [len(big)])

    def test_the_body_is_cut_off_at_the_limit_whatever_content_length_said(self) -> None:
        async def body():
            yield b"--b\r\n"  # the start of a multipart body, exactly at the limit
            yield b"x" * 4

        async def drain(stream):
            return [c async for c in stream]

        with mock.patch.object(bank, "MAX_UPLOAD_BYTES", 5), mock.patch.object(bank, "_FORM_OVERHEAD", 0):
            with self.assertRaises(HTTPException) as cm:
                asyncio.run(drain(bank._bounded(body())))
            self.assertEqual(cm.exception.status_code, 413)
            parser = bank._MemoryForm(Headers({"content-type": "multipart/form-data; boundary=b"}), bank._bounded(body()))
            with self.assertRaises(HTTPException) as cm:  # the parser passes it on instead of calling it a bad request
                asyncio.run(parser.parse())
            self.assertEqual(cm.exception.status_code, 413)
        self.assertEqual(bank._MemoryForm.max_file_size, bank._MemoryForm.spool_max_size)

    def test_the_form_is_read_through_the_byte_counter(self) -> None:
        with mock.patch.object(bank, "parse_kb_pdf", return_value=[]), \
             mock.patch.object(bank, "_bounded", wraps=bank._bounded) as bounded:
            self.assertEqual(self.post(b"%PDF-1.7 x").status_code, 200)
        bounded.assert_called_once()

    def test_a_body_without_a_file(self) -> None:
        r = self.client.post("/api/v1/bank/parse-kb-pdf", data={"password": "x"})
        self.assertEqual((r.status_code, r.json()["detail"]["code"]), (400, "bad_request"))

    def test_rows_and_no_store(self) -> None:
        rows = [expected(R1), expected(R2)]
        with mock.patch.object(bank, "parse_kb_pdf", return_value=rows) as m:
            r = self.post(b"%PDF-1.7 x", password="pw")
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.headers["cache-control"], "no-store")
        self.assertEqual(r.json()["rows"][0], {"occurred_at": "2026-03-02 09:00:00", "type_label": "전자금융",
                                               "counterparty": "가나다", "remit_memo": "김가나2021000001",
                                               "out_amount": 0, "in_amount": 300000, "balance": 1300000})
        self.assertEqual(m.call_args.args, (b"%PDF-1.7 x", "pw"))

    def test_errors_carry_a_code_and_a_line_only(self) -> None:
        with mock.patch.object(bank, "parse_kb_pdf", side_effect=BankPdfError("chain", 7)):
            r = self.post(b"%PDF-1.7 x")
        self.assertEqual((r.status_code, r.json()), (400, {"detail": {"code": "chain", "line": 7}}))
        with mock.patch.object(bank, "parse_kb_pdf", side_effect=BankPdfError("password_required")):
            self.assertEqual(self.post(b"%PDF-1.7 x").json()["detail"]["code"], "password_required")

    def test_not_a_pdf_and_too_big(self) -> None:
        self.assertEqual(self.post(b"hello").json()["detail"]["code"], "not_pdf")
        with mock.patch.object(bank, "MAX_UPLOAD_BYTES", 5), mock.patch.object(bank, "_FORM_OVERHEAD", 0), \
             mock.patch.object(bank._MemoryForm, "parse", side_effect=AssertionError("buffered")):
            self.assertEqual(self.post(b"%PDF-1.7 big").status_code, 413)  # refused from Content-Length alone
        with mock.patch.object(bank, "MAX_UPLOAD_BYTES", 5):
            self.assertEqual(self.post(b"%PDF-1.7 big").status_code, 413)  # and again once read

    def test_parsing_waits_for_the_ocr_lock(self) -> None:
        held = []

        def fake(_data, _password):
            held.append(self.client.app.state.ocr_lock.locked())  # type: ignore[attr-defined]
            return []

        with mock.patch.object(bank, "parse_kb_pdf", side_effect=fake):
            self.post(b"%PDF-1.7 x")
        self.assertEqual(held, [True])

    def test_requires_a_login(self) -> None:
        app = FastAPI()
        app.include_router(bank.router)
        app.state.ocr_lock = asyncio.Lock()
        app.state.settings = SimpleNamespace(supabase_url="http://x", publishable_key="k")
        r = TestClient(app).post("/api/v1/bank/parse-kb-pdf", files={"file": ("x.pdf", b"%PDF", "application/pdf")})
        self.assertEqual(r.status_code, 401)


if __name__ == "__main__":
    unittest.main()
