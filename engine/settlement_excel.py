"""Excel renderer of a SettlementReport. It formats and nothing else: no rules, no I/O (a form for the school would be
another renderer over the same report)."""

from __future__ import annotations

from datetime import date, datetime
from io import BytesIO
from typing import Any

import xlsxwriter

from .settlement_export import (
    ENTRY_TYPE_LABELS,
    KIND_LABELS,
    PAY_STATE_LABELS,
    STUDENT_STATUS_LABELS,
    SettlementReport,
)

SUMMARY, AGGREGATE, LEDGER, FEES, REFUNDS = "결산요약", "항목·행사별집계", "거래내역", "납부·환불현황", "환불상세"
_STATE_COLOR = {"paid": "#E2F0D9", "unpaid": "#FFF2CC", "partial": "#FFF2CC", "over": "#DDEBF7", "no_fee": "#EDEDED"}
_REFUNDED_COLOR = "#E4DFEC"


class _Sheet:
    """A worksheet that writes text as text only (write_string): no formula, link or number conversion of data."""

    def __init__(self, book: xlsxwriter.Workbook, name: str, widths: list[int]) -> None:
        self.ws = book.add_worksheet(name)
        for i, w in enumerate(widths):
            self.ws.set_column(i, i, w)
        self.ws.set_landscape()
        self.ws.fit_to_pages(1, 0)
        self.ws.set_paper(9)
        self.row = 0

    def text(self, r: int, c: int, value: str, fmt: Any = None) -> None:
        self.ws.write_string(r, c, value, fmt)

    def number(self, r: int, c: int, value: float | int | None, fmt: Any) -> None:
        if value is None:
            self.ws.write_blank(r, c, None, fmt)
        else:
            self.ws.write_number(r, c, value, fmt)

    def day(self, r: int, c: int, value: date, fmt: Any) -> None:
        self.ws.write_datetime(r, c, datetime.combine(value, datetime.min.time()), fmt)


def render_settlement_excel(report: SettlementReport) -> bytes:
    buf = BytesIO()
    # Text is data: "=SUM(A1)" must stay text and "http://…" must not become a link
    book = xlsxwriter.Workbook(buf, {"in_memory": True, "strings_to_formulas": False, "strings_to_urls": False, "strings_to_numbers": False})
    f = _formats(book)
    _summary(book, report, f)
    _aggregate(book, report, f)
    _ledger(book, report, f)
    if report.internal:
        _fees(book, report, f)
        _refunds(book, report, f)
    book.close()
    return buf.getvalue()


def _formats(book: xlsxwriter.Workbook) -> dict[str, Any]:
    f = book.add_format
    base = {"border": 1, "valign": "vcenter"}
    colors = {k: f({**base, "bg_color": v}) for k, v in {**_STATE_COLOR, "refunded": _REFUNDED_COLOR}.items()}
    return {
        "title": f({"bold": True, "font_size": 14}),
        "head": f({**base, "bold": True, "bg_color": "#EEF2F7", "align": "center", "text_wrap": True}),
        "label": f({**base, "bold": True, "bg_color": "#F7F7F7"}),
        "text": f({**base, "text_wrap": True}),
        "money": f({**base, "num_format": "#,##0"}),
        "pct": f({**base, "num_format": "0.0%"}),
        "int": f({**base, "num_format": "#,##0"}),
        "date": f({**base, "num_format": "yyyy-mm-dd", "align": "center"}),
        "note": f({"italic": True, "font_color": "#666666"}),
        "section": f({"bold": True, "font_size": 12}),
        "row": {k: v for k, v in colors.items()},
        # a coloured row needs its own money / pct / int / text variants
        "state_text": {k: f({**base, "bg_color": c, "text_wrap": True}) for k, c in {**_STATE_COLOR, "refunded": _REFUNDED_COLOR}.items()},
        "state_money": {k: f({**base, "bg_color": c, "num_format": "#,##0"}) for k, c in {**_STATE_COLOR, "refunded": _REFUNDED_COLOR}.items()},
    }


def _header(s: _Sheet, f: dict[str, Any], r: int, names: list[str]) -> None:
    for c, n in enumerate(names):
        s.text(r, c, n, f["head"])


