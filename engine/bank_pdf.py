"""KB 국민은행 거래내역 PDF → rows (oldest first), in memory only.

`read_cells` reads text cells with their boxes through pdfium; `parse_pages` is the pure part: per page it finds the
repeated header row (8 column names), takes every cell that is a full 거래일시 as a row anchor, gives each other cell
to the nearest anchor (a wrapped 보낸분/받는분 sits a few points above and below it) and to the column whose header
centre is nearest (the table is centre-aligned under its headers), then checks that the balances chain. The page number and the
"*" notes lie far below the last row, so no row reaches them (the page number's column, 거래점, is dropped anyway).

Nothing here logs, stores or returns the account number, 거래점, file name or any page text outside the rows. Errors
carry a code and a line number (in PDF order, newest first), never a value.
"""

from __future__ import annotations

import re
from bisect import bisect_left
from dataclasses import dataclass
from datetime import datetime

import pypdfium2 as pdfium
import pypdfium2.raw as pdfium_c

HEADERS = ("거래일시", "적요", "보낸분/받는분", "출금액", "입금액", "잔액", "송금메모", "거래점")
MAX_PAGES = 60
MAX_ROWS = 5000
MAX_CHARS = 1_000_000  # a full 5000-row statement is ~0.5M; the real 6-page one has ~10k
GAP_PT = 6.0  # a wider gap between glyphs starts a new cell (column gaps are 15 pt+; "." and "," sit ~3 pt away)
ROW_REACH_PT = 10.0  # a cell belongs to the anchor within this vertical distance (rows are ~22.7 pt apart)
HEADER_Y_TOL_PT = 3.0

_WHEN = re.compile(r"^(\d{4})\.(\d{2})\.(\d{2})\s*(\d{2}):(\d{2}):(\d{2})$")
_AMOUNT = re.compile(r"^[0-9]+(,[0-9]{3})*$")
_DATE_OR_TIME = re.compile(r"^(\d{4}\.\d{2}\.\d{2}|\d{2}:\d{2}:\d{2})")  # half of a 거래일시, or a whole one


class BankPdfError(Exception):
    """code: password_required, password_wrong, unreadable, too_many_pages, too_many_rows, layout, no_rows, row, chain."""

    def __init__(self, code: str, line: int | None = None) -> None:
        super().__init__(code if line is None else f"{code}:{line}")
        self.code = code
        self.line = line


@dataclass(frozen=True, slots=True)
class Cell:
    left: float
    bottom: float
    right: float
    top: float
    text: str

    @property
    def mid_x(self) -> float:
        return (self.left + self.right) / 2

    @property
    def mid_y(self) -> float:
        return (self.bottom + self.top) / 2


@dataclass(frozen=True, slots=True)
class BankRow:
    occurred_at: str  # "YYYY-MM-DD HH:MM:SS", Korean time as printed
    type_label: str
    counterparty: str
    remit_memo: str
    out_amount: int
    in_amount: int
    balance: int


def _cells_of_page(tp) -> list[Cell]:
    """Glyph boxes grouped into cells: a new cell at a line break, a wider gap or a change of line."""
    cells: list[list] = []
    prev_right: float | None = None
    blanks = 0
    for i in range(tp.count_chars()):
        ch = tp.get_text_range(i, 1)
        if ch in ("\r", "\n", ""):
            prev_right = None
            continue
        left, bottom, right, top = tp.get_charbox(i)
        if ch.isspace() and not (right > left or top > bottom):
            # A blank with an empty box (0, 0, 0, 0) says nothing about where it sits: it neither moves the cell's box
            # nor starts a new cell. It stays in the text of the cell it falls in; two blanks in a row still end it.
            blanks += 1
            if cells and prev_right is not None and blanks < 2:
                cells[-1][4] += ch
            else:
                prev_right = None
            continue
        mid = (bottom + top) / 2
        if ch.isspace():
            blanks += 1
        # Same line = the glyph's middle lies inside the cell's height (a "." or "," sits low in its own box)
        off_line = bool(cells) and not (cells[-1][1] - 1.0 <= mid <= cells[-1][3] + 1.0)
        new = not cells or prev_right is None or off_line or left - prev_right > GAP_PT or blanks >= 2
        if not ch.isspace():
            blanks = 0
        if new:
            if not ch.isspace():
                cells.append([left, bottom, right, top, ch])
        else:
            c = cells[-1]
            c[0], c[1], c[2], c[3] = min(c[0], left), min(c[1], bottom), max(c[2], right), max(c[3], top)
            c[4] += ch
        prev_right = right
    return [Cell(c[0], c[1], c[2], c[3], c[4].strip()) for c in cells if c[4].strip()]


def read_cells(data: bytes, password: str | None = None) -> list[list[Cell]]:
    """Text cells of every page. password_required / password_wrong for an encrypted file."""
    try:
        doc = pdfium.PdfDocument(data, password=password or None)
    except pdfium.PdfiumError as e:
        if getattr(e, "err_code", None) == pdfium_c.FPDF_ERR_PASSWORD:
            raise BankPdfError("password_wrong" if password else "password_required") from None
        raise BankPdfError("unreadable") from None
    except Exception:
        raise BankPdfError("unreadable") from None
    try:
        if len(doc) > MAX_PAGES:
            raise BankPdfError("too_many_pages")
        pages = []
        chars = 0
        for i in range(len(doc)):
            page = doc[i]
            try:
                tp = page.get_textpage()
                try:
                    chars += tp.count_chars()
                    if chars > MAX_CHARS:  # before the per-glyph work, which runs while the caller holds ocr_lock
                        raise BankPdfError("too_large")
                    pages.append(_cells_of_page(tp))
                finally:
                    tp.close()
            finally:
                page.close()
        return pages
    except BankPdfError:
        raise
    except Exception:
        raise BankPdfError("unreadable") from None
    finally:
        doc.close()


