"""Official A4 settlement PDFs (report, handover, bank, evidence) made with Typst.

This module is pure: rows in, PDF bytes out, no network. The API (api/settlement_pdf.py) reads everything with the
caller's JWT. Every document is ONE fixed template (templates/settlement.typ); the data reaches it as a single JSON string
in `sys.inputs`, and the template only ever shows strings, so nothing a user typed (`#`, `$`, `[`, `\\`, ...) can reach
the Typst parser. Money and dates are formatted here. Typst's built-in fonts have no Hangul: the bundled Noto Sans KR
(engine/fonts, SIL OFL) is the only font used, system fonts are ignored, so a PDF looks the same on every server.

Privacy follows engine/settlement_export.py: a public report carries no student, payment, refund or memo (the report
builder already dropped them); the bank sheet shows names only when asked for.
"""

from __future__ import annotations

import json
import re
import shutil
import tempfile
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import typst

from engine.settlement_export import REFUND_REASON_LABELS, SettlementReport

HERE = Path(__file__).parent
TEMPLATE = HERE / "templates" / "settlement.typ"
FONT_DIR = HERE / "fonts"
KST = timezone(timedelta(hours=9))

DOC_TITLES = {"report": "수지결산서", "handover": "연도 마감 확인서", "bank": "은행 대조표", "evidence": "증빙철"}
STUDENT_MONEY_FLAGS = ("student_fee", "student_refund", "event_fee")  # categories whose rows carry students' money


IMAGE_NAME = re.compile(r"p[0-9]+\.jpg")  # the only file names the compile folder gets: made by the server, never typed by a user


def render_pdf(data: dict[str, Any], images: dict[str, bytes] | None = None) -> bytes:
    """data["kind"] picks the part of the template. Raises RuntimeError when the bundled font is missing (a PDF
    without Hangul would otherwise be produced silently).

    images: file name (`p1.jpg`, ...) -> JPEG bytes, for the evidence sheet. Passing photos through sys.inputs as JSON
    numbers took 30+ s and 600 MB for 60 photos; as files in a throw-away folder it takes well under a second. The
    folder holds the template and the photos only, is private to this process (mode 0700) and is deleted when the
    compile ends, however it ends. shortcut: the photos touch the disk for that moment; upgrade: a Typst version that
    reads in-memory files, if it ever exists."""
    if not any(FONT_DIR.glob("NotoSansKR-*.otf")):
        raise RuntimeError("Bundled Korean font (engine/fonts/NotoSansKR-*.otf) is missing.")
    options: dict[str, Any] = {
        "ignore_system_fonts": True,
        "font_paths": [str(FONT_DIR)],
        "sys_inputs": {"data": json.dumps(data, ensure_ascii=False)},
    }
    if not images:
        return typst.compile(str(TEMPLATE), **options)
    if not all(IMAGE_NAME.fullmatch(name) for name in images):
        raise ValueError("Unsafe image file name.")
    with tempfile.TemporaryDirectory(prefix="campusflow-pdf-") as folder:
        root = Path(folder)
        shutil.copyfile(TEMPLATE, root / TEMPLATE.name)
        for name, jpeg in images.items():
            (root / name).write_bytes(jpeg)
        return typst.compile(str(root / TEMPLATE.name), root=str(root), **options)


def won(n: int) -> str:
    return f"{n:,}"


def _money(n: int) -> str:
    """Blank for zero in the income/expense columns of a ledger table."""
    return won(n) if n else ""


def kst(ts: str) -> datetime:
    return datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone(KST)


def kst_text(ts: str) -> str:
    return f"{kst(ts):%Y-%m-%d %H:%M}"


def signer(title: str, name: str, at: str = "") -> dict[str, str]:
    return {"title": title, "name": name or "", "at": at}


def _base(kind: str, org: str, year: dict[str, Any], subtitle: str, **rest: Any) -> dict[str, Any]:
    return {
        "kind": kind,
        "title": DOC_TITLES[kind],
        "org": org,
        "year": f"{year['year']}년도",
        "cabinet": year.get("cabinet_name") or "",
        "subtitle": subtitle,
        "note": "",
        "signers": [],
        **rest,
    }


def _period(a: date, b: date) -> str:
    return f"{a:%Y-%m-%d} ~ {b:%Y-%m-%d}"


# ----------------------------------------------------------------------------------------------------- report


