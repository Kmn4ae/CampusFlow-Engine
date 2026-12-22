"""Settlement export: `POST /api/v1/settlement/export-excel`.

Everything is read with the caller's own JWT and the publishable key, so Row Level Security decides what the caller may
see; the secret key is never used here. The internal report (students, payments, refunds, memos) is refused with 403
unless the caller can read the roster: RLS alone would hand over an empty sheet instead of an error. Nothing that was
read is logged or echoed in an error.
"""

from __future__ import annotations

from datetime import date
from typing import Any, Literal
from urllib.parse import quote

import httpx
from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel, Field, model_validator

from api.auth import ApiSettings, CurrentUser, get_current_user
from api.ratelimit import rate_limit
from api.service import MAX_JSON_BYTES
from engine.settlement_excel import render_settlement_excel
from engine.settlement_export import RosterInput, build_settlement_report

router = APIRouter(prefix="/api/v1", tags=["settlement"])

XLSX_MEDIA_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
PAGE = 1000  # PostgREST's default max-rows


class SettlementExportRequest(BaseModel):
    fiscal_year_id: int = Field(ge=1)
    date_from: date
    date_to: date
    mode: Literal["public", "internal"] = "public"

    @model_validator(mode="after")
    def _ordered(self) -> "SettlementExportRequest":
        if self.date_from > self.date_to:
            raise ValueError("date_from must not be after date_to")
        return self


class _Rest:
    """PostgREST reads as the caller. Errors raise httpx.HTTPStatusError, which app.py maps without echoing the body."""

    def __init__(self, request: Request, user: CurrentUser) -> None:
        settings: ApiSettings = request.app.state.settings
        self._http: httpx.AsyncClient = request.app.state.http
        self._base = settings.supabase_url.rstrip("/") + "/rest/v1/"
        self._headers = {"apikey": settings.publishable_key, "Authorization": f"Bearer {user.access_token}"}

    async def get(self, table: str, **params: str) -> list[dict[str, Any]]:
        resp = await self._http.get(self._base + table, params=params, headers=self._headers)
        resp.raise_for_status()
        data = resp.json()
        return data if isinstance(data, list) else []

    async def all(self, table: str, **params: str) -> list[dict[str, Any]]:
        """Every row, in id order, a page at a time by key (id > the last id seen), not by offset: an approved row that
        leaves ledger_entries between two requests (replaced, voided) would shift every later offset and skip a row.
        The end is an empty page, never a short one: a server whose max-rows is below PAGE returns short pages.
        shortcut: the tables are read one after another, not in one snapshot; a row approved meanwhile can be in one
        table and not yet in another. Upgrade: a repeatable-read RPC if exports ever run during busy approval hours."""
        rows: list[dict[str, Any]] = []
        last = 0
        while True:
            resp = await self._http.get(self._base + table, params={**params, "order": "id.asc", "id": f"gt.{last}", "limit": str(PAGE)}, headers=self._headers)
            resp.raise_for_status()
            page = resp.json()
            if not isinstance(page, list) or not page:
                return rows
            rows += page
            last = page[-1]["id"]


    async def download(self, bucket: str, path: str, limit: int) -> bytes | None:
        """A Storage object as the caller (RLS decides), at most `limit` bytes. None: missing, not allowed, an unsafe
        path, or longer than limit (it is not read to the end)."""
        if not path or ".." in path.split("/") or any(c in path for c in "?#\\"):
            return None
        url = self._base.removesuffix("/rest/v1/") + f"/storage/v1/object/authenticated/{bucket}/{quote(path)}"
        async with self._http.stream("GET", url, headers=self._headers) as resp:
            if resp.status_code in (400, 403, 404):
                return None
            resp.raise_for_status()
            data = bytearray()
            async for chunk in resp.aiter_bytes():
                data += chunk
                if len(data) > limit:
                    return None
            return bytes(data)


async def _can_read_roster(rest: _Rest, user: CurrentUser, org_id: int) -> bool:
    """private.can_read_roster(org), which PostgREST cannot call: an active membership in an open or pending year."""
    years = await rest.get("fiscal_years", org_id=f"eq.{org_id}", status="in.(open,pending)", select="id")
    if not years:
        return False
    ids = ",".join(str(y["id"]) for y in years)
    mine = await rest.get("memberships", user_id=f"eq.{user.user_id}", status="eq.active", fiscal_year_id=f"in.({ids})", select="id", limit="1")
    return bool(mine)


def _ledger_cols(internal: bool) -> str:
    cols = "id,kind,category_id,event_id,occurred_on,amount,summary,counterparty,prior_year_correction,evidence_path"
    return cols + ",memo" if internal else cols  # a public report never asks for the memo


