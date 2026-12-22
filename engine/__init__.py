from copy import copy, deepcopy
from dataclasses import dataclass, replace
import hashlib
from pathlib import Path
from typing import TYPE_CHECKING, Any

from .catalog import AliasEntry, CatalogItemEntry, CatalogStore, MerchantEntry, SQLiteCatalogStore
from .config import EngineConfig
from .normalizer import ReceiptNormalizer, jamo_similarity, to_jamo_sequence
from .parser import (
    FORMAT_REJECT_MESSAGE,
    ReceiptParser,
    classify_receipt_format,
    is_valid_korean_biz_number,
)
from .schemas import LineItem, OcrLine, OcrToken, ReceiptData, ReceiptValidation, refresh_balance
from .supabase_store import (
    DuplicateMatch,
    SaveReceiptResult,
    SupabaseCatalogStore,
    SupabaseReceiptStore,
    SupabaseStorageStore,
    compute_file_hash,
    DUPLICATE_RACE_MESSAGE,
    FILE_CHANGED_MESSAGE,
    compute_receipt_fingerprint,
    get_supabase_credentials,
    read_source_bytes,
)

if TYPE_CHECKING:
    from .converter import load_images, measure_sharpness
    from .exporter import export_excel
    from .ocr_paddle import PaddleOcrBackend


def _score_receipt(receipt: ReceiptData) -> float:
    """Deterministic quality score used to pick the better pass in 2-Pass OCR."""
    score = 0.0
    val = receipt.validation
    if val and val.is_balanced:
        score += 100.0
    if val and val.tax_consistent:
        score += 20.0
    if val and val.business_number_valid:
        score += 15.0
    if receipt.total_amount is not None:
        score += 20.0
    if receipt.transaction_date:
        score += 10.0
    if receipt.merchant_name:
        score += 5.0
    if val and val.format_status == "pass":
        score += 30.0
    if receipt.approval_number:
        score += 15.0
    if receipt.representative:
        score += 5.0
    score += min(len(receipt.items), 20) * 2.0
    if receipt.items:
        avg_conf = sum(it.confidence for it in receipt.items) / len(receipt.items)
        score += avg_conf * 10.0
    return score


_EXT_BY_FORMAT = {"JPEG": ".jpg", "PNG": ".png", "WEBP": ".webp"}


def _image_format(raw: bytes) -> str:
    from io import BytesIO

    from PIL import Image

    try:
        with Image.open(BytesIO(raw)) as img:
            return img.format or ""
    except Exception:
        return ""


class ArchiveImageError(ValueError):
    """The photo to archive cannot be decoded (a HEIC whose header is fine but whose body is cut off, say)."""


def _archive_copy(source: "str | Path | bytes | None", filename: str, file_hash: str) -> tuple[bytes, str, str]:
    """(bytes, file name, SHA-256) to store for a receipt photo. An iPhone HEIC is stored as a JPEG, which a browser
    can show; the name and hash then describe the stored JPEG. receipt.file_hash stays the original's, so duplicate
    detection and the FILE_CHANGED check still speak about the file the user sent."""
    from .converter import is_heif, to_jpeg_bytes

    assert isinstance(source, (bytes, bytearray))  # learn() read the file once before any upload
    raw = bytes(source)
    if not is_heif(raw):
        if Path(filename).suffix.lower() in (".heic", ".heif"):
            # named like a HEIC but it is not one: name it by what it is, or the store labels it image/heic
            kind = ".pdf" if raw.lstrip().startswith(b"%PDF") else _EXT_BY_FORMAT.get(_image_format(raw), ".bin")
            filename = "receipt" + kind
        return raw, filename, file_hash
    try:
        jpeg = to_jpeg_bytes(raw)
    except MemoryError:
        raise  # a full server is not a corrupt photo: keep it a 500 instead of telling the user to re-upload
    except Exception:
        raise ArchiveImageError("Unreadable or corrupt image.") from None
    return jpeg, "receipt.jpg", hashlib.sha256(jpeg).hexdigest()


@dataclass(slots=True)
class OcrPass:
    """What ReceiptOcrEngine.ocr_pass() hands to postprocess(): the parsed receipt and the image facts it needs."""

    source: bytes
    receipt: ReceiptData
    min_blur: float | None
    is_too_small: bool
    is_blurry: bool
    image_quality_poor: bool


