from dataclasses import replace
from typing import TYPE_CHECKING, Any

from .catalog import CatalogItemEntry, CatalogStore, MerchantEntry, SQLiteCatalogStore
from .config import EngineConfig
from .normalizer import ReceiptNormalizer, jamo_similarity, to_jamo_sequence
from .parser import ReceiptParser, is_valid_korean_biz_number
from .schemas import LineItem, OcrLine, OcrToken, ReceiptData, ReceiptValidation
from .supabase_store import (
    SupabaseCatalogStore,
    SupabaseReceiptStore,
    get_supabase_credentials,
)

if TYPE_CHECKING:
    from pathlib import Path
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
    score += min(len(receipt.items), 20) * 2.0
    if receipt.items:
        avg_conf = sum(it.confidence for it in receipt.items) / len(receipt.items)
        score += avg_conf * 10.0
    return score


class ReceiptOcrEngine:
    """High-level stateless facade for receipt OCR and settlement extraction."""

    def __init__(
        self,
        config: EngineConfig | None = None,
        *,
        catalog_store: CatalogStore | None = None,
    ) -> None:
        from .ocr_paddle import PaddleOcrBackend

        self.config = config or EngineConfig()
        self.backend = PaddleOcrBackend(self.config)
        self._unwarp_backend: Any = None
        self.parser = ReceiptParser(
            low_confidence_threshold=self.config.low_confidence_threshold
        )
        self.catalog_store: CatalogStore | None = catalog_store
        self.receipt_store: SupabaseReceiptStore | None = None
        if self.catalog_store is None and self.config.enable_normalizer:
            creds = get_supabase_credentials()
            if creds is not None:
                self.catalog_store = SupabaseCatalogStore(creds[0], creds[1])
                self.receipt_store = SupabaseReceiptStore(creds[0], creds[1])
            else:
                self.catalog_store = SQLiteCatalogStore(self.config.catalog_db_path)
        self.normalizer = (
            ReceiptNormalizer(self.catalog_store)
            if (self.config.enable_normalizer and self.catalog_store is not None)
            else None
        )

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

    def process(self, source: "str | Path | bytes") -> ReceiptData:
        from .converter import _normalize_lighting_bgr, load_images, measure_sharpness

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

        lines = self.backend.recognize_pages(ocr_pages)
        receipt = self.parser.parse(lines)

        # 2-Pass automatic fallback: enable UVDoc unwarping only when Pass 1 looks incomplete
        if (
            self.config.auto_retry_unwarping
            and not self.config.use_doc_unwarping
            and self._needs_second_pass(receipt)
        ):
            try:
                retry_lines = self._get_unwarp_backend().recognize_pages(ocr_pages)
                retry_receipt = self.parser.parse(retry_lines)
                if _score_receipt(retry_receipt) > _score_receipt(receipt):
                    receipt = retry_receipt
            except Exception:
                pass

        # Apply catalog-backed normalization & suggestions (Tier 1 barcode -> Tier 2 merchant -> Tier 3 global)
        if self.normalizer is not None:
            self.normalizer.normalize(receipt)

        # Attach image quality diagnostics to validation
        if receipt.validation is not None:
            receipt.validation.blur_score = round(min_blur, 1) if min_blur is not None else None
            if is_too_small:
                receipt.validation.warnings.append(
                    f"Image resolution is very low (< {self.config.min_image_side}px); OCR accuracy may be degraded."
                )
            elif min_blur is not None and min_blur < self.config.blur_threshold:
                receipt.validation.warnings.append(
                    f"Image appears slightly blurry (sharpness={min_blur:.1f} < {self.config.blur_threshold:.0f}); please verify text."
                )

        return receipt

    def learn(self, receipt: ReceiptData, *, source_filename: str = "") -> int | None:
        """Store human-verified receipt details into catalog (and Supabase archive if configured)."""
        if self.normalizer is not None:
            self.normalizer.learn(receipt)
        if self.receipt_store is not None:
            return self.receipt_store.save_receipt(receipt, source_filename=source_filename)
        return None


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
    "CatalogItemEntry",
    "CatalogStore",
    "EngineConfig",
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
    "SQLiteCatalogStore",
    "SupabaseCatalogStore",
    "SupabaseReceiptStore",
    "export_excel",
    "get_supabase_credentials",
    "is_valid_korean_biz_number",
    "jamo_similarity",
    "load_images",
    "measure_sharpness",
    "to_jamo_sequence",
]
