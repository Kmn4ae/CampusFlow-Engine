from dataclasses import dataclass


@dataclass(slots=True)
class EngineConfig:
    """Configuration for the receipt OCR engine."""

    lang: str = "korean"
    ocr_version: str | None = None
    use_doc_orientation_classify: bool = False
    use_doc_unwarping: bool = False
    auto_retry_unwarping: bool = True
    use_textline_orientation: bool = False
    return_word_box: bool = False  # off: _extract_tokens_and_polys never reads word boxes, so computing them is wasted
    text_det_thresh: float = 0.25
    text_det_box_thresh: float = 0.45
    text_det_unclip_ratio: float = 1.6
    # Dedupe/stitch overlapping detector boxes (large glyphs split into several boxes); False = raw boxes.
    merge_overlapping_boxes: bool = True
    max_image_side: int = 1600
    min_image_side: int = 250
    blur_threshold: float = 120.0
    auto_crop_receipt: bool = True
    normalize_lighting: bool = True
    enhance_contrast: bool = False
    pdf_dpi: int = 200
    line_y_tolerance_ratio: float = 0.48
    low_confidence_threshold: float = 0.80
    enable_normalizer: bool = True
    catalog_db_path: str = "~/.campusflow/catalog.db"
    storage_bucket: str = "receipt-images"
    upload_receipt_images: bool = True