class ReceiptOcrEngine:
    """High-level stateless facade for receipt OCR and settlement extraction."""

    def __init__(
        self,
        config: EngineConfig | None = None,
        *,
        catalog_store: CatalogStore | None = None,
        receipt_store: SupabaseReceiptStore | None = None,
        storage_store: SupabaseStorageStore | None = None,
    ) -> None:
        from .ocr_paddle import PaddleOcrBackend

        self.config = config or EngineConfig()
        self.backend = PaddleOcrBackend(self.config)
        self._unwarp_backend: Any = None
        self.parser = ReceiptParser(
            low_confidence_threshold=self.config.low_confidence_threshold
        )
        self.catalog_store: CatalogStore | None = catalog_store
        self.receipt_store: SupabaseReceiptStore | None = receipt_store
        self.storage_store: SupabaseStorageStore | None = storage_store
        self._owned_stores: list[Any] = []
        if self.catalog_store is None and self.config.enable_normalizer:
            creds = get_supabase_credentials()
            if creds is not None:
                # No org_id: desktop and batch runs read the global seeds and teach the catalog nothing
                self.catalog_store = SupabaseCatalogStore(creds[0], creds[1])
                self._owned_stores.append(self.catalog_store)
                if self.receipt_store is None:
                    self.receipt_store = SupabaseReceiptStore(creds[0], creds[1])
                    self._owned_stores.append(self.receipt_store)
                if self.storage_store is None:
                    self.storage_store = SupabaseStorageStore(
                        creds[0],
                        creds[1],
                        bucket=self.config.storage_bucket,
                    )
                    self._owned_stores.append(self.storage_store)
            else:
                self.catalog_store = SQLiteCatalogStore(self.config.catalog_db_path)
                self._owned_stores.append(self.catalog_store)
        self.normalizer = (
            ReceiptNormalizer(self.catalog_store)
            if (self.config.enable_normalizer and self.catalog_store is not None)
            else None
        )

    def close(self) -> None:
        """Close HTTP/SQLite connections created by this engine (caller-injected stores stay open)."""
        stores = list(self._owned_stores)
        self._owned_stores.clear()
        for store in stores:
            if hasattr(store, "close"):
                try:
                    store.close()
                except Exception:
                    pass

    def scoped(
        self,
        *,
        catalog_store: CatalogStore | None,
        receipt_store: SupabaseReceiptStore | None,
        storage_store: SupabaseStorageStore | None,
    ) -> "ReceiptOcrEngine":
        """This engine's OCR models with other stores (e.g. one user's per API request), without reloading.

        The caller owns and closes the stores. With no catalog_store the clone neither normalizes nor
        learns the catalog. OCR models are shared: callers must not run two clones' process() at once.
        """
        if self.config.use_doc_unwarping or self.config.auto_retry_unwarping:
            self._get_unwarp_backend()  # load once here so clones reuse it instead of each loading its own
        clone = copy(self)
        clone.catalog_store, clone.receipt_store, clone.storage_store = catalog_store, receipt_store, storage_store
        clone._owned_stores = []
        clone.normalizer = ReceiptNormalizer(catalog_store) if catalog_store is not None else None
        return clone

    def __enter__(self) -> "ReceiptOcrEngine":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    @property
    def storage_backend_label(self) -> str:
        """Human-readable label describing the active persistence backend."""
        if self.receipt_store is not None:
            return "Supabase DB"
        if self.catalog_store is not None:
            return f"로컬 SQLite ({self.config.catalog_db_path})"
        return "저장소 비활성"

    def _get_unwarp_backend(self) -> Any:
        if self._unwarp_backend is None:
            from .ocr_paddle import PaddleOcrBackend

            unwarp_cfg = replace(self.config, use_doc_unwarping=True)
            self._unwarp_backend = PaddleOcrBackend(unwarp_cfg)
        return self._unwarp_backend

    def _needs_second_pass(self, receipt: ReceiptData) -> bool:
        val = receipt.validation
        if val is None:
            return True
        if not val.is_balanced or receipt.total_amount is None or not receipt.items:
            return True
        return False

    def _needs_lighting_retry(self, receipt: ReceiptData) -> bool:
        """True when lighting normalization may have washed out thin ink on a real receipt."""
        val = receipt.validation
        if val is None:
            return True
        if val.format_status == "pass" and val.is_balanced:
            return False
        has_receipt_signal = (
            receipt.total_amount is not None
            or bool(receipt.items)
            or bool(receipt.business_number)
            or val.format_status == "review"
        )
        return has_receipt_signal

    def process(self, source: "str | Path | bytes", *, user_id: str | None = None) -> ReceiptData:
        return self.postprocess(self.ocr_pass(source), user_id=user_id)

    def ocr_pass(self, source: "str | Path | bytes") -> OcrPass:
        """The half of process() that uses the shared OCR models and pdfium: callers that share one engine
        between threads hold their OCR lock around this and release it before postprocess()."""
        from .converter import _normalize_lighting_bgr, load_images, measure_sharpness

        # Read the file once: OCR and file_hash then describe the same bytes, which a later upload is
        # checked against (a second read could see a file replaced mid-OCR).
        source = read_source_bytes(source)

        # Load raw cropped/resized pages first so sharpness is measured accurately
        raw_pages = load_images(
            source,
            max_side=self.config.max_image_side,
            pdf_dpi=self.config.pdf_dpi,
            auto_crop_receipt=self.config.auto_crop_receipt,
            normalize_lighting=False,
            enhance_contrast=self.config.enhance_contrast,
        )

        blur_scores = [measure_sharpness(p) for p in raw_pages]
        min_blur = min(blur_scores) if blur_scores else None
        is_too_small = any(
            min(p.shape[0], p.shape[1]) < self.config.min_image_side for p in raw_pages
        )

        ocr_pages = (
            [_normalize_lighting_bgr(p) for p in raw_pages]
            if self.config.normalize_lighting
            else raw_pages
        )

        is_blurry = min_blur is not None and min_blur < self.config.blur_threshold
        image_quality_poor = is_too_small or is_blurry

        lines = self.backend.recognize_pages(ocr_pages)
        receipt = self.parser.parse(lines)
        classify_receipt_format(receipt, image_quality_poor=image_quality_poor)

        # Fast un-normalized retry: morphological lighting normalization can wash out thin thermal ink
        # (e.g., tightly-spaced approval numbers). Reuse the already-loaded backend on raw_pages and
        # keep it only when it strictly improves the receipt score.
        if self.config.normalize_lighting and self._needs_lighting_retry(receipt):
            raw_lines = self.backend.recognize_pages(raw_pages)
            raw_receipt = self.parser.parse(raw_lines)
            classify_receipt_format(raw_receipt, image_quality_poor=image_quality_poor)
            if _score_receipt(raw_receipt) > _score_receipt(receipt):
                receipt = raw_receipt

        # 2-Pass automatic fallback: enable UVDoc unwarping only when Pass 1 looks incomplete.
        # A reject on a good image is final, so it skips the slow retry. Any other receipt (including a
        # poor-image review) retries only when _needs_second_pass finds it unbalanced or missing total/items.
        is_rejected = receipt.validation is not None and receipt.validation.format_status == "reject"
        if (
            self.config.auto_retry_unwarping
            and not self.config.use_doc_unwarping
            and not is_rejected
            and self._needs_second_pass(receipt)
        ):
            try:
                retry_lines = self._get_unwarp_backend().recognize_pages(ocr_pages)
                retry_receipt = self.parser.parse(retry_lines)
                classify_receipt_format(retry_receipt, image_quality_poor=image_quality_poor)
                if _score_receipt(retry_receipt) > _score_receipt(receipt):
                    receipt = retry_receipt
            except Exception as exc:
                if receipt.validation is not None:
                    receipt.validation.warnings.append(
                        f"2차 구김 펴기 인식 실패 ({type(exc).__name__}): 1차 인식 결과를 사용합니다."
                    )

        return OcrPass(source, receipt, min_blur, is_too_small, is_blurry, image_quality_poor)

    def postprocess(self, found: OcrPass, *, user_id: str | None = None) -> ReceiptData:
        """The half of process() that needs no OCR model: catalog normalization, hashes, the format gate and the
        duplicate lookup (network calls). Safe to run outside the OCR lock."""
        source, receipt, min_blur = found.source, found.receipt, found.min_blur
        is_too_small, is_blurry, image_quality_poor = found.is_too_small, found.is_blurry, found.image_quality_poor

        # Apply catalog-backed normalization & suggestions (Tier 1 barcode -> Tier 2 merchant -> Tier 3 global)
        if self.normalizer is not None:
            # Normalize a copy so a mid-way catalog failure can't leave half-applied edits
            # (e.g. merchant renamed but items untouched) on the receipt that may later be learned.
            candidate = deepcopy(receipt)
            try:
                self.normalizer.normalize(candidate)
                receipt = candidate
            except Exception as exc:  # catalog is best-effort; never break offline OCR
                if receipt.validation is not None:
                    # Exception type only: raw messages may carry request URLs / lookup params.
                    receipt.validation.warnings.append(
                        f"카탈로그 보정 실패 ({type(exc).__name__}): OCR 원본 결과를 그대로 사용합니다."
                    )

        # Compute file hash & semantic transaction fingerprint for duplicate detection
        receipt.file_hash = compute_file_hash(source)
        receipt.receipt_fingerprint = compute_receipt_fingerprint(
            receipt.business_number,
            receipt.transaction_date,
            receipt.total_amount,
            receipt.approval_number,
        )

        # Attach image quality diagnostics to validation
        if receipt.validation is not None:
            receipt.validation.blur_score = round(min_blur, 1) if min_blur is not None else None
            if is_too_small:
                receipt.validation.warnings.append(
                    f"Image resolution is very low (< {self.config.min_image_side}px); OCR accuracy may be degraded."
                )
            elif is_blurry:
                receipt.validation.warnings.append(
                    f"Image appears slightly blurry (sharpness={min_blur:.1f} < {self.config.blur_threshold:.0f}); please verify text."
                )
            # Re-run the format gate after catalog normalization (it may fill the store name): a missing
            # field on a poor image may be an OCR miss, so it goes to review instead of reject.
            receipt.validation.image_quality_poor = image_quality_poor
            classify_receipt_format(receipt, image_quality_poor=image_quality_poor)

        # Check Supabase for existing duplicate receipt (best-effort; never breaks offline OCR)
        if self.receipt_store is not None and (receipt.file_hash or receipt.receipt_fingerprint):
            try:
                dup = self.receipt_store.find_duplicate(
                    file_hash=receipt.file_hash,
                    receipt_fingerprint=receipt.receipt_fingerprint,
                    user_id=user_id,
                )
            except Exception:
                dup = None
            if dup is not None:
                receipt.duplicate_of_id = dup.receipt_id
                receipt.duplicate_reason = dup.match_type
                receipt.image_path = dup.image_path
                if receipt.validation is not None:
                    reason_label = "동일 파일 해시" if dup.match_type == "file_hash" else "동일 거래 정보"
                    receipt.validation.warnings.append(
                        f"중복 영수증 감지 ({reason_label}, 기존 DB id={dup.receipt_id})."
                    )

        return receipt

    def learn(
        self,
        receipt: ReceiptData,
        *,
        source_filename: str = "",
        source_file: "str | Path | bytes | None" = None,
        user_id: str | None = None,
        upload_image: bool | None = None,
        allow_duplicate: bool = False,
        update_if_duplicate: bool = False,
        save_receipt: bool = True,
    ) -> SaveReceiptResult | None:
        """Store human-verified receipt into catalog/aliases and Supabase DB/Storage.

        save_receipt=False learns catalog/alias corrections only.
        """
        will_store = save_receipt and self.receipt_store is not None
        should_upload = (
            will_store
            and (self.config.upload_receipt_images if upload_image is None else upload_image)
            and source_file is not None
            and self.storage_store is not None
        )
        archived: tuple[bytes, str, str] | None = None
        if should_upload:
            # Snapshot the file now and check it against the OCR-time hash before any catalog write,
            # so a changed file is refused cleanly and exactly these bytes are archived.
            if not source_filename and not isinstance(source_file, (bytes, bytearray)):
                source_filename = Path(source_file).name
            source_file = read_source_bytes(source_file)
            snapshot_hash = hashlib.sha256(source_file).hexdigest()
            if receipt.file_hash and receipt.file_hash != snapshot_hash:
                raise ValueError(FILE_CHANGED_MESSAGE)
            receipt.file_hash = snapshot_hash
            # Decode before the catalog is taught: a photo that cannot be archived must change nothing
            archived = _archive_copy(source_file, source_filename, receipt.file_hash)
        elif source_file is not None and not receipt.file_hash:
            receipt.file_hash = compute_file_hash(source_file)
        receipt.receipt_fingerprint = compute_receipt_fingerprint(
            receipt.business_number,
            receipt.transaction_date,
            receipt.total_amount,
            receipt.approval_number,
        )

        if self.normalizer is not None:
            self.normalizer.learn(receipt)

        if not will_store or self.receipt_store is None:
            return None

        if not allow_duplicate:
            dup = self.receipt_store.find_duplicate(
                file_hash=receipt.file_hash,
                receipt_fingerprint=receipt.receipt_fingerprint,
                user_id=user_id,
            )
            # Skipping still keys the row by its approval, so a different sale is never matched to it. Done before
            # the image backfill: if another writer re-keyed the row since the match, it may be another sale's.
            if (
                dup is not None
                and dup.match_type == "fingerprint_legacy"
                and not update_if_duplicate
                and not self.receipt_store.promote_fingerprint(dup, receipt.approval_number, receipt.receipt_fingerprint)
            ):
                dup = self.receipt_store.find_duplicate(
                    file_hash=receipt.file_hash,
                    receipt_fingerprint=receipt.receipt_fingerprint,
                    user_id=user_id,
                )
                if (
                    dup is not None
                    and dup.match_type == "fingerprint_legacy"
                    and not self.receipt_store.promote_fingerprint(dup, receipt.approval_number, receipt.receipt_fingerprint)
                ):
                    # Lost the race twice: fail before any upload or write instead of skipping as another sale's duplicate
                    raise RuntimeError(DUPLICATE_RACE_MESSAGE)
            if dup is not None:
                receipt.duplicate_of_id = dup.receipt_id
                receipt.duplicate_reason = dup.match_type
                final_image = dup.image_path
                backfilled = False
                if archived is not None and not dup.image_path and self.storage_store is not None:
                    archive, archive_name, archive_hash = archived
                    final_image = self.storage_store.upload_receipt_file(
                        archive,
                        filename=archive_name,
                        file_hash=archive_hash,
                        user_id=user_id,
                    )
                    backfilled = True
                    if not update_if_duplicate:
                        self.receipt_store.update_image_path(dup.receipt_id, final_image)
                if update_if_duplicate:
                    self.receipt_store.update_receipt(
                        dup.receipt_id,
                        receipt,
                        source_filename=source_filename or None,
                        image_path=final_image or None,
                    )
                receipt.image_path = final_image
                return SaveReceiptResult(
                    receipt_id=dup.receipt_id,
                    is_duplicate=True,
                    duplicate_reason=dup.match_type,
                    image_path=final_image,
                    image_backfilled=backfilled,
                    updated_existing=update_if_duplicate,
                )

        uploaded_path = receipt.image_path
        if archived is not None and self.storage_store is not None:
            archive, archive_name, archive_hash = archived
            uploaded_path = self.storage_store.upload_receipt_file(
                archive,
                filename=archive_name,
                file_hash=archive_hash,
                user_id=user_id,
            )
            receipt.image_path = uploaded_path

        receipt_id = self.receipt_store.save_receipt(
            receipt,
            source_filename=source_filename,
            user_id=user_id,
            file_hash=receipt.file_hash,
            image_path=uploaded_path,
        )
        return SaveReceiptResult(
            receipt_id=receipt_id,
            is_duplicate=False,
            image_path=uploaded_path,
        )


