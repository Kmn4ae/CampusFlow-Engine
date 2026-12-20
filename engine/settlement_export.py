"""Settlement report for any period of one fiscal year: pure aggregation, no I/O, no rendering.

`build_settlement_report` turns rows read with the caller's JWT into a `SettlementReport`; renderers (the Excel one in
settlement_excel.py, a school form later) only format it. The rules for fees and refunds are src/lib/fees.ts of the web
app, ported line by line (tests/test_settlement_export.py holds its cases as vectors).

Privacy: a "public" report never carries a student, a payment, a refund or a memo, even if the rows were passed in;
income rows lose their counterparty (a donor's name can be there). An "internal" report may carry all of them.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date
from typing import Any, Literal

Mode = Literal["public", "internal"]

STUDENT_STATUS_LABELS = {
    "enrolled": "재학",
    "leave": "휴학",
    "graduated": "졸업",
    "withdrawn": "제적·자퇴",
    "transferred_out": "전출·전과",
    "unknown": "상태 확인 필요",
}
PAY_STATE_LABELS = {"no_fee": "회비 기준 없음", "unpaid": "미납", "partial": "부분 납부", "paid": "완납", "over": "초과 납부"}
ENTRY_TYPE_LABELS = {"regular": "일반", "transfer": "편입"}
REFUND_REASON_LABELS = {"withdrawn": "자퇴", "transferred_out": "전출·전과", "admission_canceled": "입학 취소", "overpayment": "오입금"}
KIND_LABELS = {"income": "수입", "expense": "지출"}
_OWES = ("enrolled", "leave")  # the students who owe the fee (fees.ts OWES)


@dataclass(frozen=True)
class TxRow:
    id: int
    occurred_on: date
    kind: str  # income | expense
    prior_year_correction: bool
    category: str
    event: str
    counterparty: str  # '' for income rows of a public report
    summary: str
    income: int
    expense: int
    balance: int  # running balance after this row
    has_evidence: bool  # the transaction's own file only: extra documents are readable by roster readers alone
    memo: str | None  # None in a public report


@dataclass(frozen=True)
class CategorySum:
    kind: str
    name: str
    count: int
    total: int
    share: float  # of the period's total of that kind, 0..1


@dataclass(frozen=True)
class EventSum:
    name: str
    income: int
    expense: int
    net: int
    count: int


@dataclass(frozen=True)
class StudentRow:
    student_no: str
    name: str
    entry_type: str
    status: str
    cohort: int
    due: int | None
    paid_gross: int
    refunded: int
    net_paid: int
    outstanding: int | None
    state: str


@dataclass(frozen=True)
class CohortRow:
    cohort: int
    due: int | None
    target: int  # 재학·휴학
    paid_up: int  # of the target: 완납 or 초과
    paid_up_rate: float | None  # None while the cohort has no fee
    paid_gross: int  # money columns cover every student, whatever the status
    refunded: int
    net_paid: int
    outstanding: int  # 재학·휴학 only
    unknown_count: int
    unknown_outstanding: int


@dataclass(frozen=True)
class RefundRow:
    occurred_on: date
    student_no: str
    name: str
    reason: str
    consumed_semesters: int
    applied_rate: float
    items: str
    calculated_amount: int
    refunded_amount: int  # the transaction's amount
    adjustment_reason: str
    in_period: bool


@dataclass(frozen=True)
class RosterInput:
    """Rows the internal report needs; the API reads them only for a caller who can read the roster."""

    students: list[dict[str, Any]]
    cohort_fees: list[dict[str, Any]]
    payments: list[dict[str, Any]]  # student_payments
    fee_entries: list[dict[str, Any]]  # approved 학생회비 deposits of every year: {id}
    refunds: list[dict[str, Any]]  # student_refunds
    refund_entries: list[dict[str, Any]]  # approved 환불 expenses of every year: {id, amount, occurred_on}


@dataclass(frozen=True)
class SettlementReport:
    mode: Mode
    org_name: str
    year: int
    cabinet_name: str
    date_from: date
    date_to: date
    opening_balance: int
    period_income: int
    period_expense: int
    closing_balance: int
    transactions: list[TxRow]
    category_summary: list[CategorySum]
    event_summary: list[EventSum]
    # internal only (empty in a public report)
    student_rows: list[StudentRow] = field(default_factory=list)
    cohort_summary: list[CohortRow] = field(default_factory=list)
    refund_rows: list[RefundRow] = field(default_factory=list)

    @property
    def internal(self) -> bool:
        return self.mode == "internal"


def _d(v: date | str) -> date:
    return v if isinstance(v, date) else date.fromisoformat(v[:10])


def build_settlement_report(
    *,
    org_name: str,
    year: dict[str, Any],
    date_from: date,
    date_to: date,
    mode: Mode,
    categories: list[dict[str, Any]],
    events: list[dict[str, Any]],
    entries: list[dict[str, Any]],
    roster: RosterInput | None = None,
) -> SettlementReport:
    """year: {year, cabinet_name, starts_on, ends_on}. entries: the year's ledger_entries (approved records only).

    A row dated before the year starts (전년도 정정) counts as of the first day of the year, like the web's monthly():
    one date for both the opening balance and the period, so a correction is counted exactly once.
    """
    starts_on, ends_on = _d(year["starts_on"]), _d(year["ends_on"])
    if date_from > date_to:
        raise ValueError("date_from is after date_to")
    if date_from < starts_on or date_to > ends_on:
        raise ValueError("the period is outside the fiscal year")
    internal = mode == "internal"
    cat_name = {c["id"]: c["name"] for c in categories}
    # Money of students (fees, refunds, event fees): the DB does not stop an officer from typing a name into the
    # counterparty or the summary, so a public report shows the category instead of what was typed
    student_money = {c["id"] for c in categories if c.get("student_fee") or c.get("student_refund") or c.get("event_fee")}
    event_name = {e["id"]: e["name"] for e in events}

    def eff(e: dict[str, Any]) -> date:
        return max(_d(e["occurred_on"]), starts_on)

    carry = sum(e["amount"] for e in entries if e["kind"] == "carryover")
    rows = [e for e in entries if e["kind"] in KIND_LABELS]
    sign = lambda e: e["amount"] if e["kind"] == "income" else -e["amount"]  # noqa: E731
    opening = carry + sum(sign(e) for e in rows if eff(e) < date_from)
    closing = carry + sum(sign(e) for e in rows if eff(e) <= date_to)  # its own sum: opening + period must meet it
    # Same day: income first, then id, so the running balance never dips for an expense entered before that day's income
    # (the Web report, src/lib/settlement.ts, sorts the same way: keep the two in step)
    period = sorted(
        (e for e in rows if date_from <= eff(e) <= date_to),
        key=lambda e: (_d(e["occurred_on"]), e["kind"] != "income", e["id"]),
    )

    tx_rows: list[TxRow] = []
    running = opening
    for e in period:
        running += sign(e)
        income = e["kind"] == "income"
        masked = not internal and e.get("category_id") in student_money
        tx_rows.append(
            TxRow(
                id=e["id"],
                occurred_on=_d(e["occurred_on"]),
                kind=e["kind"],
                prior_year_correction=bool(e.get("prior_year_correction")),
                category=cat_name.get(e.get("category_id"), ""),
                event=event_name.get(e.get("event_id"), ""),
                counterparty=(e.get("counterparty") or "") if internal or not (income or masked) else "",
                summary=cat_name[e["category_id"]] if masked else (e.get("summary") or ""),
                income=e["amount"] if income else 0,
                expense=0 if income else e["amount"],
                balance=running,
                has_evidence=bool(e.get("evidence_path")),
                memo=(e.get("memo") or "") if internal else None,
            )
        )

    period_income = sum(t.income for t in tx_rows)
    period_expense = sum(t.expense for t in tx_rows)
    students, cohorts = _student_rows(roster) if internal and roster is not None else ([], [])
    return SettlementReport(
        mode=mode,
        org_name=org_name,
        year=year["year"],
        cabinet_name=year.get("cabinet_name") or "",
        date_from=date_from,
        date_to=date_to,
        opening_balance=opening,
        period_income=period_income,
        period_expense=period_expense,
        closing_balance=closing,
        transactions=tx_rows,
        category_summary=_category_summary(tx_rows),
        event_summary=_event_summary(tx_rows),
        student_rows=students,
        cohort_summary=cohorts,
        refund_rows=_refund_rows(roster, {e["id"] for e in period}) if internal and roster is not None else [],
    )


def _category_summary(txs: list[TxRow]) -> list[CategorySum]:
    out: list[CategorySum] = []
    for kind in KIND_LABELS:
        sums: dict[str, list[int]] = {}
        for t in txs:
            if t.kind == kind:
                s = sums.setdefault(t.category, [0, 0])
                s[0] += 1
                s[1] += t.income + t.expense
        total = sum(s[1] for s in sums.values())
        for name, (count, amount) in sorted(sums.items(), key=lambda kv: (-kv[1][1], kv[0])):
            out.append(CategorySum(kind, name, count, amount, amount / total if total else 0.0))
    return out


def _event_summary(txs: list[TxRow]) -> list[EventSum]:
    sums: dict[str, list[int]] = {}
    for t in txs:
        if t.event:
            s = sums.setdefault(t.event, [0, 0, 0])
            s[0] += t.income
            s[1] += t.expense
            s[2] += 1
    return [EventSum(n, i, x, i - x, c) for n, (i, x, c) in sorted(sums.items())]


def pay_state(due: int | None, net_paid: int) -> str:
    """fees.ts studentFees: no fee set is no_fee (nobody is 완납 by default); 완납 is net >= due."""
    if due is None:
        return "no_fee"
    if net_paid <= 0:
        return "unpaid"
    if net_paid < due:
        return "partial"
    return "paid" if net_paid == due else "over"


def _student_rows(r: RosterInput) -> tuple[list[StudentRow], list[CohortRow]]:
    fee_of = {f["cohort"]: f["amount"] for f in r.cohort_fees}
    approved = {e["id"] for e in r.fee_entries}
    paid: dict[int, int] = {}
    for p in r.payments:
        # legacy rows always count; a ledger link counts once its deposit is an approved record
        if p["source"] == "legacy" or (p.get("transaction_id") is not None and p["transaction_id"] in approved):
            paid[p["student_id"]] = paid.get(p["student_id"], 0) + p["amount"]
    refund_amount = {e["id"]: e["amount"] for e in r.refund_entries}
    refunded: dict[int, int] = {}
    for f in r.refunds:
        # the money paid back is the transaction's amount, and only while that transaction is an approved record
        if f["transaction_id"] in refund_amount:
            refunded[f["student_id"]] = refunded.get(f["student_id"], 0) + refund_amount[f["transaction_id"]]

    students: list[StudentRow] = []
    for s in sorted(r.students, key=lambda s: s["student_no"]):
        due = fee_of.get(s["cohort"])
        gross, back = paid.get(s["id"], 0), refunded.get(s["id"], 0)
        net = gross - back
        students.append(
            StudentRow(
                s["student_no"], s["name"], s.get("entry_type", "regular"), s["status"], s["cohort"], due, gross, back, net,
                None if due is None else max(due - net, 0), pay_state(due, net),
            )
        )

    cohorts: list[CohortRow] = []
    for cohort in sorted({s.cohort for s in students}):
        group = [s for s in students if s.cohort == cohort]
        target = [s for s in group if s.status in _OWES]
        unknown = [s for s in group if s.status == "unknown"]
        paid_up = sum(1 for s in target if s.state in ("paid", "over"))
        due = fee_of.get(cohort)
        cohorts.append(
            CohortRow(
                cohort=cohort,
                due=due,
                target=len(target),
                paid_up=paid_up,
                paid_up_rate=(paid_up / len(target) if target else 0.0) if due is not None else None,
                paid_gross=sum(s.paid_gross for s in group),
                refunded=sum(s.refunded for s in group),
                net_paid=sum(s.net_paid for s in group),
                outstanding=sum(s.outstanding or 0 for s in target),
                unknown_count=len(unknown),
                unknown_outstanding=sum(s.outstanding or 0 for s in unknown),
            )
        )
    return students, cohorts


def _items_text(items: Any) -> str:
    if not isinstance(items, list):
        return ""
    parts = []
    for it in items:
        if isinstance(it, dict):
            parts.append(f"{it.get('name', '')}×{it.get('qty', 1)}({it.get('unit_cost', 0):,}원)")
    return ", ".join(parts)


def _refund_rows(r: RosterInput, period_ids: set[int]) -> list[RefundRow]:
    """`period_ids`: the ledger rows of the period. A refund is in the period when its row is, not when its date is:
    the refunds are read for the whole organisation, and a prior-year correction is counted as of the first day of the year."""
    who = {s["id"]: s for s in r.students}
    tx = {e["id"]: e for e in r.refund_entries}
    out: list[RefundRow] = []
    for f in r.refunds:
        t = tx.get(f["transaction_id"])
        if t is None:  # not an approved record (a replaced original, a draft): not money paid back
            continue
        s = who.get(f["student_id"], {})
        snap = f.get("applied_rule_snapshot") or {}
        occurred = _d(t["occurred_on"])
        out.append(
            RefundRow(
                occurred_on=occurred,
                student_no=s.get("student_no", ""),
                name=s.get("name", ""),
                # the refund's own reason; the snapshot's `reason` is the adjustment's, free text written by an officer
                reason=REFUND_REASON_LABELS.get(str(f["reason"])) or str(f["reason"]),
                consumed_semesters=f["consumed_semesters"],
                applied_rate=float(f["applied_rate"]),
                items=_items_text(f.get("deducted_items")),
                calculated_amount=f["calculated_amount"],
                refunded_amount=t["amount"],
                adjustment_reason=str(snap.get("reason") or "") if isinstance(snap, dict) else "",
                in_period=t["id"] in period_ids,
            )
        )
    return sorted(out, key=lambda x: (x.occurred_on, x.student_no))