def report_data(r: SettlementReport, signers: list[dict[str, str]]) -> dict[str, Any]:
    def cats(kind: str) -> list[dict[str, Any]]:
        rows = [c for c in r.category_summary if c.kind == kind]
        if not rows:
            return []
        out = [{"name": c.name, "count": c.count, "total": won(c.total)} for c in rows]
        return [*out, {"name": "합계", "count": sum(c.count for c in rows), "total": won(sum(c.total for c in rows))}]

    rows = [
        {
            "no": t.id,
            "date": t.occurred_on.isoformat(),
            "category": t.category,
            "event": t.event,
            "counterparty": t.counterparty,
            "summary": ("[전년도 정정] " if t.prior_year_correction else "") + t.summary,
            "memo": t.memo or "",
            "income": _money(t.income),
            "expense": _money(t.expense),
            "balance": won(t.balance),
        }
        for t in r.transactions
    ]
    events = [{"name": e.name, "count": e.count, "income": won(e.income), "expense": won(e.expense), "net": won(e.net)} for e in r.event_summary]
    cohorts = [
        {
            "cohort": str(c.cohort),
            "due": "기준 없음" if c.due is None else won(c.due),
            "target": c.target,
            "paid_up": c.paid_up,
            "paid": won(c.paid_gross),
            "refunded": won(c.refunded),
            "net": won(c.net_paid),
            "outstanding": won(c.outstanding),
        }
        for c in r.cohort_summary
    ]
    refunds = [
        {
            "date": x.occurred_on.isoformat(),
            "student_no": x.student_no,
            "name": x.name,
            "reason": REFUND_REASON_LABELS.get(x.reason, x.reason),
            "calculated": won(x.calculated_amount),
            "amount": won(x.refunded_amount),
        }
        for x in r.refund_rows
        if x.in_period
    ]
    note = (
        "내부용: 거래처·메모와 학생 정보를 포함합니다. 입학년도별 현황은 출력 시점 기준입니다."
        if r.internal
        else "학생회비·환불·행사 참가비 거래는 항목 이름만 표시했습니다. 학생 정보와 메모는 포함하지 않습니다."
    )
    return {
        **_base("report", r.org_name, {"year": r.year, "cabinet_name": r.cabinet_name}, f"{_period(r.date_from, r.date_to)} · {'내부용' if r.internal else '공개용'}"),
        "internal": r.internal,
        "summary": [
            {"label": "기초 잔액", "value": won(r.opening_balance)},
            {"label": "거래 건수", "value": f"{len(r.transactions)}건"},
            {"label": "수입 합계", "value": won(r.period_income)},
            {"label": "지출 합계", "value": won(r.period_expense)},
            {"label": "기말 잔액", "value": won(r.closing_balance)},
            {"label": "증감", "value": won(r.closing_balance - r.opening_balance)},
        ],
        "income_cats": cats("income"),
        "expense_cats": cats("expense"),
        "events": events,
        "cohorts": cohorts,
        "refunds": refunds,
        "rows": rows,
        "note": note,
        "signers": signers,
    }


# ---------------------------------------------------------------------------------------------------- handover


def handover_data(org: str, year: dict[str, Any], closing: dict[str, Any], names: dict[str, str]) -> dict[str, Any]:
    """closing: a fiscal_year_closings row in status 'closed' or 'requested'."""
    done = closing["status"] == "closed"
    reported = closing.get("reported_bank_balance_krw")
    bank_end = closing.get("bank_ending_balance_krw")
    who = lambda uid: names.get(uid or "", "") or "(이름 없음)"  # noqa: E731
    asked, ok = kst_text(closing["requested_at"]), (kst_text(closing["approved_at"]) if closing.get("approved_at") else "")
    items = [
        ("상태", "마감 확정" if done else "마감 요청 중 (확정 전)"),
        ("장부 기말 잔액", won(closing["closing_balance_krw"])),
        ("보고한 통장 잔액", "입력 안 함" if reported is None else won(reported)),
        ("은행 원장 마지막 잔액", "은행 원장 없음" if bank_end is None else won(bank_end)),
        # not balance_diff_krw: it has the opposite sign until 20261231 is applied
        ("은행 − 장부 차이", "해당 없음" if bank_end is None else won(bank_end - closing["closing_balance_krw"])),
        ("증빙 없는 지출", f"{closing['missing_evidence_count']}건"),
        ("중복 의심 증빙", f"{closing['duplicate_suspect_count']}건"),
        ("연결 안 된 은행 행", f"{closing['unlinked_bank_row_count']}건"),
        ("요청", f"{asked} · {who(closing['requested_by'])}"),
        ("확정", f"{ok} · {who(closing.get('approved_by'))}" if done else "확정 전"),
    ]
    return {
        **_base("handover", org, year, f"마감 요청 번호 {closing['id']}"),
        "draft": not done,
        "items": [{"label": k, "value": v} for k, v in items],
        "note": closing.get("closing_note") or "",
        "footnote": "마감 요청 시점의 스냅샷입니다." if not done else "마감이 확정된 장부는 수정할 수 없습니다. 잘못이 있으면 다음 연도에 '전년도 정정'으로 기록합니다.",
        "signers": [signer("요청자", who(closing["requested_by"]), asked[:10]), signer("승인자", who(closing.get("approved_by")) if done else "", ok[:10])],
    }


