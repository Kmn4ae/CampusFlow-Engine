"""Settlement export: aggregation rules, the Excel file itself (unzipped and read as XML) and the API. Synthetic data only."""

import itertools
import re
import unittest
import zipfile
import dataclasses
from datetime import date
from io import BytesIO
from typing import Any

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

import httpx
from fastapi import FastAPI
from fastapi.testclient import TestClient

from api import settlement
from api.app import supabase_error, supabase_unreachable
from api.auth import ApiSettings, CurrentUser, get_current_user
from engine.settlement_excel import render_settlement_excel
from engine.settlement_export import RosterInput, build_settlement_report, pay_state

YEAR = {"id": 7, "org_id": 1, "year": 2026, "cabinet_name": "다온", "starts_on": "2026-01-01", "ends_on": "2026-12-31"}
CATS = [
    {"id": 1, "org_id": 1, "kind": "income", "name": "학생회비", "student_fee": True, "student_refund": False},
    {"id": 2, "org_id": 1, "kind": "income", "name": "후원·기타", "student_fee": False, "student_refund": False},
    {"id": 3, "org_id": 1, "kind": "expense", "name": "식비", "student_fee": False, "student_refund": False},
    {"id": 4, "org_id": 1, "kind": "expense", "name": "환불", "student_fee": False, "student_refund": True},
    {"id": 5, "org_id": 1, "kind": "income", "name": "행사 참가비", "student_fee": False, "student_refund": False, "event_fee": True},
]
EVENTS = [{"id": 1, "fiscal_year_id": 7, "name": "MT"}]


def _e(id: int, kind: str, amount: int, on: str, cat: int | None, **kw: Any) -> dict[str, Any]:
    base = {
        "id": id, "org_id": 1, "fiscal_year_id": 7, "kind": kind, "amount": amount, "occurred_on": on, "category_id": cat,
        "event_id": None, "summary": f"거래{id}", "counterparty": "", "memo": "", "prior_year_correction": False, "evidence_path": "",
    }
    return {**base, **kw}


ENTRIES = [
    _e(1, "carryover", 100000, "2026-01-01", None, summary="이월금"),
    _e(2, "income", 20000, "2025-12-20", 2, prior_year_correction=True, counterparty="정정후원자", memo="정정메모"),
    _e(3, "income", 50000, "2026-02-10", 2, counterparty="개인후원자김", memo="메모A", evidence_path="u/evidence/a.jpg"),
    _e(4, "expense", 30000, "2026-03-05", 3, event_id=1, counterparty="맛식당", summary="MT 식비", memo="비밀메모"),
    _e(5, "expense", 10000, "2026-06-15", 3),
    _e(6, "income", 600000, "2026-03-10", 1, summary="학생회비 납부 (2명)"),
    _e(7, "expense", 100000, "2026-04-01", 4, summary="학생회비 환불"),
]

NAMES = ["홍길동", "김철수", "이영희", "박학생"]
NOS = ["2024000001", "2024000002", "2023000003", "00123456"]
ROSTER = RosterInput(
    students=[
        {"id": 1, "student_no": NOS[0], "name": NAMES[0], "status": "enrolled", "cohort": 2024, "entry_type": "regular"},
        {"id": 2, "student_no": NOS[1], "name": NAMES[1], "status": "withdrawn", "cohort": 2024, "entry_type": "transfer"},
        {"id": 3, "student_no": NOS[2], "name": NAMES[2], "status": "enrolled", "cohort": 2023, "entry_type": "regular"},
        {"id": 4, "student_no": NOS[3], "name": NAMES[3], "status": "unknown", "cohort": 2024, "entry_type": "regular"},
    ],
    cohort_fees=[{"cohort": 2024, "amount": 300000}],
    payments=[
        {"student_id": 1, "source": "ledger", "transaction_id": 6, "amount": 300000},
        {"student_id": 2, "source": "ledger", "transaction_id": 6, "amount": 300000},
        {"student_id": 1, "source": "ledger", "transaction_id": 11, "amount": 5000},  # a draft deposit: not paid yet
        {"student_id": 3, "source": "legacy", "transaction_id": None, "amount": 1000},
    ],
    fee_entries=[{"id": 6}, {"id": 99}],
    refunds=[
        {
            "student_id": 2, "transaction_id": 7, "reason": "withdrawn", "consumed_semesters": 2, "applied_rate": 0.7,
            "deducted_items": [{"name": "과잠", "qty": 1, "unit_cost": 50000}], "calculated_amount": 100000,
            "applied_rule_snapshot": {"reason": "조정사유텍스트", "applied_rate": 0.7},
        },
        {  # a refund whose transaction is not approved: no money went back
            "student_id": 1, "transaction_id": 8, "reason": "overpayment", "consumed_semesters": 0, "applied_rate": 1,
            "deducted_items": [], "calculated_amount": 5000, "applied_rule_snapshot": {},
        },
    ],
    refund_entries=[{"id": 7, "amount": 100000, "occurred_on": "2026-04-01"}],
)


