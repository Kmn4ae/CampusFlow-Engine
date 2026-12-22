"""Per-request wiring for the receipt API: user-scoped Supabase stores and upload/OCR helpers."""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass
from io import BytesIO
import logging
from pathlib import PurePath

import pypdfium2 as pdfium
from fastapi import Depends, HTTPException, Request, UploadFile
from fastapi.concurrency import run_in_threadpool

from PIL import Image

from api.auth import CurrentUser, get_current_user
from api.settlement import _can_read_roster, _Rest
from engine.config import EngineConfig
from engine.converter import to_jpeg_bytes  # importing it also registers the HEIC reader for Image.open
from engine.schemas import ReceiptData
from engine.supabase_store import SupabaseCatalogStore, SupabaseReceiptStore, SupabaseStorageStore

logger = logging.getLogger(__name__)

MAX_UPLOAD_BYTES = 10 * 1024 * 1024
ALLOWED_EXTENSIONS = frozenset({".pdf", ".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif"})
MAX_PDF_PAGES = 10
MAX_DECODED_PIXELS = 25_000_000
MAX_PARALLEL_JPEG = 2  # a 25 MP photo peaks at ~100-200 MB to convert (HEIC ~340 MB: libheif's own buffers); this bounds /images/to-jpeg memory
_PDF_SCALE = EngineConfig().pdf_dpi / 72  # EngineConfig is slots=True: the default only exists on an instance


@dataclass
class UserStores:
    """Stores acting with the caller's own JWT (RLS applies). catalog_learn is catalog_read, or None to learn nothing."""

    catalog_read: SupabaseCatalogStore
    receipts: SupabaseReceiptStore
    storage: SupabaseStorageStore
    catalog_learn: SupabaseCatalogStore | None = None

    def close(self) -> None:
        for store in (self.catalog_read, self.receipts, self.storage, self.catalog_learn):
            if store is not None:
                store.close()


def get_user_stores(request: Request, user: CurrentUser = Depends(get_current_user)) -> Iterator[UserStores]:
    s = request.app.state.settings
    token = user.access_token
    catalog = SupabaseCatalogStore(s.supabase_url, s.publishable_key, access_token=token)
    stores = UserStores(
        catalog_read=catalog,
        receipts=SupabaseReceiptStore(s.supabase_url, s.publishable_key, access_token=token),
        storage=SupabaseStorageStore(s.supabase_url, s.publishable_key, access_token=token),
        catalog_learn=catalog if s.catalog_learn_enabled else None,
    )
    try:
        yield stores
    finally:
        stores.close()


async def use_org_catalog(
    request: Request, user: CurrentUser, stores: UserStores, org_id: int | None, *, learning: bool
) -> None:
    """Point this request's catalog at org_id. Without one it reads the global seeds and learns nothing. A caller who is
    not a current officer of the org (RLS would refuse the writes, and the receipt with them) learns nothing either."""
    if org_id is None:
        stores.catalog_learn = None
        return
    stores.catalog_read.org_id = org_id  # catalog_learn is the same store
    if learning and stores.catalog_learn is not None and not await _can_read_roster(_Rest(request, user), user, org_id):
        logger.warning("catalog: learning skipped, user=%s is not a current officer of org=%s", user.user_id, org_id)
        stores.catalog_learn = None


def _is_pdf(data: bytes, suffix: str) -> bool:
    return suffix == ".pdf" or data.lstrip().startswith(b"%PDF")


def _check_decode_budget(data: bytes, suffix: str) -> None:
    """400 if the upload is corrupt or would decode past MAX_PDF_PAGES / MAX_DECODED_PIXELS (headers only)."""
    try:
        if _is_pdf(data, suffix):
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
            if pages > MAX_PDF_PAGES:
                raise HTTPException(400, f"PDF has more than {MAX_PDF_PAGES} pages.")
        else:
            with Image.open(BytesIO(data)) as img:
                pixels = img.width * img.height
    except HTTPException:
        raise
    except Exception:  # corrupt or hostile file (pdfium, PIL and decompression-bomb errors all land here)
        raise HTTPException(400, "Unreadable or corrupt file.") from None
    if pixels > MAX_DECODED_PIXELS:
        raise HTTPException(400, f"File decodes to more than {MAX_DECODED_PIXELS:,} pixels.")


IMAGE_FORMATS = frozenset({"JPEG", "PNG", "WEBP", "HEIF"})  # what the extension allow-list means, judged by content


def check_image_bytes(data: bytes) -> None:
    """400 unless data is a JPEG/PNG/WebP/HEIC image within MAX_DECODED_PIXELS (header read only; no file name is
    involved, so none can be logged). PDFs are refused."""
    if data.lstrip().startswith(b"%PDF"):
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


async def read_upload(file: UploadFile, request: Request) -> bytes:
    """Validated bytes of an upload (extension allow-list, MAX_UPLOAD_BYTES, decode budget)."""
    suffix = PurePath(file.filename or "").suffix.lower()
    if suffix not in ALLOWED_EXTENSIONS:
        raise HTTPException(400, f"Unsupported file type (allowed: {', '.join(sorted(ALLOWED_EXTENSIONS))}).")
    data = await file.read(MAX_UPLOAD_BYTES + 1)
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    if _is_pdf(data, suffix):
        # pdfium is not thread-safe: share ocr_lock with OCR rendering
        async with request.app.state.ocr_lock:
            await run_in_threadpool(_check_decode_budget, data, suffix)
    else:
        _check_decode_budget(data, suffix)  # PIL header read only: cheap, no lock
    return data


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


async def run_learn(request: Request, stores: UserStores, receipt: ReceiptData, **kwargs):
    """engine.learn() in a worker thread, catalog-learning with the caller's JWT (catalog_learn None: no learning)."""

    def _learn():
        engine = request.app.state.engine.scoped(
            catalog_store=stores.catalog_learn, receipt_store=stores.receipts, storage_store=stores.storage
        )
        return engine.learn(receipt, **kwargs)

    return await run_in_threadpool(_learn)