# -------------------------------------------------------------------------------------------------------- bank


def _before(r: dict[str, Any]) -> int:
    return r["balance"] - r["in_amount"] + r["out_amount"]


def _whole_chain(rest: list[dict[str, Any]], prev: int | None) -> list[dict[str, Any]] | None:
    """An order of `rest` in which every row starts at the balance the one before it ended at (the first one at `prev`,
    when known), or None. Several rows can start at the same balance: taking the first of them can strand the others."""

    def walk(left: list[dict[str, Any]], at: int | None) -> list[dict[str, Any]] | None:
        if not left:
            return []
        for r in left:
            if at is None or _before(r) == at:
                tail = walk([o for o in left if o is not r], r["balance"])
                if tail is not None:
                    return [r, *tail]
        return None

    return walk(rest, prev)


def chained(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Bank rows in time order. Rows of one second have no reliable id order (the import numbers them by amount): the
    balance chain says which came first. Port of reconcile()'s `chained` in the web app (src/lib/settlement.ts)."""
    ordered = sorted(rows, key=lambda r: (kst(r["occurred_at"]), r["id"]))
    out: list[dict[str, Any]] = []
    i = 0
    while i < len(ordered):
        j = i + 1
        while j < len(ordered) and kst(ordered[j]["occurred_at"]) == kst(ordered[i]["occurred_at"]):
            j += 1
        rest = ordered[i:j]
        # shortcut: the search is only tried for groups of up to 8 rows (more rows in one second never happened); a
        # longer group, or one that has no full chain, falls back to taking the first row that fits
        whole = _whole_chain(rest, out[-1]["balance"] if out else None) if 1 < len(rest) <= 8 else None
        if whole is not None:
            out.extend(whole)
            i = j
            continue
        while len(rest) > 1:
            prev = out[-1]["balance"] if out else None
            follows = next((r for r in rest if prev is not None and _before(r) == prev), None)
            head = next((r for r in rest if not any(o is not r and o["balance"] == _before(r) for o in rest)), None)
            pick = follows or head or rest[0]
            rest.remove(pick)
            out.append(pick)
        out.extend(rest)
        i = j
    return out


def bank_data(org: str, year: dict[str, Any], date_from: date, date_to: date, bank_rows: list[dict[str, Any]], ledger_closing: int, with_counterparty: bool, signers: list[dict[str, str]]) -> dict[str, Any]:
    rows = chained(bank_rows)
    status = lambda r: "연결됨" if r["transaction_id"] is not None else ("증빙 필요" if r["out_amount"] > 0 else "연결 안 된 입금")  # noqa: E731
    linked = sum(1 for r in rows if status(r) == "연결됨")
    need = sum(1 for r in rows if status(r) == "증빙 필요")
    unlinked_in = len(rows) - linked - need
    opening, closing = (_before(rows[0]), rows[-1]["balance"]) if rows else (None, None)
    summary = [
        ("은행 기초 잔액", "없음" if opening is None else won(opening)),
        ("은행 기말 잔액", "없음" if closing is None else won(closing)),
        ("장부 기말 잔액", won(ledger_closing)),
        ("은행 − 장부 차이", "없음" if closing is None else won(closing - ledger_closing)),
        ("은행 거래", f"{len(rows)}건"),
        ("장부와 연결됨", f"{linked}건 ({linked / len(rows):.1%})" if rows else "없음"),
        ("증빙 필요 (연결 없는 출금)", f"{need}건"),
        ("연결 안 된 입금", f"{unlinked_in}건"),
    ]
    out_rows = []
    for r in rows:
        row = {
            "at": kst_text(r["occurred_at"]),
            "type": r.get("type_label") or "",
            "in_amount": _money(r["in_amount"]),
            "out_amount": _money(r["out_amount"]),
            "balance": won(r["balance"]),
            "status": status(r),
        }
        if with_counterparty:  # never in the data otherwise
            row["counterparty"] = r.get("counterparty") or ""
        out_rows.append(row)
    return {
        **_base("bank", org, year, _period(date_from, date_to)),
        "summary": [{"label": k, "value": v} for k, v in summary],
        "with_counterparty": with_counterparty,
        "rows": out_rows,
        "note": "출력 시점의 연결 상태입니다. 차이는 아직 장부와 연결하지 않은 통장 거래 때문일 수 있습니다.",
        "signers": signers,
    }


# ----------------------------------------------------------------------------------------------------- evidence

EVIDENCE_IMAGE_EXTS = (".jpg", ".jpeg", ".png", ".webp")


def pick_evidence(entries: list[dict[str, Any]], categories: list[dict[str, Any]], year: dict[str, Any], date_from: date, date_to: date, exclude: set[int]) -> dict[str, Any]:
    """The approved expenses of the period, as the web's evidenceSheet() sorts them: images, PDFs (listed, not placed),
    missing. Student-money rows (fees, refunds, event fees) are only counted: a receipt there can name a student."""
    starts = date.fromisoformat(year["starts_on"][:10])
    flagged = {c["id"] for c in categories if any(c.get(f) for f in STUDENT_MONEY_FLAGS)}
    out: dict[str, Any] = {"images": [], "pdfs": [], "missing": [], "student_money": 0, "excluded": 0}
    rows = [e for e in entries if e["kind"] == "expense" and date_from <= max(date.fromisoformat(e["occurred_on"][:10]), starts) <= date_to]
    for e in sorted(rows, key=lambda e: (e["occurred_on"][:10], e["id"])):
        if e.get("category_id") in flagged:
            out["student_money"] += 1
        elif e["id"] in exclude:
            out["excluded"] += 1
        else:
            path = e.get("evidence_path") or ""
            bucket = "missing" if not path else "pdfs" if path.lower().endswith(".pdf") else "images"
            out[bucket].append(e)
    return out


def evidence_label(e: dict[str, Any]) -> str:
    cp, summary = e.get("counterparty") or "", e.get("summary") or ""
    return f"{cp} · {summary}" if cp and summary else cp or summary


def _clip(text: str, n: int = 150) -> str:
    return text if len(text) <= n else text[: n - 1] + "…"


def evidence_data(org: str, year: dict[str, Any], date_from: date, date_to: date, picked: dict[str, Any], thumbs: dict[int, bytes], failed: dict[int, str]) -> tuple[dict[str, Any], dict[str, bytes]]:
    """(data, images) for render_pdf(). thumbs: transaction id -> small JPEG; failed: transaction id -> why the photo
    is not in the sheet. The data carries file names (p1.jpg, ...), the images their bytes."""
    item = lambda e: {"no": e["id"], "date": e["occurred_on"][:10], "name": evidence_label(e), "amount": won(e["amount"])}  # noqa: E731
    placed = [e for e in picked["images"] if e["id"] in thumbs]
    cells = [{**item(e), "name": _clip(evidence_label(e)), "img": f"p{n}.jpg"} for n, e in enumerate(placed, 1)]
    images = {f"p{n}.jpg": thumbs[e["id"]] for n, e in enumerate(placed, 1)}
    missing = [{**item(e), "reason": "증빙 없음"} for e in picked["missing"]]
    missing += [{**item(e), "reason": failed[e["id"]]} for e in picked["images"] if e["id"] not in thumbs]
    missing.sort(key=lambda m: m["no"])
    skipped = [f"학생회비·환불·행사 참가비 거래 {picked['student_money']}건" if picked["student_money"] else "", f"뺀 거래 {picked['excluded']}건" if picked["excluded"] else ""]
    note = " · ".join(s for s in skipped if s)
    data = {
        **_base("evidence", org, year, f"{_period(date_from, date_to)} · 승인된 지출"),
        "cells": cells,
        "pdfs": [item(e) for e in picked["pdfs"]],
        "missing": missing,
        "note": f"증빙철에서 제외: {note}." if note else "",
    }
    return data, images
