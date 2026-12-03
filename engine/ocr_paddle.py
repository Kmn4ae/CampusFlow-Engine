import math
from statistics import median
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    import numpy as np

from .config import EngineConfig
from .schemas import BoundingBox, OcrLine, OcrToken


def _estimate_skew_angle(polys: list[list[list[float]]]) -> float:
    """Estimate dominant text-line skew angle (radians) from 4-point polygons."""
    angles: list[float] = []
    max_angle = math.radians(30.0)

    for poly in polys:
        if len(poly) < 4:
            continue
        p0, p1, p2, p3 = poly[0], poly[1], poly[2], poly[3]
        dx = float(p1[0]) - float(p0[0])
        dy = float(p1[1]) - float(p0[1])
        width = math.hypot(dx, dy)
        height = math.hypot(float(p3[0]) - float(p0[0]), float(p3[1]) - float(p0[1]))
        if dx <= 10.0 or width < height * 1.4:
            continue
        angle = math.atan2(dy, dx)
        if abs(angle) <= max_angle:
            angles.append(angle)

    if len(angles) < 2:
        return 0.0
    return float(median(angles))


def _rotate_polygon(poly: list[list[float]], angle_rad: float) -> list[list[float]]:
    c = math.cos(angle_rad)
    s = math.sin(angle_rad)
    return [[float(x) * c - float(y) * s, float(x) * s + float(y) * c] for x, y in poly]


def group_tokens_into_lines(
    tokens: list[OcrToken],
    *,
    y_tolerance_ratio: float = 0.6,
    aligned_boxes: list[BoundingBox] | None = None,
) -> list[OcrLine]:
    """Group OCR tokens into reading lines sorted top-to-bottom, left-to-right.

    If ``aligned_boxes`` is provided (e.g. deskewed coordinates), line grouping
    and ordering use ``aligned_boxes`` while preserving each token's original bbox.
    """
    if not tokens:
        return []

    boxes = aligned_boxes if aligned_boxes is not None else [t.bbox for t in tokens]
    paired = list(zip(tokens, boxes))
    paired.sort(key=lambda item: (item[0].page, item[1].center_y, item[1].x1))

    line_groups: list[list[tuple[OcrToken, BoundingBox]]] = []

    for token, box in paired:
        if not line_groups or line_groups[-1][0][0].page != token.page:
            line_groups.append([(token, box)])
            continue

        last_group = line_groups[-1]
        avg_height = sum(b.height for _, b in last_group) / len(last_group)
        line_center_y = sum(b.center_y for _, b in last_group) / len(last_group)
        tolerance = max(8.0, avg_height * y_tolerance_ratio)

        if abs(box.center_y - line_center_y) <= tolerance:
            last_group.append((token, box))
        else:
            last_group.sort(key=lambda item: item[1].x1)
            line_groups.append([(token, box)])

    if line_groups:
        line_groups[-1].sort(key=lambda item: item[1].x1)

    return [
        OcrLine(tokens=[t for t, _ in group], page=group[0][0].page)
        for group in line_groups
    ]


def _extract_tokens_and_polys(
    result: Any,
    page: int,
) -> tuple[list[OcrToken], list[list[list[float]]]]:
    """Normalize PaddleOCR 3.x predict() or legacy list output into OcrTokens + raw polys."""
    tokens: list[OcrToken] = []
    raw_polys: list[list[list[float]]] = []

    # PaddleOCR 3.x dict-like result
    if hasattr(result, "get") or isinstance(result, dict):
        texts = result.get("rec_texts") or []
        scores = result.get("rec_scores") or []
        polys = result.get("rec_polys")
        if polys is None or len(polys) == 0:
            polys = result.get("dt_polys") or []

        for idx, text in enumerate(texts):
            cleaned = str(text).strip()
            if not cleaned:
                continue
            conf = float(scores[idx]) if idx < len(scores) else 0.0
            raw_poly = (
                [[float(p[0]), float(p[1])] for p in polys[idx]]
                if idx < len(polys)
                else [[0.0, 0.0], [0.0, 0.0], [0.0, 0.0], [0.0, 0.0]]
            )
            tokens.append(
                OcrToken(
                    text=cleaned,
                    confidence=conf,
                    bbox=BoundingBox.from_polygon(raw_poly),
                    page=page,
                )
            )
            raw_polys.append(raw_poly)
        return tokens, raw_polys

    # Legacy 2.x list output fallback: [[poly, (text, conf)], ...]
    if isinstance(result, list):
        for item in result:
            if not isinstance(item, (list, tuple)) or len(item) < 2:
                continue
            poly, text_info = item[0], item[1]
            if isinstance(text_info, (list, tuple)) and len(text_info) >= 2:
                cleaned = str(text_info[0]).strip()
                if cleaned:
                    raw_poly = [[float(p[0]), float(p[1])] for p in poly]
                    tokens.append(
                        OcrToken(
                            text=cleaned,
                            confidence=float(text_info[1]),
                            bbox=BoundingBox.from_polygon(raw_poly),
                            page=page,
                        )
                    )
                    raw_polys.append(raw_poly)
    return tokens, raw_polys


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
                "text_det_thresh": self.config.text_det_thresh,
                "text_det_box_thresh": self.config.text_det_box_thresh,
                "text_det_unclip_ratio": self.config.text_det_unclip_ratio,
            }
            if self.config.ocr_version is not None:
                kwargs["ocr_version"] = self.config.ocr_version
            self._ocr = PaddleOCR(**kwargs)
        return self._ocr

    def recognize_pages(self, pages: "list[np.ndarray]") -> list[OcrLine]:
        """Run OCR across all pages, deskew coordinates per page, and group lines."""
        client = self._get_client()
        all_lines: list[OcrLine] = []

        for page_idx, image in enumerate(pages, start=1):
            results = client.predict(image)
            page_tokens: list[OcrToken] = []
            page_polys: list[list[list[float]]] = []
            for res in results:
                toks, polys = _extract_tokens_and_polys(res, page=page_idx)
                page_tokens.extend(toks)
                page_polys.extend(polys)

            skew = _estimate_skew_angle(page_polys)
            if abs(skew) > math.radians(0.5):
                aligned_boxes = [
                    BoundingBox.from_polygon(_rotate_polygon(poly, -skew))
                    for poly in page_polys
                ]
            else:
                aligned_boxes = [t.bbox for t in page_tokens]

            page_lines = group_tokens_into_lines(
                page_tokens,
                y_tolerance_ratio=self.config.line_y_tolerance_ratio,
                aligned_boxes=aligned_boxes,
            )
            all_lines.extend(page_lines)

        return all_lines
