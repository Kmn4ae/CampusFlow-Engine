"""Per-request wiring for the receipt API: user-scoped Supabase stores and upload/OCR helpers."""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass
from io import BytesIO

import pypdfium2 as pdfium
from fastapi import Depends, HTTPException, Request
from fastapi.concurrency import run_in_threadpool

from PIL import Image

from api.auth import CurrentUser, get_current_user
from api.engine_utils import read_form
from engine.config import EngineConfig
from engine.converter import to_jpeg_bytes  # importing it also registers the HEIC reader for Image.open
from engine.schemas import ReceiptData
from engine.supabase_store import SupabaseCatalogStore, SupabaseReceiptStore, SupabaseStorageStore

MAX_UPLOAD_BYTES = 10 * 1024 * 1024
MAX_JSON_BYTES = 64 * 1024  # max_body_size of every JSON route: FastAPI reads the body into memory before it checks the token
MAX_PDF_PAGES = 10
MAX_DECODED_PIXELS = 25_000_000
MAX_PARALLEL_JPEG = 2  # a 25 MP photo peaks at ~100-200 MB to convert (HEIC ~340 MB: libheif's own buffers); this bounds /images/to-jpeg memory
_PDF_SCALE = EngineConfig().pdf_dpi / 72  # EngineConfig is slots=True: the default only exists on an instance


@dataclass
class UserStores:
    """Stores acting with the caller's own JWT (RLS applies)."""

    catalog_read: SupabaseCatalogStore
    receipts: SupabaseReceiptStore
    storage: SupabaseStorageStore

    def close(self) -> None:
        for store in (self.catalog_read, self.receipts, self.storage):
            store.close()


def get_user_stores(request: Request, user: CurrentUser = Depends(get_current_user)) -> Iterator[UserStores]:
    s = request.app.state.settings
    token = user.access_token
    stores = UserStores(
        catalog_read=SupabaseCatalogStore(s.supabase_url, s.publishable_key, access_token=token),
        receipts=SupabaseReceiptStore(s.supabase_url, s.publishable_key, access_token=token),
        storage=SupabaseStorageStore(s.supabase_url, s.publishable_key, access_token=token),
    )
    try:
        yield stores
    finally:
        stores.close()


def _is_pdf(data: bytes) -> bool:
    return data.lstrip().startswith(b"%PDF")


def _check_pdf_budget(data: bytes) -> None:
    """400 if the PDF is corrupt or would decode past MAX_PDF_PAGES / MAX_DECODED_PIXELS (page sizes only, no rendering)."""
    try:
        pdf = pdfium.PdfDocument(data)
        try:
            pages = len(pdf)
            pixels = 0.0
            for i in range(min(pages, MAX_PDF_PAGES)):
                page = pdf[i]
                width, height = page.get_size()
                pixels += width * _PDF_SCALE * height * _PDF_SCALE
                page.close()
        finally:
            pdf.close()
    except pdfium.PdfiumError as exc:  # corrupt or hostile PDF
        raise HTTPException(400, "Unreadable or corrupt file.") from exc
    if pages > MAX_PDF_PAGES:
        raise HTTPException(400, f"PDF has more than {MAX_PDF_PAGES} pages.")
    if pixels > MAX_DECODED_PIXELS:
        raise HTTPException(400, f"File decodes to more than {MAX_DECODED_PIXELS:,} pixels.")


# Judged by content. MPO: a phone JPEG with a second picture inside (an HDR gain map, a portrait depth map)
IMAGE_FORMATS = frozenset({"JPEG", "MPO", "PNG", "WEBP", "HEIF"})


def check_image_bytes(data: bytes) -> None:
    """400 unless data is a JPEG/PNG/WebP/HEIC image within MAX_DECODED_PIXELS (header read only; no file name is
    involved, so none can be logged). PDFs are refused."""
    if _is_pdf(data):
        raise HTTPException(400, "PDF is not accepted here.")
    try:
        with Image.open(BytesIO(data)) as img:
            image_format, pixels = img.format, img.width * img.height
    except Exception:  # corrupt or hostile file
        raise HTTPException(400, "Unreadable or corrupt file.") from None
    if image_format not in IMAGE_FORMATS:
        raise HTTPException(400, "Unsupported image type (allowed: JPEG, PNG, WebP, HEIC).")
    if pixels > MAX_DECODED_PIXELS:
        raise HTTPException(400, f"File decodes to more than {MAX_DECODED_PIXELS:,} pixels.")


async def check_receipt_bytes(request: Request, data: bytes) -> None:
    """400 unless data is a PDF or an image that check_image_bytes accepts, within the decode budget."""
    if _is_pdf(data):
        # pdfium is not thread-safe: share ocr_lock with OCR rendering
        async with request.app.state.ocr_lock:
            await run_in_threadpool(_check_pdf_budget, data)
    else:
        check_image_bytes(data)  # header read only: cheap, no lock


async def run_ocr(request: Request, stores: UserStores, data: bytes, user_id: str) -> ReceiptData:
    """OCR in a worker thread; the shared OCR models allow one ocr_pass() at a time. The catalog and duplicate
    lookups after it are network calls: they run once the lock is released, so they never hold up another OCR."""

    def _ocr():
        engine = request.app.state.engine.scoped(
            catalog_store=stores.catalog_read, receipt_store=stores.receipts, storage_store=None
        )
        return engine, engine.ocr_pass(data)

    # asyncio.Lock: waiting requests queue on the event loop instead of each pinning a worker thread
    async with request.app.state.ocr_lock:
        engine, found = await run_in_threadpool(_ocr)
    return await run_in_threadpool(engine.postprocess, found, user_id=user_id)


async def jpeg_of(request: Request, data: bytes) -> bytes:
    """data as an upright JPEG (long side <= 2400 px), in memory, at most MAX_PARALLEL_JPEG conversions at a time."""
    async with request.app.state.jpeg_slots:
        try:
            return await run_in_threadpool(to_jpeg_bytes, data)
        except Exception:  # truncated or hostile pixel data that passed the header check
            raise HTTPException(400, "Unreadable or corrupt file.") from None