def build(mode: str = "internal", frm: str = "2026-01-01", to: str = "2026-12-31", entries: list | None = None, roster: Any = ROSTER):
    return build_settlement_report(
        org_name="테스트학과", year=YEAR, date_from=date.fromisoformat(frm), date_to=date.fromisoformat(to), mode=mode,  # type: ignore[arg-type]
        categories=CATS, events=EVENTS, entries=ENTRIES if entries is None else entries, roster=roster,
    )


def parts(data: bytes) -> dict[str, str]:
    z = zipfile.ZipFile(BytesIO(data))
    return {n: z.read(n).decode("utf-8") for n in z.namelist()}


def sheet_names(p: dict[str, str]) -> list[str]:
    return re.findall(r'<sheet name="([^"]+)"', p["xl/workbook.xml"])


class BalanceTest(unittest.TestCase):
    def test_opening_plus_period_is_closing_for_every_period(self) -> None:
        days = ["2026-01-01", "2026-02-10", "2026-03-05", "2026-03-06", "2026-04-01", "2026-06-15", "2026-12-31"]
        for frm, to in itertools.combinations_with_replacement(days, 2):
            r = build("public", frm, to)
            self.assertEqual(r.opening_balance + r.period_income - r.period_expense, r.closing_balance, (frm, to))
            if r.transactions:
                self.assertEqual(r.transactions[-1].balance, r.closing_balance, (frm, to))

    def test_whole_year_closing_is_the_web_balance(self) -> None:
        r = build("public")
        # fees.ts / ledgerTotals: carryover + income − expense of every row of the year, the correction included
        self.assertEqual(r.closing_balance, 100000 + (20000 + 50000 + 600000) - (30000 + 10000 + 100000))
        self.assertEqual((r.opening_balance, r.period_income, r.period_expense), (100000, 670000, 140000))

    def test_a_prior_year_correction_counts_once_in_the_period_or_in_the_opening(self) -> None:
        first = build("public", "2026-01-01", "2026-01-31")  # the correction is dated 2025-12-20, counted as of 2026-01-01
        self.assertEqual([t.id for t in first.transactions], [2])
        self.assertTrue(first.transactions[0].prior_year_correction)
        self.assertEqual(first.opening_balance, 100000)
        later = build("public", "2026-02-01", "2026-12-31")
        self.assertEqual(later.opening_balance, 120000)  # carryover + the correction
        self.assertNotIn(2, [t.id for t in later.transactions])

    def test_period_rows_are_ordered_by_date_then_id_with_a_running_balance(self) -> None:
        r = build("public", "2026-02-01", "2026-06-30")
        self.assertEqual([t.id for t in r.transactions], [3, 4, 6, 7, 5])
        balance = r.opening_balance
        for t in r.transactions:
            balance += t.income - t.expense
            self.assertEqual(t.balance, balance)

    def test_on_one_day_income_comes_before_expense_so_the_running_balance_does_not_dip(self) -> None:
        # the expense (id 20) was entered first and is larger than the opening balance; the day's income (id 21) pays for it
        day = [
            _e(10, "carryover", 1000, "2026-01-01", None),
            _e(20, "expense", 5000, "2026-04-02", 3),
            _e(21, "income", 9000, "2026-04-02", 2),
            _e(22, "expense", 100, "2026-04-02", 3),
        ]
        r = build("public", "2026-04-01", "2026-04-30", entries=day)
        self.assertEqual([(t.id, t.balance) for t in r.transactions], [(21, 10000), (20, 5000), (22, 4900)])
        self.assertEqual(r.closing_balance, 4900)  # only the order changed, not the sums

    def test_rows_of_one_day_and_kind_are_ordered_by_id_whatever_order_they_arrive_in(self) -> None:
        r = build("public", "2026-04-01", "2026-04-30", entries=[_e(1, "carryover", 1000, "2026-01-01", None), _e(9, "expense", 10, "2026-04-02", 3), _e(7, "expense", 20, "2026-04-02", 3)])
        self.assertEqual([t.id for t in r.transactions], [7, 9])

    def test_a_period_outside_the_year_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            build("public", "2025-12-31", "2026-02-01")
        with self.assertRaises(ValueError):
            build("public", "2026-02-01", "2027-01-01")
        with self.assertRaises(ValueError):
            build("public", "2026-03-01", "2026-02-01")

    def test_category_and_event_summaries(self) -> None:
        r = build("public")
        income = {c.name: c for c in r.category_summary if c.kind == "income"}
        self.assertEqual((income["학생회비"].total, income["학생회비"].count), (600000, 1))
        self.assertAlmostEqual(income["학생회비"].share, 600000 / 670000)
        self.assertAlmostEqual(sum(c.share for c in r.category_summary if c.kind == "expense"), 1.0)
        self.assertEqual([(e.name, e.income, e.expense, e.net, e.count) for e in r.event_summary], [("MT", 0, 30000, -30000, 1)])


