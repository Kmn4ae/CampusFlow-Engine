from dataclasses import dataclass


@dataclass(slots=True)
class EngineConfig:
    """Configuration for the receipt OCR engine."""

    lang: str = "korean"
    ocr_version: str | None = None
    use_doc_orientation_classify: bool = True
    use_doc_unwarping: bool = False
    use_textline_orientation: bool = True
    return_word_box: bool = True
    max_image_side: int = 2000
    pdf_dpi: int = 200
    line_y_tolerance_ratio: float = 0.5
    low_confidence_threshold: float = 0.80
