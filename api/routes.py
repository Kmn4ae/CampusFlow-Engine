"""Receipt OCR / save / query endpoints. The user id always comes from the verified token."""

from __future__ import annotations

import hashlib
import hmac
import logging
from pathlib import PurePath

from fastapi import APIRouter, Depends, File, Form, HTTPException, Query, Request, Response, UploadFile
from pydantic import ValidationError

from api import ocr_token
from api.auth import CurrentUser, get_current_user
from api.schemas import (
    BatchFileOutcome,
    ConfirmReceiptRequest,
    ExportExcelRequest,
    ReceiptDetailOut,
    ReceiptOut,
    ReceiptSummaryOut,
    SaveResultOut,
    receipt_from_row,
    receipt_to_out,
)
from api.bank import read_form
from api.ratelimit import rate_limit
from api.service import (
    MAX_UPLOAD_BYTES,
    UserStores,
    check_image_bytes,
    get_user_stores,
    jpeg_of,
    read_upload,
    run_learn,
    run_ocr,
)
from engine import ArchiveImageError
from engine.exporter import export_excel
from engine.parser import classify_receipt_format
from engine.schemas import ReceiptData, refresh_balance
from engine.supabase_store import DUPLICATE_RACE_MESSAGE, FILE_CHANGED_MESSAGE

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/api/v1", tags=["receipts"])

MAX_BATCH_FILES = 20
MAX_BATCH_TOTAL_BYTES = 50 * 1024 * 1024
SIGNED_URL_TTL = 3600
XLSX_MEDIA_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _format_status(receipt: ReceiptData) -> str:
    status = receipt.validation.format_status if receipt.validation is not None else ""
    return status if status in ocr_token.FORMAT_STATUSES else "reject"  # an unknown verdict is never signed as acceptable


def _out_with_token(request: Request, user: CurrentUser, receipt: ReceiptData, data: bytes) -> ReceiptOut:
    """The receipt as the client sees it, signed (when OCR_TOKEN_SECRET is set) so /receipts/confirm can tell it came from here."""
    out = receipt_to_out(receipt)
    secret = request.app.state.settings.ocr_token_secret
    if secret:
        out.ocr_token = ocr_token.issue(
            secret,
            user_id=user.user_id,
            file_hash=hashlib.sha256(data).hexdigest(),  # of the bytes we read, the same value /confirm recomputes
            format_status=_format_status(receipt),
            total_amount=receipt.total_amount,
            business_number=receipt.business_number,
            transaction_date=receipt.transaction_date,
        )
    return out