class PublicPrivacyTest(unittest.TestCase):
    def test_a_public_report_carries_no_memo_roster_or_income_counterparty_even_if_given(self) -> None:
        r = build("public", roster=ROSTER)
        self.assertEqual((r.student_rows, r.cohort_summary, r.refund_rows), ([], [], []))
        self.assertTrue(all(t.memo is None for t in r.transactions))
        by_id = {t.id: t for t in r.transactions}
        self.assertEqual(by_id[3].counterparty, "")  # an income row: a donor's name may be there
        self.assertEqual(by_id[4].counterparty, "맛식당")  # an expense row keeps the shop

    def test_the_public_file_has_no_student_memo_or_internal_sheet(self) -> None:
        p = parts(render_settlement_excel(build("public")))
        everything = "".join(p.values())
        for token in [*NAMES, *NOS, "메모A", "비밀메모", "정정메모", "개인후원자김", "정정후원자", "조정사유텍스트", "납부·환불현황", "환불상세", "메모"]:
            self.assertNotIn(token, everything, token)
        self.assertEqual(sheet_names(p), ["결산요약", "항목·행사별집계", "거래내역"])
        self.assertIn("맛식당", everything)

    def test_student_money_rows_show_their_category_not_what_was_typed(self) -> None:
        typed = [
            _e(31, "expense", 5000, "2026-05-05", 4, summary=f"{NAMES[0]} 환불", counterparty=NAMES[0]),
            _e(32, "income", 5000, "2026-05-06", 1, summary=f"{NAMES[1]} 회비", counterparty=NAMES[1]),
            _e(33, "expense", 5000, "2026-05-07", 3, summary="간식", counterparty="마트"),
            _e(34, "income", 5000, "2026-05-08", 5, summary=f"{NAMES[2]} MT비", counterparty=NAMES[2]),
        ]
        entries = [*ENTRIES, *typed]
        pub = {t.id: t for t in build("public", entries=entries).transactions}
        self.assertEqual((pub[31].summary, pub[31].counterparty, pub[32].summary), ("환불", "", "학생회비"))
        self.assertEqual((pub[33].summary, pub[33].counterparty), ("간식", "마트"))  # an ordinary expense stays as typed
        everything = "".join(parts(render_settlement_excel(build("public", entries=entries))).values())
        self.assertNotIn(NAMES[0], everything)
        self.assertNotIn(NAMES[1], everything)
        self.assertNotIn(NAMES[2], everything)
        self.assertEqual(pub[34].summary, "행사 참가비")
        internal = {t.id: t for t in build("internal", entries=entries).transactions}
        self.assertEqual((internal[31].summary, internal[31].counterparty), (f"{NAMES[0]} 환불", NAMES[0]))

    def test_null_text_does_not_break_the_file(self) -> None:
        nulls = [_e(41, "expense", 100, "2026-05-05", 3, summary=None, counterparty=None, memo=None)]
        for mode in ("public", "internal"):
            render_settlement_excel(build(mode, entries=[*ENTRIES, *nulls]))
        refund = {**ROSTER.refunds[0], "applied_rule_snapshot": {"reason": None}}
        roster = RosterInput(**{**ROSTER.__dict__, "refunds": [refund]})
        self.assertEqual(build(roster=roster).refund_rows[0].adjustment_reason, "")

    def test_the_evidence_column_is_the_transactions_own_file_only(self) -> None:
        r = build("public")
        self.assertEqual({t.id: t.has_evidence for t in r.transactions}, {2: False, 3: True, 4: False, 5: False, 6: False, 7: False})


