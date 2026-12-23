"""Receipt OCR and photo conversion. Nothing is stored; the caller always comes from the verified token."""

from __future__ import annotations

from fastapi import APIRouter, Depends, HTTPException, Request, Response

from api.auth import CurrentUser, require_active_officer
from api.schemas import ReceiptOut, receipt_to_out
from api.bank import read_form
from api.ratelimit import rate_limit
from api.service import (
    MAX_UPLOAD_BYTES,
    check_image_bytes,
    check_receipt_bytes,
    get_catalog,
    jpeg_of,
    run_ocr,
)
from engine.supabase_store import SupabaseCatalogStore

router = APIRouter(prefix="/api/v1", tags=["receipts"])


async def _read_file(request: Request) -> bytes:
    """The multipart `file` of the body, in memory. Read here and not through a File(...) parameter: FastAPI would take
    the whole body before it runs the auth dependency."""
    try:
        data, _ = await read_form(request)
    except HTTPException as exc:
        if isinstance(exc.detail, dict):  # the bank parser's {code, line}: these endpoints answer with plain text
            raise HTTPException(exc.status_code, "Send one multipart file in the field 'file'.") from None
        raise
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    return data


_FILE_FIELD = {"type": "object", "required": ["file"], "properties": {"file": {"type": "string", "format": "binary"}}}


@router.post(
    "/receipts/ocr",
    response_model=ReceiptOut,
    dependencies=[rate_limit("receipts.ocr", 10, concurrent=1)],
    # /docs cannot see a body that _read_file takes by itself
    openapi_extra={"requestBody": {"required": True, "content": {"multipart/form-data": {"schema": _FILE_FIELD}}}},
)
async def ocr_receipt(
    request: Request,
    org_id: int | None = None,
    user: CurrentUser = Depends(require_active_officer),
    catalog: SupabaseCatalogStore = Depends(get_catalog),
) -> ReceiptOut:
    """multipart `file`: a receipt photo or PDF. Nothing is stored or learned."""
    data = await _read_file(request)
    await check_receipt_bytes(request, data)
    catalog.org_id = org_id  # this org's names come before the global seeds; None: the seeds only
    return receipt_to_out(await run_ocr(request, catalog, data))


@router.post("/images/to-jpeg", dependencies=[rate_limit("images.to-jpeg", 30, concurrent=2)])
async def image_to_jpeg(
    request: Request,
    user: CurrentUser = Depends(require_active_officer),
) -> Response:
    """multipart `file`: a photo (HEIC from an iPhone, say) as a JPEG a browser can show. Memory only: the body is
    read without Starlette's temp-file spool, and neither the file nor its name is stored or logged."""
    data = await _read_file(request)
    check_image_bytes(data)
    return Response(await jpeg_of(request, data), media_type="image/jpeg", headers={"Cache-Control": "no-store"})
