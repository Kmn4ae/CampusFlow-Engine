"""Official settlement PDFs: `POST /api/v1/settlement/export-pdf` (report, handover, bank, evidence).

Same rules as the Excel export (api/settlement.py): everything is read with the caller's own JWT and the publishable
key, so Row Level Security decides what the caller may see; the secret key is never used, and receipt photos come from
Storage with the same JWT. 403 without the right to read the roster for the internal report and the bank sheet. The
evidence sheet puts photos in memory only: at most 60 of them, each read up to the upload limit and shrunk to a small
JPEG before the next one is kept; two PDFs are compiled at a time. Nothing that was read is logged or echoed.
"""

from __future__ import annotations

import asyncio
from datetime import date, timedelta
from typing import Any, Literal
from urllib.parse import quote

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel, Field, model_validator

from api.auth import CurrentUser, get_current_user
from api.ratelimit import rate_limit
from api.service import MAX_JSON_BYTES, MAX_UPLOAD_BYTES, check_image_bytes
from api.settlement import _can_read_roster, _Rest, load_report_inputs, load_year
from engine.converter import to_jpeg_bytes
from engine.settlement_export import build_settlement_report
from engine.settlement_pdf import DOC_TITLES, bank_data, evidence_data, handover_data, pick_evidence, render_pdf, report_data, signer

router = APIRouter(prefix="/api/v1", tags=["settlement"])

PDF_MEDIA_TYPE = "application/pdf"
MAX_PARALLEL_PDF = 2
MAX_PARALLEL_DOWNLOADS = 4
MAX_EVIDENCE_IMAGES = 60
MAX_PDF_ROWS = 5000  # Typst keeps the whole table in memory: +0.4 GB for 3,000 rows, +1.3 GB for 10,000
EVIDENCE_BUCKET = "receipt-images"
THUMB_SIDE, THUMB_QUALITY = 900, 72  # a 4-up cell is about 9 cm wide: 900 px is enough to read a receipt


class SettlementPdfRequest(BaseModel):
    doc_type: Literal["report", "handover", "bank", "evidence"]
    fiscal_year_id: int = Field(ge=1)
    date_from: date | None = None  # both default to the whole year; the handover sheet has no period
    date_to: date | None = None
    mode: Literal["public", "internal"] = "public"  # report only
    with_counterparty: bool = False  # bank only: names stay out of the data unless asked for
    exclude_ids: list[int] = Field(default_factory=list, max_length=200)  # evidence only: transactions left out of the sheet

    @model_validator(mode="after")
    def _ordered(self) -> "SettlementPdfRequest":
        if self.date_from and self.date_to and self.date_from > self.date_to:
            raise ValueError("date_from must not be after date_to")
        return self


def _slots(request: Request, name: str, size: int) -> asyncio.Semaphore:
    """A per-app semaphore (the lifespan creates jpeg_slots; the others are made on first use)."""
    slots = getattr(request.app.state, name, None)
    if slots is None:
        slots = asyncio.Semaphore(size)
        setattr(request.app.state, name, slots)
    return slots


async def _names(rest: _Rest, user_ids: set[str]) -> dict[str, str]:
    ids = sorted(u for u in user_ids if u)
    if not ids:
        return {}
    rows = await rest.get("profiles", user_id=f"in.({','.join(ids)})", select="user_id,full_name")
    return {r["user_id"]: r["full_name"] for r in rows}


async def _officers(rest: _Rest, year: dict[str, Any]) -> list[dict[str, str]]:
    """The signature boxes: the year's active officers, in the order of their roles."""
    members = await rest.all("memberships", fiscal_year_id=f"eq.{year['id']}", status="eq.active", select="id,user_id,role_id")
    roles = {r["id"]: r for r in await rest.all("org_roles", org_id=f"eq.{year['org_id']}", select="id,name,sort_order")}
    names = await _names(rest, {m["user_id"] for m in members})
    members = [m for m in members if m["role_id"] in roles]
    members.sort(key=lambda m: (roles[m["role_id"]]["sort_order"], m["id"]))
    return [signer(roles[m["role_id"]]["name"], names.get(m["user_id"], "")) for m in members]


async def _report(rest: _Rest, user: CurrentUser, year: dict[str, Any], body: SettlementPdfRequest, start: date, end: date) -> dict[str, Any]:
    inputs = await load_report_inputs(rest, user, year, body.mode)
    report = await run_in_threadpool(lambda: build_settlement_report(date_from=start, date_to=end, mode=body.mode, **inputs))
    return report_data(report, await _officers(rest, year))


async def _handover(rest: _Rest, year: dict[str, Any]) -> dict[str, Any]:
    cols = "id,status,closing_balance_krw,closing_note,missing_evidence_count,duplicate_suspect_count,unlinked_bank_row_count,bank_ending_balance_krw,balance_diff_krw,reported_bank_balance_krw,requested_by,requested_at,approved_by,approved_at"
    closings = await rest.get("fiscal_year_closings", fiscal_year_id=f"eq.{year['id']}", status="in.(closed,requested)", select=cols)
    if not closings:
        raise HTTPException(404, "No closing request for this fiscal year.")
    closing = next((c for c in closings if c["status"] == "closed"), closings[0])
    orgs = await rest.get("organizations", id=f"eq.{year['org_id']}", select="name")
    names = await _names(rest, {closing["requested_by"], closing.get("approved_by") or ""})
    return handover_data(orgs[0]["name"] if orgs else "", year, closing, names)