class FeeRulesTest(unittest.TestCase):
    """The vectors of src/lib/__tests__/fees.test.ts (studentFees, 환불), ported."""

    def rows(self, **kw: Any):
        base = dict(cohort_fees=[{"cohort": 2024, "amount": 300000}], fee_entries=[{"id": 10}], refunds=[], refund_entries=[], payments=[])
        r = RosterInput(students=kw.pop("students"), **{**base, **kw})
        return {s.student_no: s for s in build(roster=r).student_rows}

    def st(self, id: int, no: str, status: str = "enrolled", cohort: int = 2024):
        return {"id": id, "student_no": no, "name": f"학생{id}", "status": status, "cohort": cohort, "entry_type": "regular"}

    def link(self, s: int, tx: int, amount: int):
        return {"student_id": s, "source": "ledger", "transaction_id": tx, "amount": amount}

    def legacy(self, s: int, amount: int):
        return {"student_id": s, "source": "legacy", "transaction_id": None, "amount": amount}

    def test_legacy_and_approved_links_only_and_no_fee_is_not_paid(self) -> None:
        f = self.rows(
            students=[self.st(1, "2024000001"), self.st(2, "2024000002"), self.st(3, "2024000003"), self.st(4, "2024000004"), self.st(5, "2023000005", cohort=2023)],
            payments=[self.link(1, 10, 300000), self.link(2, 10, 100000), self.link(2, 11, 200000), self.legacy(3, 400000), self.legacy(3, -50000), self.legacy(5, 1000)],
        )
        got = {no: (s.due, s.net_paid, s.refunded, s.state) for no, s in f.items()}
        self.assertEqual(got["2024000001"], (300000, 300000, 0, "paid"))
        self.assertEqual(got["2024000002"], (300000, 100000, 0, "partial"))
        self.assertEqual(got["2024000003"], (300000, 350000, 0, "over"))
        self.assertEqual(got["2024000004"][3], "unpaid")
        self.assertEqual(got["2023000005"], (None, 1000, 0, "no_fee"))
        self.assertEqual((f["2024000002"].outstanding, f["2024000003"].outstanding, f["2023000005"].outstanding), (200000, 0, None))

    def students(self):
        return [self.st(1, "2024000001"), self.st(2, "2024000002", "withdrawn")]

    def refund(self, student: int, tx: int):
        return {"student_id": student, "transaction_id": tx, "reason": "withdrawn", "consumed_semesters": 0, "applied_rate": 1, "deducted_items": [], "calculated_amount": 0}

    def test_only_approved_refunds_subtract_and_the_amount_is_the_transactions(self) -> None:
        f = self.rows(
            students=self.students(),
            payments=[self.link(1, 10, 300000), self.link(2, 10, 300000)],
            refunds=[self.refund(1, 20), self.refund(1, 21), self.refund(2, 22)],
            refund_entries=[{"id": 20, "amount": 100000, "occurred_on": "2026-04-01"}, {"id": 22, "amount": 200000, "occurred_on": "2026-04-01"}],  # 21: a draft
        )
        self.assertEqual((f["2024000001"].net_paid, f["2024000001"].refunded, f["2024000001"].state), (200000, 100000, "partial"))
        self.assertEqual((f["2024000002"].net_paid, f["2024000002"].refunded, f["2024000002"].state), (100000, 200000, "partial"))

    def test_a_replaced_originals_refund_is_not_in_the_approved_entries_so_it_does_not_count(self) -> None:
        f = self.rows(students=self.students(), payments=[self.link(1, 10, 300000)], refunds=[self.refund(1, 20)], refund_entries=[])
        self.assertEqual((f["2024000001"].net_paid, f["2024000001"].state), (300000, "paid"))

    def test_a_full_refund_returns_to_unpaid(self) -> None:
        f = self.rows(
            students=self.students(), payments=[self.link(1, 10, 300000)], refunds=[self.refund(1, 20)],
            refund_entries=[{"id": 20, "amount": 300000, "occurred_on": "2026-04-01"}],
        )
        self.assertEqual(f["2024000001"].state, "unpaid")

    def test_pay_state_boundaries(self) -> None:
        self.assertEqual([pay_state(300000, n) for n in (-1, 0, 299999, 300000, 300001)], ["unpaid", "unpaid", "partial", "paid", "over"])
        self.assertEqual(pay_state(None, 500), "no_fee")

    def test_cohort_summary_money_is_everyone_but_outstanding_and_rate_are_the_target(self) -> None:
        r = build()
        c = {x.cohort: x for x in r.cohort_summary}[2024]
        # 홍길동 paid up (재학), 김철수 withdrawn with 200,000 left after a 100,000 refund, 박학생 unknown with a 300,000 fee unpaid
        self.assertEqual((c.target, c.paid_up, c.paid_up_rate), (1, 1, 1.0))
        self.assertEqual((c.paid_gross, c.refunded, c.net_paid), (600000, 100000, 500000))
        self.assertEqual(c.outstanding, 0)  # the withdrawn student's 100,000 is not owed
        self.assertEqual((c.unknown_count, c.unknown_outstanding), (1, 300000))
        none = {x.cohort: x for x in r.cohort_summary}[2023]
        self.assertIsNone(none.paid_up_rate)  # no fee set: no rate

    def test_refund_rows(self) -> None:
        rows = build("internal", "2026-05-01", "2026-12-31").refund_rows
        self.assertEqual(len(rows), 1)  # the draft refund is not a refund
        x = rows[0]
        self.assertEqual((x.name, x.reason, x.refunded_amount, x.calculated_amount, x.applied_rate), ("김철수", "자퇴", 100000, 100000, 0.7))
        self.assertEqual((x.items, x.adjustment_reason, x.in_period), ("과잠×1(50,000원)", "조정사유텍스트", False))
        self.assertTrue(build().refund_rows[0].in_period)

    def test_a_refund_booked_as_a_prior_year_correction_is_in_the_period_it_is_counted_in(self) -> None:
        # dated 2025-12-20 but counted as of the first day of 2026, like every other row of the period
        fix = _e(17, "expense", 5000, "2025-12-20", 4, prior_year_correction=True, summary="정정 환불")
        refund = {**ROSTER.refunds[0], "transaction_id": 17}
        roster = dataclasses.replace(ROSTER, refunds=[refund], refund_entries=[{"id": 17, "amount": 5000, "occurred_on": "2025-12-20"}])
        row = build(entries=[*ENTRIES, fix], roster=roster).refund_rows[0]
        self.assertEqual((row.occurred_on, row.in_period), (date(2025, 12, 20), True))
        self.assertFalse(build("internal", "2026-02-01", "2026-12-31", entries=[*ENTRIES, fix], roster=roster).refund_rows[0].in_period)

    def test_a_refund_that_is_not_in_this_years_ledger_is_never_in_the_period(self) -> None:
        # the refund rows are read for the whole organisation: another year's refund must not pass for this period by its date
        refund = {**ROSTER.refunds[0], "transaction_id": 27}
        roster = dataclasses.replace(ROSTER, refunds=[refund], refund_entries=[{"id": 27, "amount": 5000, "occurred_on": "2026-04-01"}])
        self.assertFalse(build(roster=roster).refund_rows[0].in_period)