async def _load_roster(rest: _Rest, org_id: int, categories: list[dict[str, Any]]) -> RosterInput:
    def category(flag: str) -> int | None:
        return next((c["id"] for c in categories if c.get(flag)), None)

    async def entries(kind: str, cat: int | None, cols: str) -> list[dict[str, Any]]:
        if cat is None:
            return []
        return await rest.all("ledger_entries", org_id=f"eq.{org_id}", kind=f"eq.{kind}", category_id=f"eq.{cat}", select=cols)

    org = f"eq.{org_id}"
    return RosterInput(
        students=await rest.all("students", org_id=org, select="id,student_no,name,status,cohort,entry_type"),
        cohort_fees=await rest.all("cohort_fees", org_id=org, select="id,cohort,amount"),
        payments=await rest.all("student_payments", org_id=org, select="id,student_id,source,transaction_id,amount"),
        fee_entries=await entries("income", category("student_fee"), "id"),
        refunds=await rest.all(
            "student_refunds",
            org_id=org,
            select="id,student_id,transaction_id,reason,consumed_semesters,deducted_items,applied_rate,calculated_amount,applied_rule_snapshot",
        ),
        refund_entries=await entries("expense", category("student_refund"), "id,amount,occurred_on"),
    )


async def load_year(rest: _Rest, fiscal_year_id: int, date_from: date | None, date_to: date | None) -> dict[str, Any]:
    """The fiscal year row (404 when the caller cannot see it) and 422 when the period is not inside it."""
    years = await rest.get("fiscal_years", id=f"eq.{fiscal_year_id}", select="id,org_id,year,cabinet_name,starts_on,ends_on")
    if not years:
        raise HTTPException(404, "Fiscal year not found.")
    year = years[0]
    first, last = date.fromisoformat(year["starts_on"]), date.fromisoformat(year["ends_on"])
    if any(d is not None and not first <= d <= last for d in (date_from, date_to)):  # each date, for a period given by one end only
        raise HTTPException(422, "The period must be inside the fiscal year.")
    return year


async def load_report_inputs(rest: _Rest, user: CurrentUser, year: dict[str, Any], mode: str) -> dict[str, Any]:
    """Keyword arguments of build_settlement_report() other than the period and mode. 403: mode "internal" without the
    right to read the roster. A public report never reads a personal table or a memo."""
    internal = mode == "internal"
    org_id = year["org_id"]
    if internal and not await _can_read_roster(rest, user, org_id):
        raise HTTPException(403, "Not allowed to read the roster.")
    orgs = await rest.get("organizations", id=f"eq.{org_id}", select="name")
    categories = await rest.all("categories", org_id=f"eq.{org_id}", select="id,kind,name,student_fee,student_refund,event_fee")
    events = await rest.all("events", fiscal_year_id=f"eq.{year['id']}", select="id,name")
    entries = await rest.all("ledger_entries", fiscal_year_id=f"eq.{year['id']}", select=_ledger_cols(internal))
    roster = await _load_roster(rest, org_id, categories) if internal else None
    return {"org_name": orgs[0]["name"] if orgs else "", "year": year, "categories": categories, "events": events, "entries": entries, "roster": roster}


@router.post("/settlement/export-excel", max_body_size=MAX_JSON_BYTES, dependencies=[rate_limit("settlement.export-excel", 10, concurrent=1)])
async def export_settlement_excel(
    body: SettlementExportRequest,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
) -> Response:
    """The period's settlement of one fiscal year as .xlsx. 404: no such year for the caller. 422: the period is not
    inside the year. 403: mode "internal" without the right to read the roster."""
    rest = _Rest(request, user)
    year = await load_year(rest, body.fiscal_year_id, body.date_from, body.date_to)
    inputs = await load_report_inputs(rest, user, year, body.mode)

    def render() -> bytes:  # CPU work (aggregation and the zip): off the event loop, like the OCR and PDF work
        return render_settlement_excel(
            build_settlement_report(date_from=body.date_from, date_to=body.date_to, mode=body.mode, **inputs)
        )

    content = await run_in_threadpool(render)
    stem = f"settlement_{year['year']}_{body.date_from:%Y%m%d}_{body.date_to:%Y%m%d}_{body.mode}"
    korean = f"결산_{year['year']}_{body.date_from:%Y%m%d}_{body.date_to:%Y%m%d}_{'내부용' if body.mode == 'internal' else '공개용'}"
    return Response(
        content,
        media_type=XLSX_MEDIA_TYPE,
        headers={
            "Cache-Control": "no-store",
            "Content-Disposition": f"attachment; filename=\"{stem}.xlsx\"; filename*=UTF-8''{quote(korean)}.xlsx",
        },
    )