async def _bank(rest: _Rest, user: CurrentUser, year: dict[str, Any], body: SettlementPdfRequest, start: date, end: date) -> dict[str, Any]:
    if not await _can_read_roster(rest, user, year["org_id"]):
        raise HTTPException(403, "Not allowed to read the roster.")
    cols = "id,occurred_at,type_label,in_amount,out_amount,balance,transaction_id" + (",counterparty" if body.with_counterparty else "")
    lo, hi = f"{start}T00:00:00+09:00", f"{end + timedelta(days=1)}T00:00:00+09:00"  # the period in Korean time
    rows = await rest.all("bank_rows", org_id=f"eq.{year['org_id']}", select=cols, **{"and": f"(occurred_at.gte.{lo},occurred_at.lt.{hi})"})
    inputs = await load_report_inputs(rest, user, year, "public")  # the ledger's closing balance
    report = await run_in_threadpool(lambda: build_settlement_report(date_from=start, date_to=end, mode="public", **inputs))
    return bank_data(inputs["org_name"], year, start, end, rows, report.closing_balance, body.with_counterparty, await _officers(rest, year))


async def _thumb(request: Request, rest: _Rest, gate: asyncio.Semaphore, entry: dict[str, Any]) -> tuple[int, bytes | None, str]:
    async with gate:
        data = await rest.download(EVIDENCE_BUCKET, entry["evidence_path"], MAX_UPLOAD_BYTES)
        if data is None:
            return entry["id"], None, "내려받지 못함(없음·권한·10MB 초과)"
        try:
            check_image_bytes(data)
            async with _slots(request, "jpeg_slots", 2):
                return entry["id"], await run_in_threadpool(to_jpeg_bytes, data, max_side=THUMB_SIDE, quality=THUMB_QUALITY), ""
        except Exception:  # not an image, or truncated or hostile pixel data
            return entry["id"], None, "사진을 읽지 못함"


async def _evidence(request: Request, rest: _Rest, year: dict[str, Any], body: SettlementPdfRequest, start: date, end: date) -> tuple[dict[str, Any], dict[str, bytes]]:
    org_id = year["org_id"]
    categories = await rest.all("categories", org_id=f"eq.{org_id}", select="id,kind,name,student_fee,student_refund,event_fee")
    entries = await rest.all("ledger_entries", fiscal_year_id=f"eq.{year['id']}", kind="eq.expense", select="id,kind,category_id,occurred_on,amount,summary,counterparty,evidence_path")
    picked = pick_evidence(entries, categories, year, start, end, set(body.exclude_ids))
    if len(picked["images"]) > MAX_EVIDENCE_IMAGES:
        raise HTTPException(413, f"More than {MAX_EVIDENCE_IMAGES} receipt photos in the period: split the period.")
    gate = asyncio.Semaphore(MAX_PARALLEL_DOWNLOADS)
    done = await asyncio.gather(*(_thumb(request, rest, gate, e) for e in picked["images"]))
    orgs = await rest.get("organizations", id=f"eq.{org_id}", select="name")
    return evidence_data(
        orgs[0]["name"] if orgs else "", year, start, end, picked,
        {i: jpg for i, jpg, _ in done if jpg is not None}, {i: why for i, jpg, why in done if jpg is None},
    )


@router.post("/settlement/export-pdf", max_body_size=MAX_JSON_BYTES, dependencies=[rate_limit("settlement.export-pdf", 10, concurrent=1)])
async def export_settlement_pdf(
    body: SettlementPdfRequest,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
) -> Response:
    """One official A4 PDF. 404: no such year (or, for the handover sheet, no closing request). 422: the period is not
    inside the year. 403: the internal report or the bank sheet without the right to read the roster. 413: evidence
    sheet with more than MAX_EVIDENCE_IMAGES photos, or any document with more than MAX_PDF_ROWS rows."""
    rest = _Rest(request, user)
    async with _slots(request, "pdf_slots", MAX_PARALLEL_PDF):  # the whole request: an evidence sheet holds up to 60 photos in memory from the first download
        year = await load_year(rest, body.fiscal_year_id, body.date_from, body.date_to)
        start = body.date_from or date.fromisoformat(year["starts_on"])
        end = body.date_to or date.fromisoformat(year["ends_on"])
        images: dict[str, bytes] | None = None
        if body.doc_type == "report":
            data = await _report(rest, user, year, body, start, end)
        elif body.doc_type == "handover":
            data = await _handover(rest, year)
        elif body.doc_type == "bank":
            data = await _bank(rest, user, year, body, start, end)
        else:
            data, images = await _evidence(request, rest, year, body, start, end)
        if sum(len(v) for v in data.values() if isinstance(v, list)) > MAX_PDF_ROWS:
            raise HTTPException(413, f"More than {MAX_PDF_ROWS} rows in the document: split the period.")
        content = await run_in_threadpool(render_pdf, data, images)
    stem = f"settlement_{body.doc_type}_{year['year']}"
    korean = f"{DOC_TITLES[body.doc_type]}_{year['year']}"
    if body.doc_type != "handover":
        stem += f"_{start:%Y%m%d}_{end:%Y%m%d}"
        korean += f"_{start:%Y%m%d}_{end:%Y%m%d}"
    if body.doc_type == "report":
        stem += f"_{body.mode}"
        korean += "_내부용" if body.mode == "internal" else "_공개용"
    return Response(
        content,
        media_type=PDF_MEDIA_TYPE,
        headers={
            "Cache-Control": "no-store",
            "Content-Disposition": f"attachment; filename=\"{stem}.pdf\"; filename*=UTF-8''{quote(korean)}.pdf",
        },
    )