class ExcelFileTest(unittest.TestCase):
    def test_the_renderer_writes_text_only_with_write_string(self) -> None:
        # write() would turn "=SUM(A1)" into a formula and "http://…" into a link whatever the workbook options say
        import engine.settlement_excel as renderer

        source = open(renderer.__file__, encoding="utf-8").read()
        self.assertNotRegex(source, r"\.write\(")

    def test_internal_file_has_five_sheets_and_the_fee_tables(self) -> None:
        p = parts(render_settlement_excel(build()))
        self.assertEqual(sheet_names(p), ["결산요약", "항목·행사별집계", "거래내역", "납부·환불현황", "환불상세"])
        strings = p["xl/sharedStrings.xml"]
        for token in [*NAMES, "00123456", "비밀메모", "조정사유텍스트", "메모", "완납", "부분 납부", "편입"]:
            self.assertIn(token, strings, token)
        fees = p["xl/worksheets/sheet4.xml"]
        self.assertIn("<v>200000</v>", fees)  # 김철수: 300,000 paid − 100,000 refunded
        self.assertRegex(fees, r'<c r="G\d+" s="\d+"><v>300000</v>')  # 입금액
        self.assertRegex(fees, r'<c r="H\d+" s="\d+"><v>100000</v>')  # 환불액

    def test_the_fee_tables_say_they_are_as_of_export_time_and_have_a_total_row(self) -> None:
        p = parts(render_settlement_excel(build("internal", "2026-01-01", "2026-02-28")))
        self.assertEqual(p["xl/sharedStrings.xml"].count("출력 시점"), 3)  # the summary, the fee sheet and the refund sheet
        refunds = p["xl/worksheets/sheet5.xml"]  # the note is the first row; the header and the data follow it
        strings0 = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"])
        self.assertRegex(refunds, rf'<c r="A1"[^>]*t="s"><v>{strings0.index(next(x for x in strings0 if x.startswith("출력 시점까지 승인된 환불")))}</v>')
        self.assertRegex(refunds, r'<c r="A2"[^>]*t="s"><v>\d+</v></c><c r="B2"')  # 날짜 | 학번 …
        self.assertRegex(refunds, r'<c r="A3"[^>]*><v>\d+</v>')  # the refund row, a date
        self.assertIn('<pane ySplit="2"', refunds)
        self.assertIn('<autoFilter ref="A2:K3"', refunds)
        strings = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"])
        total = re.search(rf't="s"><v>{strings.index("합계")}</v></c>(.*?)</row>', p["xl/worksheets/sheet1.xml"]).group(1)  # type: ignore[union-attr]
        values = re.findall(r"<v>([^<]*)</v>", total)
        # 대상 2명(홍길동, 이영희) · 완납 1명 · 비율은 회비가 있는 2024 학번만(1/1) · 입금 300,000×2 + 레거시 1,000 · 환불 100,000 · 미수금 0
        self.assertEqual(values[:7], ["2", "1", "1", "601000", "100000", "501000", "0"])

    def test_the_total_row_also_totals_the_unknown_status_column(self) -> None:
        p = parts(render_settlement_excel(build("internal", "2026-01-01", "2026-02-28")))
        strings = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"])
        idx = strings.index("1명 · 300,000원")  # 박학생: status unknown, a 300,000 fee unpaid
        total = re.search(rf't="s"><v>{strings.index("합계")}</v></c>(.*?)</row>', p["xl/worksheets/sheet1.xml"]).group(1)  # type: ignore[union-attr]
        self.assertRegex(total, rf'r="J\d+"[^>]*t="s"><v>{idx}</v>')

    def test_the_unknown_status_total_adds_every_cohort_and_is_blank_when_nobody_is_unknown(self) -> None:
        def total_cell(roster: RosterInput) -> str:
            p = parts(render_settlement_excel(build("internal", "2026-01-01", "2026-02-28", roster=roster)))
            strings = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"])
            total = re.search(rf't="s"><v>{strings.index("합계")}</v></c>(.*?)</row>', p["xl/worksheets/sheet1.xml"]).group(1)  # type: ignore[union-attr]
            return strings[int(re.search(r'r="J\d+"[^>]*t="s"><v>(\d+)</v>', total).group(1))]  # type: ignore[union-attr]

        other = {"id": 5, "student_no": "2023000009", "name": "최학생", "status": "unknown", "cohort": 2023, "entry_type": "regular"}
        self.assertEqual(total_cell(dataclasses.replace(ROSTER, students=[*ROSTER.students, other])), "2명 · 300,000원")  # 2024 owes, 2023 has no fee
        self.assertEqual(total_cell(dataclasses.replace(ROSTER, students=ROSTER.students[:3])), "")

    def test_the_event_table_has_no_empty_column(self) -> None:
        p = parts(render_settlement_excel(build()))
        sheet = p["xl/worksheets/sheet2.xml"]
        strings = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"])
        self.assertRegex(sheet, rf'r="E\d+"[^>]*t="s"><v>{strings.index("순액")}</v>')  # 행사 · 건수 · 수입 · 지출 · 순액
        self.assertRegex(sheet, r'r="E\d+"[^>]*><v>-30000</v>')  # MT: 30,000 spent
        self.assertNotRegex(sheet, r'r="[F-J]\d+"')
        self.assertEqual(max(int(m) for m in re.findall(r'<col [^>]*max="(\d+)"', sheet)), 5)
        self.assertIn('min="3" max="5"', sheet)  # 수입 · 지출 · 순액 share one width: 지출 is as wide as 수입  # widths for the five columns in use only

    def test_student_numbers_are_text_so_a_leading_zero_survives(self) -> None:
        p = parts(render_settlement_excel(build()))
        idx = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", p["xl/sharedStrings.xml"]).index("00123456")
        self.assertRegex(p["xl/worksheets/sheet4.xml"], rf't="s"><v>{idx}</v>')

    def test_text_that_looks_like_a_formula_or_a_link_stays_text(self) -> None:
        evil = [
            _e(21, "expense", 1000, "2026-05-05", 3, summary="=SUM(A1)", counterparty="=HYPERLINK(\"http://x.test\")"),
            _e(22, "expense", 1000, "2026-05-06", 3, summary="http://evil.test", counterparty="@cmd", memo="+1+1"),
        ]
        roster = RosterInput(
            students=[{"id": 1, "student_no": "2024000001", "name": "=SUM(A1)", "status": "enrolled", "cohort": 2024, "entry_type": "regular"}],
            cohort_fees=[], payments=[], fee_entries=[], refunds=[], refund_entries=[],
        )
        p = parts(render_settlement_excel(build(entries=[*ENTRIES, *evil], roster=roster)))
        for name, xml in p.items():
            if name.startswith("xl/worksheets/sheet"):
                self.assertNotIn("<f>", xml, name)
                self.assertNotIn("hyperlink", xml.lower(), name)
        self.assertFalse([n for n in p if "worksheets/_rels" in n])  # no link relationships
        strings = p["xl/sharedStrings.xml"]
        for token in ["=SUM(A1)", "http://evil.test", "@cmd", "+1+1"]:
            self.assertIn(token, strings, token)
        # the cell holding "=SUM(A1)" is a shared string
        idx = re.findall(r"<si><t[^>]*>([^<]*)</t></si>", strings).index("=SUM(A1)")
        self.assertRegex(p["xl/worksheets/sheet3.xml"], rf't="s"><v>{idx}</v>')

    def test_money_and_percent_formats(self) -> None:
        p = parts(render_settlement_excel(build()))
        styles = p["xl/styles.xml"]
        self.assertIn('formatCode="#,##0"', styles)
        self.assertIn('formatCode="0.0%"', styles)
        self.assertIn("fitToPage", p["xl/worksheets/sheet3.xml"])
        self.assertIn('fitToHeight="0"', p["xl/worksheets/sheet3.xml"])
        self.assertIn('<pane ySplit="1"', p["xl/worksheets/sheet3.xml"])