def _header_centres(cells: list[Cell]) -> tuple[list[float], float] | None:
    """(centre x of the 8 columns in order, bottom of the header row), or None when this page has no header.

    The header is the topmost row in which all 8 names sit on one line: a 송금메모 or 보낸분 that happens to read
    "거래일시" is a cell like any other and must not be taken for it."""
    named = {n: [c for c in cells if c.text.replace(" ", "") == n] for n in HEADERS}
    for first in sorted(named[HEADERS[0]], key=lambda c: -c.mid_y):
        picked = []
        for n in HEADERS:
            near = [c for c in named[n] if abs(c.mid_y - first.mid_y) <= HEADER_Y_TOL_PT]
            if len(near) != 1:
                break
            picked.append(near[0])
        else:
            return [c.mid_x for c in picked], min(c.bottom for c in picked)
    return None


def _amount(text: str) -> int | None:
    t = text.replace(" ", "")
    return int(t.replace(",", "")) if _AMOUNT.match(t) else None


def _page_rows(cells: list[Cell], first_line: int) -> list[BankRow]:
    header = _header_centres(cells)
    if header is None:
        # a page of rows always repeats the header; dates on a page without one mean the layout changed
        if any(_DATE_OR_TIME.match(c.text) for c in cells):
            raise BankPdfError("layout")
        return []
    centres, header_bottom = header

    def column(c: Cell) -> int:
        return min(range(len(HEADERS)), key=lambda j: abs(centres[j] - c.mid_x))

    below = [c for c in cells if c.mid_y < header_bottom]
    dates = [c for c in below if column(c) == 0 and _DATE_OR_TIME.match(c.text)]
    # A row whose date and time came apart has no anchor and would vanish, and the balances might still chain
    if any(not _WHEN.match(c.text) for c in dates):
        raise BankPdfError("layout")
    anchors = sorted(dates, key=lambda c: -c.mid_y)
    if len(anchors) > MAX_ROWS:  # before the per-cell work, which a page crafted with thousands of dates would inflate
        raise BankPdfError("too_many_rows")
    tops = [-a.mid_y for a in anchors]  # ascending, for bisect
    columns: list[list[list[Cell]]] = [[[] for _ in HEADERS] for _ in anchors]
    for c in below:
        k = None
        if anchors:
            i = bisect_left(tops, -c.mid_y)  # the nearest anchor is just above or just below; a tie goes to the upper one
            k = min(range(max(i - 1, 0), min(i + 1, len(anchors))), key=lambda j: abs(anchors[j].mid_y - c.mid_y))
        if k is not None and abs(anchors[k].mid_y - c.mid_y) <= ROW_REACH_PT:
            columns[k][column(c)].append(c)
        elif _amount(c.text) is not None:
            # An amount no date claims is a row whose date is unreadable. The first or last row of the statement can
            # go missing without breaking the balance chain, so refuse it here. Footer text is never a bare amount.
            raise BankPdfError("layout")
    rows = []
    for k, cols in enumerate(columns):
        line = first_line + k
        text = [" ".join(c.text for c in sorted(cs, key=lambda c: (-c.mid_y, c.left))) for cs in cols]
        if len(cols[0]) != 1:  # something else in the 거래일시 column (a date and a time in two cells, say)
            raise BankPdfError("layout", line)
        m = _WHEN.match(text[0])
        assert m
        try:
            y, mo, d, h, mi, sec = (int(g) for g in m.groups())
            when = datetime(y, mo, d, h, mi, sec).strftime("%Y-%m-%d %H:%M:%S")
        except ValueError:
            raise BankPdfError("row", line) from None
        out, inn, bal = _amount(text[3]), _amount(text[4]), _amount(text[5])
        if out is None or inn is None or bal is None or (out > 0) == (inn > 0):
            raise BankPdfError("row", line)
        memo = text[6].strip()
        rows.append(BankRow(when, text[1], text[2], "" if memo == "-" else memo, out, inn, bal))
    return rows


def parse_pages(pages: list[list[Cell]]) -> list[BankRow]:
    """Rows of a statement, oldest first, with the balance chain checked."""
    rows: list[BankRow] = []
    for cells in pages:
        rows += _page_rows(cells, len(rows) + 1)
        if len(rows) > MAX_ROWS:
            raise BankPdfError("too_many_rows")
    if not rows:
        raise BankPdfError("no_rows")
    # KB prints the newest first. shortcut: rows of one second are assumed to be printed in strict reverse order;
    # if a statement breaks that, the chain check below refuses it instead of guessing.
    newest_first = rows[0].occurred_at >= rows[-1].occurred_at
    ordered = rows[::-1] if newest_first else rows
    for i in range(1, len(ordered)):
        prev, cur = ordered[i - 1], ordered[i]
        if prev.balance - cur.out_amount + cur.in_amount != cur.balance or cur.occurred_at < prev.occurred_at:
            raise BankPdfError("chain", len(rows) - i if newest_first else i + 1)
    return ordered


def parse_kb_pdf(data: bytes, password: str | None = None) -> list[BankRow]:
    return parse_pages(read_cells(data, password))
