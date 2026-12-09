"""Per-request wiring for the receipt API: user-scoped Supabase stores and upload/OCR helpers."""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import PurePath

from fastapi import Depends, HTTPException, Request, UploadFile
from fastapi.concurrency import run_in_threadpool

from api.auth import CurrentUser, get_current_user
from engine.schemas import ReceiptData
from engine.supabase_store import SupabaseCatalogStore, SupabaseReceiptStore, SupabaseStorageStore

MAX_UPLOAD_BYTES = 10 * 1024 * 1024
ALLOWED_EXTENSIONS = frozenset({".pdf", ".jpg", ".jpeg", ".png", ".webp"})


@dataclass
class UserStores:
    """Stores acting with the caller's own JWT (RLS applies); catalog_learn uses the secret key, if configured."""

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
    stores = UserStores(
        catalog_read=SupabaseCatalogStore(s.supabase_url, s.publishable_key, access_token=token),
        receipts=SupabaseReceiptStore(s.supabase_url, s.publishable_key, access_token=token),
        storage=SupabaseStorageStore(s.supabase_url, s.publishable_key, access_token=token),
        catalog_learn=SupabaseCatalogStore(s.supabase_url, s.secret_key) if s.secret_key else None,
    )
    try:
        yield stores
    finally:
        stores.close()


async def read_upload(file: UploadFile) -> bytes:
    """Validated bytes of an upload (extension allow-list, at most MAX_UPLOAD_BYTES)."""
    if PurePath(file.filename or "").suffix.lower() not in ALLOWED_EXTENSIONS:
        raise HTTPException(400, f"Unsupported file type (allowed: {', '.join(sorted(ALLOWED_EXTENSIONS))}).")
    data = await file.read(MAX_UPLOAD_BYTES + 1)
    if len(data) > MAX_UPLOAD_BYTES:
        raise HTTPException(413, f"File exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB.")
    return data


async def run_ocr(request: Request, stores: UserStores, data: bytes, user_id: str) -> ReceiptData:
    """OCR in a worker thread; the shared OCR models allow one process() at a time."""

    def _locked_process() -> ReceiptData:
        with request.app.state.ocr_lock:
            engine = request.app.state.engine.scoped(
                catalog_store=stores.catalog_read, receipt_store=stores.receipts, storage_store=None
            )
            return engine.process(data, user_id=user_id)

    return await run_in_threadpool(_locked_process)


async def run_learn(request: Request, stores: UserStores, receipt: ReceiptData, **kwargs):
    """engine.learn() in a worker thread, catalog-learning through the secret-key store (None: no catalog learning)."""

    def _learn():
        engine = request.app.state.engine.scoped(
            catalog_store=stores.catalog_learn, receipt_store=stores.receipts, storage_store=stores.storage
        )
        return engine.learn(receipt, **kwargs)

    return await run_in_threadpool(_learn)