class FakeSupabase:
    """PostgREST as far as the export uses it: eq./in. filters, select projection, order, limit capped by max-rows."""

    def __init__(self, tables: dict[str, list[dict[str, Any]]], max_rows: int = 1000, fail: str | None = None, after_first_page: set[int] | None = None) -> None:
        self.tables, self.max_rows, self.fail = tables, max_rows, fail
        self.after_first_page = after_first_page or set()  # ledger_entries ids that disappear once its first page was served
        self.requests: list[httpx.Request] = []

    def handler(self, req: httpx.Request) -> httpx.Response:
        self.requests.append(req)
        table = req.url.path.rsplit("/", 1)[-1]
        if table == self.fail:
            return httpx.Response(500, json={"message": "LEAKED-SQL-DETAIL student 홍길동"})
        params = dict(req.url.params)
        rows = [r for r in self.tables.get(table, []) if self._match(r, params)]
        rows.sort(key=lambda r: r["id"])
        cols = params["select"].split(",") if "select" in params else None
        rows = rows[int(params.get("offset", 0)) :]
        if "limit" in params:
            rows = rows[: min(int(params["limit"]), self.max_rows)]  # a server's max-rows caps a page below what was asked
            if self.after_first_page and table == "ledger_entries" and rows:
                self.tables[table] = [r for r in self.tables[table] if r["id"] not in self.after_first_page]  # leave the view meanwhile
                self.after_first_page = set()
        if cols:
            rows = [{c: r.get(c) for c in cols} for r in rows]
        return httpx.Response(200, json=rows)

    @staticmethod
    def _match(row: dict[str, Any], params: dict[str, str]) -> bool:
        for key, value in params.items():
            if key in ("select", "order", "limit", "offset"):
                continue
            op, _, val = value.partition(".")
            if op == "eq" and str(row.get(key)) != val:
                return False
            if op == "in" and str(row.get(key)) not in val.strip("()").split(","):
                return False
            if op == "gt" and not row.get(key, 0) > int(val):
                return False
        return True

    def tables_asked(self) -> set[str]:
        return {r.url.path.rsplit("/", 1)[-1] for r in self.requests}