def _summary(book: xlsxwriter.Workbook, rep: SettlementReport, f: dict[str, Any]) -> None:
    s = _Sheet(book, SUMMARY, [22, 18, 16, 16, 16, 16, 16, 16, 16, 18])
    s.text(0, 0, "학생회 결산 보고서", f["title"])
    facts = [
        ("조직", rep.org_name),
        ("회계연도", f"{rep.year}년도"),
        ("집행부", rep.cabinet_name),
        ("결산 기간", f"{rep.date_from:%Y-%m-%d} ~ {rep.date_to:%Y-%m-%d}"),
        ("출력 용도", "내부용(인수인계)" if rep.internal else "공개용"),
    ]
    r = 2
    for k, v in facts:
        s.text(r, 0, k, f["label"])
        s.text(r, 1, v, f["text"])
        r += 1
    r += 1
    for k, v in [("기초 잔액", rep.opening_balance), ("기간 수입", rep.period_income), ("기간 지출", rep.period_expense), ("기말 잔액", rep.closing_balance)]:
        s.text(r, 0, k, f["label"])
        s.number(r, 1, v, f["money"])
        r += 1
    if rep.internal:
        r += 1
        s.text(r, 0, "학번별 납부·환불 현황", f["section"])
        s.text(r + 1, 0, "금액은 학적과 무관한 전체 합계, 미수금·완납률은 재학·휴학 학생만 계산합니다.", f["note"])
        s.text(r + 2, 0, "납부·환불 현황은 결산 기간이 아니라 출력 시점까지 승인된 입금·환불 기준입니다(위 잔액은 결산 기간 끝까지).", f["note"])
        r += 3
        names = ["학번(입학년도)", "기준 회비", "대상 인원", "완납 인원", "완납률", "총 입금액", "총 환불액", "순수납액", "미수금", "상태 확인 필요 인원·미수금"]
        _header(s, f, r, names)
        r += 1
        for c in rep.cohort_summary:
            s.text(r, 0, f"{c.cohort}", f["text"])
            s.number(r, 1, c.due, f["money"])
            s.number(r, 2, c.target, f["int"])
            s.number(r, 3, c.paid_up, f["int"])
            s.number(r, 4, c.paid_up_rate, f["pct"])
            s.number(r, 5, c.paid_gross, f["money"])
            s.number(r, 6, c.refunded, f["money"])
            s.number(r, 7, c.net_paid, f["money"])
            s.number(r, 8, c.outstanding, f["money"])
            s.text(r, 9, f"{c.unknown_count}명 · {c.unknown_outstanding:,}원" if c.unknown_count else "", f["text"])
            r += 1
        rows = rep.cohort_summary
        priced = [c for c in rows if c.due is not None]  # a cohort without a fee has no rate: it stays out of the total's rate
        target = sum(c.target for c in priced)
        s.text(r, 0, "합계", f["label"])
        s.number(r, 1, None, f["money"])
        s.number(r, 2, sum(c.target for c in rows), f["int"])
        s.number(r, 3, sum(c.paid_up for c in rows), f["int"])
        s.number(r, 4, sum(c.paid_up for c in priced) / target if target else None, f["pct"])
        for col, field in ((5, "paid_gross"), (6, "refunded"), (7, "net_paid"), (8, "outstanding")):
            s.number(r, col, sum(getattr(c, field) for c in rows), f["money"])
        unknown, owed = sum(c.unknown_count for c in rows), sum(c.unknown_outstanding for c in rows)
        s.text(r, 9, f"{unknown}명 · {owed:,}원" if unknown else "", f["text"])
    s.ws.freeze_panes(1, 0)


def _aggregate(book: xlsxwriter.Workbook, rep: SettlementReport, f: dict[str, Any]) -> None:
    s = _Sheet(book, AGGREGATE, [24, 10, 16, 16, 16])
    r = 0
    for kind in KIND_LABELS:
        s.text(r, 0, f"{KIND_LABELS[kind]} 항목별", f["section"])
        r += 1
        _header(s, f, r, ["항목", "건수", "합계", "비중"])
        r += 1
        rows = [c for c in rep.category_summary if c.kind == kind]
        for c in rows:
            s.text(r, 0, c.name, f["text"])
            s.number(r, 1, c.count, f["int"])
            s.number(r, 2, c.total, f["money"])
            s.number(r, 3, c.share, f["pct"])
            r += 1
        if not rows:
            s.text(r, 0, "해당 거래가 없습니다.", f["note"])
            r += 1
        r += 1
    s.text(r, 0, "행사별", f["section"])
    r += 1
    _header(s, f, r, ["행사", "건수", "수입", "지출", "순액"])
    r += 1
    for e in rep.event_summary:
        s.text(r, 0, e.name, f["text"])
        s.number(r, 1, e.count, f["int"])
        s.number(r, 2, e.income, f["money"])
        s.number(r, 3, e.expense, f["money"])
        s.number(r, 4, e.net, f["money"])
        r += 1
    if not rep.event_summary:
        s.text(r, 0, "행사에 연결된 거래가 없습니다.", f["note"])