def __getattr__(name: str) -> Any:
    if name == "load_images":
        from .converter import load_images

        return load_images
    if name == "measure_sharpness":
        from .converter import measure_sharpness

        return measure_sharpness
    if name == "export_excel":
        from .exporter import export_excel

        return export_excel
    if name == "PaddleOcrBackend":
        from .ocr_paddle import PaddleOcrBackend

        return PaddleOcrBackend
    raise AttributeError(f"module 'engine' has no attribute {name!r}")


__all__ = [
    "AliasEntry",
    "ArchiveImageError",
    "CatalogItemEntry",
    "CatalogStore",
    "DuplicateMatch",
    "EngineConfig",
    "FORMAT_REJECT_MESSAGE",
    "LineItem",
    "MerchantEntry",
    "OcrLine",
    "OcrToken",
    "PaddleOcrBackend",
    "ReceiptData",
    "ReceiptNormalizer",
    "ReceiptOcrEngine",
    "ReceiptParser",
    "ReceiptValidation",
    "refresh_balance",
    "classify_receipt_format",
    "SQLiteCatalogStore",
    "SaveReceiptResult",
    "SupabaseCatalogStore",
    "SupabaseReceiptStore",
    "SupabaseStorageStore",
    "compute_file_hash",
    "compute_receipt_fingerprint",
    "export_excel",
    "get_supabase_credentials",
    "is_valid_korean_biz_number",
    "jamo_similarity",
    "load_images",
    "measure_sharpness",
    "to_jamo_sequence",
]