USER = CurrentUser(user_id="user-1", access_token="tok")


def tables(**over: Any) -> dict[str, list[dict[str, Any]]]:
    base = {
        "fiscal_years": [{**YEAR, "status": "open"}],
        "organizations": [{"id": 1, "name": "테스트학과"}],
        "categories": CATS,
        "events": EVENTS,
        "ledger_entries": ENTRIES,
        "memberships": [{"id": 1, "user_id": "user-1", "status": "active", "fiscal_year_id": 7, "org_id": 1}],
        "students": [{"org_id": 1, **s} for s in ROSTER.students],
        "cohort_fees": [{"id": 1, "org_id": 1, **f} for f in ROSTER.cohort_fees],
        "student_payments": [{"id": i, "org_id": 1, **p} for i, p in enumerate(ROSTER.payments, 1)],
        "student_refunds": [{"id": i, "org_id": 1, **r} for i, r in enumerate(ROSTER.refunds, 1)],
    }
    return {**base, **over}


def client(fake: FakeSupabase, authed: bool = True) -> TestClient:
    app = FastAPI()
    app.include_router(settlement.router)
    app.add_exception_handler(httpx.HTTPStatusError, supabase_error)  # type: ignore[arg-type]
    app.add_exception_handler(httpx.RequestError, supabase_unreachable)  # type: ignore[arg-type]
    app.state.settings = ApiSettings("https://sb.example", "PUB-KEY", "SECRET-KEY", rate_limit_enabled=False)
    app.state.http = httpx.AsyncClient(transport=httpx.MockTransport(fake.handler))  # the production client type (api.auth.new_http_client)
    if authed:
        app.dependency_overrides[get_current_user] = lambda: USER
    return TestClient(app)


BODY = {"fiscal_year_id": 7, "date_from": "2026-01-01", "date_to": "2026-12-31"}
URL = "/api/v1/settlement/export-excel"