@router.post("/receipts/ocr", response_model=ReceiptOut, dependencies=[rate_limit("receipts.ocr", 10, concurrent=1)])
async def ocr_receipt(
    request: Request,
    file: UploadFile = File(...),
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> ReceiptOut:
    data = await read_upload(file, request)
    return _out_with_token(request, user, await run_ocr(request, stores, data, user.user_id), data)


@router.post("/images/to-jpeg", dependencies=[rate_limit("images.to-jpeg", 30, concurrent=2)])
async def image_to_jpeg(
    request: Request,
    user: CurrentUser = Depends(get_current_user),
) -> Response:
    """multipart `file`: a photo (HEIC from an iPhone, say) as a JPEG a browser can show. Memory only: the body is
    read without Starlette's temp-file spool, and neither the file nor its name is stored or logged."""
    try:
        data, _ = await read_form(request)
    except HTTPException as exc:
        if isinstance(exc.detail, dict):  # the bank parser's {code, line}: this endpoint answers with plain text
            raise HTTPException(exc.status_code, "Send one multipart file in the field 'file'.") from None
        raise
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    check_image_bytes(data)
    return Response(await jpeg_of(request, data), media_type="image/jpeg", headers={"Cache-Control": "no-store"})


@router.post("/receipts/batch", response_model=list[BatchFileOutcome], dependencies=[rate_limit("receipts.batch", 3, concurrent=1)])
async def batch_receipts(
    request: Request,
    files: list[UploadFile] = File(...),
    auto_save: bool = False,
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> list[BatchFileOutcome]:
    if len(files) > MAX_BATCH_FILES:
        raise HTTPException(400, f"At most {MAX_BATCH_FILES} files per request.")
    # Read every file before the first OCR or save: a batch over the total limit is refused whole, not half-processed
    uploads: list[tuple[str, bytes | str]] = []  # a file's bytes, or its error text (not the exception: its traceback would keep the upload buffer alive)
    total = 0
    for f in files:
        try:
            data = await read_upload(f, request)
        except HTTPException as exc:
            uploads.append((f.filename or "", str(exc.detail)))
            continue
        total += len(data)
        if total > MAX_BATCH_TOTAL_BYTES:
            raise HTTPException(413, "Batch upload exceeds 50 MB total limit.")
        uploads.append((f.filename or "", data))
    outcomes: list[BatchFileOutcome] = []
    for name, data in uploads:
        if isinstance(data, str):
            outcomes.append(BatchFileOutcome(filename=name, status="error", error=data))
            continue
        try:
            receipt = await run_ocr(request, stores, data, user.user_id)
            out = _out_with_token(request, user, receipt, data)
            if receipt.duplicate_of_id is not None:
                outcomes.append(
                    BatchFileOutcome(filename=name, status="duplicate", receipt=out, duplicate_of_id=receipt.duplicate_of_id)
                )
                continue
            receipt_id = None
            val = receipt.validation
            if auto_save and not (val is not None and val.is_balanced and val.format_status == "pass"):
                # Only balanced receipts that pass the format check are saved unreviewed; "review" ones need a person's look first
                outcomes.append(BatchFileOutcome(filename=name, status="skipped", receipt=out))
                continue
            if auto_save:
                saved = await run_learn(
                    request, stores, receipt, source_filename=name, source_file=data, user_id=user.user_id, upload_image=True
                )
                receipt_id = saved.receipt_id if saved else None
                if saved and saved.is_duplicate:
                    outcomes.append(
                        BatchFileOutcome(
                            filename=name, status="duplicate", receipt=out, receipt_id=receipt_id, duplicate_of_id=receipt_id
                        )
                    )
                    continue
            outcomes.append(BatchFileOutcome(filename=name, status="ok", receipt=out, receipt_id=receipt_id))
        except Exception:  # one bad file must not fail the batch; details stay in the log, not the response
            logger.exception("batch: processing failed for %r", PurePath(name).name)
            outcomes.append(BatchFileOutcome(filename=name, status="error", error="Failed to process this file."))
    return outcomes


def _check_ocr_token(request: Request, user: CurrentUser, req: ConfirmReceiptRequest, data: bytes | None) -> dict | None:
    """The verified token claims for this confirm. A token that does not verify, or was issued for another file, is
    403 when OCR_TOKEN_ENFORCE is on and only a warning in the log when it is off (then None). Also logs which of the
    three edited fields differ from what OCR read: field names only, never the values."""
    settings = request.app.state.settings
    if not settings.ocr_token_secret and not settings.ocr_token_enforce:
        return None  # tokens are not in use at all
    try:
        claims = ocr_token.verify(settings.ocr_token_secret, req.ocr_token, user_id=user.user_id)
        file_hash = hashlib.sha256(data).hexdigest() if data is not None else req.receipt.file_hash
        if not file_hash or not hmac.compare_digest(file_hash.encode(), claims["fh"].encode()):
            raise ocr_token.OcrTokenError("file")
    except ocr_token.OcrTokenError as exc:
        if settings.ocr_token_enforce:
            raise HTTPException(403, "OCR token is missing, invalid or expired. Read the receipt again.") from None
        logger.warning("confirm: OCR token not accepted (%s) user=%s", exc.reason, user.user_id)
        return None
    sent = req.receipt
    edited = [
        field
        for field, claim, value in (
            ("total_amount", claims.get("ta"), sent.total_amount),
            ("business_number", claims.get("bn"), sent.business_number),
            ("transaction_date", claims.get("td"), sent.transaction_date),
        )
        if claim != value
    ]
    if edited:
        logger.info("confirm: ocr_edited=True user=%s jti=%s fields=%s", user.user_id, claims["jti"], ",".join(edited))
    return claims


@router.post("/receipts/confirm", response_model=SaveResultOut | None, dependencies=[rate_limit("receipts.confirm", 30)])
async def confirm_receipt(
    request: Request,
    payload: str = Form(...),
    file: UploadFile | None = File(None),
    user: CurrentUser = Depends(get_current_user),
    stores: UserStores = Depends(get_user_stores),
) -> SaveResultOut | None:
    try:
        req = ConfirmReceiptRequest.model_validate_json(payload)
    except ValidationError:
        raise HTTPException(422, "payload is not a valid ConfirmReceiptRequest JSON.") from None
    data = await read_upload(file, request) if file is not None else None
    claims = _check_ocr_token(request, user, req, data)
    receipt = req.receipt.to_receipt_data()
    refresh_balance(receipt)
    classify_receipt_format(receipt)
    filename = req.source_filename or (file.filename if file is not None and file.filename else "")

    # shortcut: with SUPABASE_SECRET_KEY set, any signed-in user's confirm teaches the shared catalog; add a
    # per-user catalog or a multi-user confirmation threshold before opening sign-up to untrusted users.
    if claims is not None and request.app.state.settings.ocr_token_enforce and claims["fs"] == "reject":
        # What the server read was rejected: correcting the fields in the request does not change that
        raise HTTPException(422, "Receipt format rejected when the file was read.")
    if receipt.validation is not None and receipt.validation.format_status == "reject":
        if not (req.learn_catalog_only and stores.catalog_learn is not None):
            raise HTTPException(422, "Receipt format rejected: " + "; ".join(receipt.validation.format_reasons))
        await run_learn(request, stores, receipt, source_filename=filename, source_file=data, user_id=user.user_id, save_receipt=False)
        return None

    try:
        saved = await run_learn(
            request,
            stores,
            receipt,
            source_filename=filename,
            source_file=data,
            user_id=user.user_id,
            upload_image=data is not None,
            update_if_duplicate=req.update_if_duplicate,
        )
    except ArchiveImageError:
        raise HTTPException(400, "Unreadable or corrupt file.") from None
    except (ValueError, RuntimeError) as exc:  # only learn()'s two retryable conflicts; anything else stays a 500
        if str(exc) not in (FILE_CHANGED_MESSAGE, DUPLICATE_RACE_MESSAGE):
            raise
        raise HTTPException(409, str(exc)) from None
    return SaveResultOut.model_validate(saved, from_attributes=True)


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


@router.post("/receipts/export-excel")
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
