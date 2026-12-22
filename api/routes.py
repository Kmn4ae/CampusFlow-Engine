"""Receipt OCR / query endpoints. The user id always comes from the verified token."""

from __future__ import annotations

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response

from api.auth import CurrentUser, get_current_user
from api.schemas import (
    ExportExcelRequest,
    ReceiptDetailOut,
    ReceiptOut,
    ReceiptSummaryOut,
    receipt_from_row,
    receipt_to_out,
)
from api.bank import read_form
from api.ratelimit import rate_limit
from api.service import (
    MAX_JSON_BYTES,
    MAX_UPLOAD_BYTES,
    UserStores,
    check_image_bytes,
    check_receipt_bytes,
    get_user_stores,
    jpeg_of,
    run_ocr,
)
from engine.exporter import export_excel

router = APIRouter(prefix="/api/v1", tags=["receipts"])

SIGNED_URL_TTL = 3600
XLSX_MEDIA_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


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
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> ReceiptOut:
    """multipart `file`: a receipt photo or PDF. Nothing is stored or learned."""
    data = await _read_file(request)
    await check_receipt_bytes(request, data)
    stores.catalog_read.org_id = org_id  # this org's names come before the global seeds; None: the seeds only
    return receipt_to_out(await run_ocr(request, stores, data, user.user_id))


@router.post("/images/to-jpeg", dependencies=[rate_limit("images.to-jpeg", 30, concurrent=2)])
async def image_to_jpeg(
    request: Request,
    user: CurrentUser = Depends(get_current_user),
) -> Response:
    """multipart `file`: a photo (HEIC from an iPhone, say) as a JPEG a browser can show. Memory only: the body is
    read without Starlette's temp-file spool, and neither the file nor its name is stored or logged."""
    data = await _read_file(request)
    check_image_bytes(data)
    return Response(await jpeg_of(request, data), media_type="image/jpeg", headers={"Cache-Control": "no-store"})


@router.get("/receipts", response_model=list[ReceiptSummaryOut])
def list_receipts(
    limit: int = Query(50, ge=1, le=100),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
):
    return stores.receipts.list_receipts(limit=limit, offset=offset)


@router.get("/receipts/{receipt_id}", response_model=ReceiptDetailOut)
def get_receipt(
    receipt_id: int,
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
):
    row = stores.receipts.get_receipt_with_items(receipt_id)
    if row is None:
        raise HTTPException(404, "Receipt not found.")
    return row


@router.delete("/receipts/{receipt_id}", status_code=204)
def delete_receipt(
    receipt_id: int,
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> Response:
    if not stores.receipts.delete_receipt(receipt_id):
        raise HTTPException(404, "Receipt not found.")
    return Response(status_code=204)


@router.get("/receipts/{receipt_id}/image-url")
def get_receipt_image_url(
    receipt_id: int,
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> dict[str, str | int]:
    row = stores.receipts.get_receipt_with_items(receipt_id)
    if row is None or not row.get("image_path"):
        raise HTTPException(404, "Receipt image not found.")
    try:
        url = stores.storage.create_signed_url(row["image_path"], expires_in=SIGNED_URL_TTL)
    except ValueError:  # a stored path that leaves the receipt folder
        raise HTTPException(404, "Receipt image not found.") from None
    return {"url": url, "expires_in": SIGNED_URL_TTL}


@router.post("/receipts/export-excel", max_body_size=MAX_JSON_BYTES)
def export_receipts_excel(
    body: ExportExcelRequest,
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> Response:
    rows = [stores.receipts.get_receipt_with_items(i) for i in body.receipt_ids]
    if any(row is None for row in rows):
        raise HTTPException(404, "Receipt not found.")
    content = export_excel([receipt_from_row(row) for row in rows if row is not None])
    return Response(
        content,
        media_type=XLSX_MEDIA_TYPE,
        headers={"Content-Disposition": 'attachment; filename="receipts.xlsx"'},
    )