class ApiTest(unittest.TestCase):
    def test_no_token_is_401(self) -> None:
        fake = FakeSupabase(tables())
        self.assertEqual(client(fake, authed=False).post(URL, json=BODY).status_code, 401)
        self.assertEqual(fake.requests, [])

    def test_bad_requests_are_422(self) -> None:
        fake = FakeSupabase(tables())
        c = client(fake)
        self.assertEqual(c.post(URL, json={**BODY, "date_from": "2026-05-02", "date_to": "2026-05-01"}).status_code, 422)
        self.assertEqual(c.post(URL, json={**BODY, "fiscal_year_id": 0}).status_code, 422)
        self.assertEqual(c.post(URL, json={**BODY, "mode": "other"}).status_code, 422)
        self.assertEqual(c.post(URL, json={**BODY, "date_to": "2027-01-01"}).status_code, 422)  # outside the year
        self.assertEqual(c.post(URL, json={**BODY, "date_from": "2025-12-31"}).status_code, 422)

    def test_the_workbook_is_built_off_the_event_loop(self) -> None:
        import threading
        from unittest import mock

        loop_thread: list[int] = []
        fake = FakeSupabase(tables())
        original = fake.handler
        fake.handler = lambda req: (loop_thread.append(threading.get_ident()), original(req))[1]  # type: ignore[method-assign]
        built_on: list[int] = []

        def spy(report: Any) -> bytes:
            built_on.append(threading.get_ident())
            return render_settlement_excel(report)

        with mock.patch.object(settlement, "render_settlement_excel", spy):
            self.assertEqual(client(fake).post(URL, json=BODY).status_code, 200)
        self.assertTrue(loop_thread and built_on)
        self.assertNotIn(built_on[0], loop_thread)  # a worker thread, not the thread that serves requests

    def test_unknown_year_is_404(self) -> None:
        self.assertEqual(client(FakeSupabase(tables())).post(URL, json={**BODY, "fiscal_year_id": 99}).status_code, 404)

    def test_internal_without_roster_right_is_403_and_reads_no_roster_data(self) -> None:
        for mems in ([], [{"id": 1, "user_id": "other", "status": "active", "fiscal_year_id": 7}], [{"id": 1, "user_id": "user-1", "status": "revoked", "fiscal_year_id": 7}]):
            fake = FakeSupabase(tables(memberships=mems))
            r = client(fake).post(URL, json={**BODY, "mode": "internal"})
            self.assertEqual(r.status_code, 403, mems)
            self.assertFalse(fake.tables_asked() & {"students", "student_payments", "student_refunds", "ledger_entries"})
        closed = FakeSupabase(tables(fiscal_years=[{**YEAR, "status": "closed"}]))  # only a closed year: the roster is not readable
        self.assertEqual(client(closed).post(URL, json={**BODY, "mode": "internal"}).status_code, 403)

    def test_a_membership_in_another_orgs_open_year_gives_no_roster_right_here(self) -> None:
        other = {**YEAR, "id": 8, "org_id": 2, "status": "open"}
        mine = {"id": 1, "user_id": "user-1", "status": "active", "fiscal_year_id": 8, "org_id": 2}
        fake = FakeSupabase(tables(fiscal_years=[{**YEAR, "status": "closed"}, other], memberships=[mine]))
        self.assertEqual(client(fake).post(URL, json={**BODY, "mode": "internal"}).status_code, 403)

    def test_public_export_headers_and_it_never_touches_personal_tables(self) -> None:
        fake = FakeSupabase(tables())
        r = client(fake).post(URL, json=BODY)
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.headers["content-type"], settlement.XLSX_MEDIA_TYPE)
        self.assertEqual(r.headers["cache-control"], "no-store")
        cd = r.headers["content-disposition"]
        self.assertIn('filename="settlement_2026_20260101_20261231_public.xlsx"', cd)
        self.assertIn("filename*=UTF-8''", cd)
        self.assertTrue(cd.isascii())
        self.assertFalse(fake.tables_asked() & {"students", "student_payments", "student_refunds", "transaction_evidences", "memberships", "cohort_fees"})
        for req in fake.requests:
            if req.url.path.endswith("ledger_entries"):
                self.assertNotIn("memo", req.url.params["select"])
        everything = "".join(parts(r.content).values())
        for token in [*NAMES, *NOS, "비밀메모", "납부·환불현황", "환불상세"]:
            self.assertNotIn(token, everything, token)

    def test_internal_export_for_a_roster_reader(self) -> None:
        fake = FakeSupabase(tables())
        r = client(fake).post(URL, json={**BODY, "mode": "internal"})
        self.assertEqual(r.status_code, 200)
        self.assertIn("_internal.xlsx", r.headers["content-disposition"])
        p = parts(r.content)
        self.assertEqual(len(sheet_names(p)), 5)
        self.assertIn("김철수", p["xl/sharedStrings.xml"])
        self.assertEqual(p["xl/worksheets/sheet4.xml"].count("<row "), 2 + 4)  # note + header + the four students
        self.assertEqual(p["xl/worksheets/sheet5.xml"].count("<row "), 2 + 1)  # note + header + the one approved refund
        self.assertIn("<v>200000</v>", p["xl/worksheets/sheet4.xml"])  # net paid of the refunded student

    def test_every_request_uses_the_callers_token_and_the_publishable_key_only(self) -> None:
        fake = FakeSupabase(tables())
        client(fake).post(URL, json={**BODY, "mode": "internal"})
        self.assertGreater(len(fake.requests), 8)
        for req in fake.requests:
            self.assertEqual(req.headers["apikey"], "PUB-KEY")
            self.assertEqual(req.headers["authorization"], "Bearer tok")
            self.assertNotIn("SECRET-KEY", str(req.headers) + str(req.url))

    def test_more_than_a_page_is_read_even_when_the_server_caps_pages_lower(self) -> None:
        many = [_e(1, "carryover", 0, "2026-01-01", None)] + [_e(i, "income", 1, "2026-05-01", 2) for i in range(2, 2502)]
        for cap in (1000, 700):
            fake = FakeSupabase(tables(ledger_entries=many), max_rows=cap)
            r = client(fake).post(URL, json=BODY)
            self.assertEqual(r.status_code, 200, cap)
            sheet = parts(r.content)["xl/worksheets/sheet3.xml"]
            self.assertEqual(sheet.count("<row "), 1 + 2500, cap)  # header + every income row
            self.assertIn("<v>2500</v>", parts(r.content)["xl/worksheets/sheet1.xml"])  # period income

    def test_a_row_leaving_the_ledger_between_pages_does_not_hide_another(self) -> None:
        many = [_e(i, "income", 1, "2026-05-01", 2) for i in range(1, 1501)]
        fake = FakeSupabase(tables(ledger_entries=many), max_rows=1000, after_first_page={1})  # id 1 is replaced after page one
        r = client(fake).post(URL, json=BODY)
        p = parts(r.content)
        # id 1 was read before it left; offset paging would then skip id 1001
        self.assertEqual(p["xl/worksheets/sheet3.xml"].count("<row "), 1 + 1500)
        self.assertIn("거래1001", p["xl/sharedStrings.xml"])

    def test_an_upstream_failure_is_502_and_echoes_nothing(self) -> None:
        r = client(FakeSupabase(tables(), fail="categories")).post(URL, json=BODY)
        self.assertEqual(r.status_code, 502)
        self.assertNotIn("LEAKED", r.text)
        self.assertNotIn("홍길동", r.text)


if __name__ == "__main__":
    unittest.main()
