from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    import numpy as np

from .config import EngineConfig
from .schemas import BoundingBox, OcrLine, OcrToken


def group_tokens_into_lines(
    tokens: list[OcrToken],
    *,
    y_tolerance_ratio: float = 0.5,
) -> list[OcrLine]:
    """Group OCR tokens into reading lines sorted top-to-bottom, left-to-right."""
    if not tokens:
        return []

    sorted_tokens = sorted(tokens, key=lambda t: (t.page, t.bbox.center_y, t.bbox.x1))
    lines: list[OcrLine] = []

    for token in sorted_tokens:
        if not lines or lines[-1].page != token.page:
            lines.append(OcrLine(tokens=[token], page=token.page))
            continue

        last_line = lines[-1]
        avg_height = sum(t.bbox.height for t in last_line.tokens) / len(last_line.tokens)
        line_center_y = sum(t.bbox.center_y for t in last_line.tokens) / len(last_line.tokens)
        tolerance = max(6.0, avg_height * y_tolerance_ratio)

        if abs(token.bbox.center_y - line_center_y) <= tolerance:
            last_line.tokens.append(token)
        else:
            last_line.tokens.sort(key=lambda t: t.bbox.x1)
            lines.append(OcrLine(tokens=[token], page=token.page))

    if lines:
        lines[-1].tokens.sort(key=lambda t: t.bbox.x1)

    return lines


def _extract_tokens_from_result(result: Any, page: int) -> list[OcrToken]:
    """Normalize PaddleOCR 3.x predict() or legacy list output into OcrTokens."""
    tokens: list[OcrToken] = []

    # PaddleOCR 3.x dict-like result
    if hasattr(result, "get") or isinstance(result, dict):
        texts = result.get("rec_texts") or []
        scores = result.get("rec_scores") or []
        polys = result.get("rec_polys") or result.get("dt_polys") or []
        for idx, text in enumerate(texts):
            cleaned = str(text).strip()
            if not cleaned:
                continue
            conf = float(scores[idx]) if idx < len(scores) else 0.0
            poly = polys[idx] if idx < len(polys) else [[0, 0], [0, 0], [0, 0], [0, 0]]
            tokens.append(
                OcrToken(
                    text=cleaned,
                    confidence=conf,
                    bbox=BoundingBox.from_polygon(poly),
                    page=page,
                )
            )
        return tokens

    # Legacy 2.x list output fallback: [[poly, (text, conf)], ...]
    if isinstance(result, list):
        for item in result:
            if not isinstance(item, (list, tuple)) or len(item) < 2:
                continue
            poly, text_info = item[0], item[1]
            if isinstance(text_info, (list, tuple)) and len(text_info) >= 2:
                cleaned = str(text_info[0]).strip()
                if cleaned:
                    tokens.append(
                        OcrToken(
                            text=cleaned,
                            confidence=float(text_info[1]),
                            bbox=BoundingBox.from_polygon(poly),
                            page=page,
                        )
                    )
    return tokens


class PaddleOcrBackend:
    """Lazy-loaded PaddleOCR 3.x wrapper suitable for worker reuse."""

    def __init__(self, config: EngineConfig | None = None) -> None:
        self.config = config or EngineConfig()
        self._ocr: Any = None

    def _get_client(self) -> Any:
        if self._ocr is None:
            from paddleocr import PaddleOCR

            kwargs: dict[str, Any] = {
                "lang": self.config.lang,
                "use_doc_orientation_classify": self.config.use_doc_orientation_classify,
                "use_doc_unwarping": self.config.use_doc_unwarping,
                "use_textline_orientation": self.config.use_textline_orientation,
                "return_word_box": self.config.return_word_box,
            }
            if self.config.ocr_version is not None:
                kwargs["ocr_version"] = self.config.ocr_version
            self._ocr = PaddleOCR(**kwargs)
        return self._ocr

    def recognize_pages(self, pages: "list[np.ndarray]") -> list[OcrLine]:
        """Run OCR across all pages and return sorted OcrLine objects."""
        client = self._get_client()
        all_tokens: list[OcrToken] = []

        for page_idx, image in enumerate(pages, start=1):
            results = client.predict(image)
            for res in results:
                all_tokens.extend(_extract_tokens_from_result(res, page=page_idx))

        return group_tokens_into_lines(
            all_tokens,
            y_tolerance_ratio=self.config.line_y_tolerance_ratio,
        )
