from typing import TYPE_CHECKING, Any

from .config import EngineConfig
from .parser import ReceiptParser
from .schemas import LineItem, OcrLine, OcrToken, ReceiptData, ReceiptValidation

if TYPE_CHECKING:
    from pathlib import Path
    from .converter import load_images
    from .exporter import export_excel
    from .ocr_paddle import PaddleOcrBackend


class ReceiptOcrEngine:
    """High-level stateless facade for receipt OCR and settlement extraction."""

    def __init__(self, config: EngineConfig | None = None) -> None:
        from .ocr_paddle import PaddleOcrBackend

        self.config = config or EngineConfig()
        self.backend = PaddleOcrBackend(self.config)
        self.parser = ReceiptParser(
            low_confidence_threshold=self.config.low_confidence_threshold
        )

    def process(self, source: "str | Path | bytes") -> ReceiptData:
        from .converter import load_images

        pages = load_images(
            source,
            max_side=self.config.max_image_side,
            pdf_dpi=self.config.pdf_dpi,
            auto_crop_receipt=self.config.auto_crop_receipt,
            normalize_lighting=self.config.normalize_lighting,
            enhance_contrast=self.config.enhance_contrast,
        )
        lines = self.backend.recognize_pages(pages)
        return self.parser.parse(lines)


def __getattr__(name: str) -> Any:
    if name == "load_images":
        from .converter import load_images

        return load_images
    if name == "export_excel":
        from .exporter import export_excel

        return export_excel
    if name == "PaddleOcrBackend":
        from .ocr_paddle import PaddleOcrBackend

        return PaddleOcrBackend
    raise AttributeError(f"module 'engine' has no attribute {name!r}")


__all__ = [
    "EngineConfig",
    "LineItem",
    "OcrLine",
    "OcrToken",
    "PaddleOcrBackend",
    "ReceiptData",
    "ReceiptOcrEngine",
    "ReceiptParser",
    "ReceiptValidation",
    "export_excel",
    "load_images",
]
