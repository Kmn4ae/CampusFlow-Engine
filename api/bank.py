"""Bank statement parsing: a KB 거래내역 PDF in, rows out. Memory only: the file, its password and the rows are never
stored or logged (no file name, no row text, no exception text), and the account number never leaves the parser."""

from __future__ import annotations

from collections.abc import AsyncGenerator, AsyncIterator
from dataclasses import asdict

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel
from starlette.datastructures import UploadFile
from starlette.formparsers import MultiPartException, MultiPartParser

from api.auth import CurrentUser, require_active_officer
from api.ratelimit import rate_limit
from api.service import MAX_UPLOAD_BYTES
from engine.bank_pdf import BankPdfError, parse_kb_pdf

router = APIRouter(prefix="/api/v1", tags=["bank"])


class BankRowOut(BaseModel):
    occurred_at: str  # "YYYY-MM-DD HH:MM:SS", Korean time as printed
    type_label: str
    counterparty: str
    remit_memo: str
    out_amount: int
    in_amount: int
    balance: int


class BankParseOut(BaseModel):
    rows: list[BankRowOut]  # oldest first


_FORM_OVERHEAD = 64 * 1024  # boundaries, the password field and headers around the file


class _MemoryForm(MultiPartParser):
    """Keeps the uploaded statement in memory: the default spools a file over 1 MB to a temp file on disk. The limit
    covers the whole body that _read_form lets through, so no accepted file reaches it."""

    spool_max_size = max_file_size = MAX_UPLOAD_BYTES + _FORM_OVERHEAD + 1  # max_file_size: the name before Starlette 0.43


async def _bounded(stream: AsyncIterator[bytes]) -> AsyncGenerator[bytes, None]:
    """The body as it arrives, refused once it passes the limit whatever Content-Length said."""
    seen = 0
    async for chunk in stream:
        seen += len(chunk)
        if seen > MAX_UPLOAD_BYTES + _FORM_OVERHEAD:
            raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
        yield chunk


async def _read_form(request: Request) -> tuple[bytes, str | None]:
    """The PDF bytes and the optional password of a multipart body, bounded before anything is buffered."""
    try:
        length = int(request.headers.get("content-length", ""))
    except ValueError:
        length = 0  # not sent (chunked upload): _bounded still stops the body at the limit
    if length > MAX_UPLOAD_BYTES + _FORM_OVERHEAD:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    try:
        form = await _MemoryForm(request.headers, _bounded(request.stream()), max_files=1, max_fields=2).parse()
    except MultiPartException:
        raise HTTPException(400, {"code": "bad_request", "line": None}) from None
    try:
        file, password = form.get("file"), form.get("password")
        if not isinstance(file, UploadFile):
            raise HTTPException(400, {"code": "bad_request", "line": None})
        data = await file.read()
        return data, password if isinstance(password, str) else None
    finally:
        await form.close()


read_form = _read_form  # also used by /receipts/ocr and /images/to-jpeg: one memory-only multipart reader


@router.post("/bank/parse-kb-pdf", response_model=BankParseOut, dependencies=[rate_limit("bank.parse-kb-pdf", 10, concurrent=1)])
async def parse_kb_statement(
    request: Request,
    response: Response,
    user: CurrentUser = Depends(require_active_officer),
) -> BankParseOut:
    """multipart: `file` (the PDF) and optional `password`, a body field, never the URL or a header.
    400 with detail {code, line}: password_required, password_wrong, bad_request, not_pdf, unreadable,
    too_many_pages, too_large, too_many_rows, layout, no_rows, row (a cell that is not a date or an amount), chain (balances
    do not follow)."""
    data, password = await _read_form(request)
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    if not data.lstrip().startswith(b"%PDF"):
        raise HTTPException(400, {"code": "not_pdf", "line": None})
    try:
        # pdfium is not thread-safe: share ocr_lock with OCR rendering
        async with request.app.state.ocr_lock:
            rows = await run_in_threadpool(parse_kb_pdf, data, password)
    except BankPdfError as e:
        raise HTTPException(400, {"code": e.code, "line": e.line}) from None
    response.headers["Cache-Control"] = "no-store"
    return BankParseOut(rows=[BankRowOut(**asdict(r)) for r in rows])