def _ledger(book: xlsxwriter.Workbook, rep: SettlementReport, f: dict[str, Any]) -> None:
    widths = [12, 14, 16, 16, 20, 34, 14, 14, 16, 10] + ([30] if rep.internal else [])
    s = _Sheet(book, LEDGER, widths)
    names = ["날짜", "구분", "항목", "행사", "거래처", "적요", "수입", "지출", "잔액", "증빙(기본)"] + (["메모"] if rep.internal else [])
    _header(s, f, 0, names)
    s.ws.freeze_panes(1, 0)
    for i, t in enumerate(rep.transactions, start=1):
        s.day(i, 0, t.occurred_on, f["date"])
        s.text(i, 1, KIND_LABELS[t.kind] + (" (전년도 정정)" if t.prior_year_correction else ""), f["text"])
        s.text(i, 2, t.category, f["text"])
        s.text(i, 3, t.event, f["text"])
        s.text(i, 4, t.counterparty, f["text"])
        s.text(i, 5, t.summary, f["text"])
        s.number(i, 6, t.income or None, f["money"])
        s.number(i, 7, t.expense or None, f["money"])
        s.number(i, 8, t.balance, f["money"])
        s.text(i, 9, "있음" if t.has_evidence else "없음", f["text"])
        if rep.internal:
            s.text(i, 10, t.memo or "", f["text"])
    s.ws.autofilter(0, 0, max(len(rep.transactions), 1), len(names) - 1)


def _fees(book: xlsxwriter.Workbook, rep: SettlementReport, f: dict[str, Any]) -> None:
    s = _Sheet(book, FEES, [14, 12, 8, 14, 10, 16, 14, 14, 14, 14, 14])
    names = ["학번", "이름", "입학구분", "학적", "기준연도", "기준회비", "입금액", "환불액", "순납부액", "미수금", "상태"]
    s.text(0, 0, "출력 시점까지 승인된 입금·환불 기준입니다(결산 기간으로 자르지 않습니다).", f["note"])
    _header(s, f, 1, names)
    s.ws.freeze_panes(2, 2)
    for i, st in enumerate(rep.student_rows, start=2):
        key = "refunded" if st.refunded > 0 else st.state
        text, money = f["state_text"][key], f["state_money"][key]
        s.text(i, 0, st.student_no, text)  # a student number may start with 0: text, never a number
        s.text(i, 1, st.name, text)
        s.text(i, 2, ENTRY_TYPE_LABELS.get(st.entry_type, st.entry_type), text)
        s.text(i, 3, STUDENT_STATUS_LABELS.get(st.status, st.status), text)
        s.text(i, 4, str(st.cohort), text)
        s.number(i, 5, st.due, money)
        s.number(i, 6, st.paid_gross, money)
        s.number(i, 7, st.refunded, money)
        s.number(i, 8, st.net_paid, money)
        s.number(i, 9, st.outstanding, money)
        s.text(i, 10, PAY_STATE_LABELS[st.state], text)
    s.ws.autofilter(1, 0, 1 + max(len(rep.student_rows), 1), len(names) - 1)


def _refunds(book: xlsxwriter.Workbook, rep: SettlementReport, f: dict[str, Any]) -> None:
    s = _Sheet(book, REFUNDS, [12, 14, 12, 14, 10, 10, 30, 14, 14, 30, 10])
    names = ["날짜", "학번", "이름", "사유", "등록 학기", "적용 요율", "공제 물품", "계산 금액", "실환불액", "조정 사유", "기간 내"]
    s.text(0, 0, "출력 시점까지 승인된 환불 전체입니다(결산 기간으로 자르지 않습니다). '기간 내' 열이 결산 기간에 든 건을 보여 줍니다.", f["note"])
    _header(s, f, 1, names)
    s.ws.freeze_panes(2, 0)
    for i, x in enumerate(rep.refund_rows, start=2):
        s.day(i, 0, x.occurred_on, f["date"])
        s.text(i, 1, x.student_no, f["text"])
        s.text(i, 2, x.name, f["text"])
        s.text(i, 3, x.reason, f["text"])
        s.number(i, 4, x.consumed_semesters, f["int"])
        s.number(i, 5, x.applied_rate, f["pct"])
        s.text(i, 6, x.items, f["text"])
        s.number(i, 7, x.calculated_amount, f["money"])
        s.number(i, 8, x.refunded_amount, f["money"])
        s.text(i, 9, x.adjustment_reason, f["text"])
        s.text(i, 10, "예" if x.in_period else "아니오", f["text"])
    s.ws.autofilter(1, 0, 1 + max(len(rep.refund_rows), 1), len(names) - 1)
