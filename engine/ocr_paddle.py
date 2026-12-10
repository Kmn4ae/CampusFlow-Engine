import math
from statistics import median
from typing import TYPE_CHECKING, Any, Callable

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


def _overlap_area(a: BoundingBox, b: BoundingBox) -> float:
    w = min(a.x2, b.x2) - max(a.x1, b.x1)
    h = min(a.y2, b.y2) - max(a.y1, b.y1)
    return w * h if w > 0 and h > 0 else 0.0


def _compact_text(text: str) -> str:
    return "".join(text.split())


def _is_numeric_text(text: str) -> bool:
    digits = sum(ch.isdigit() for ch in text)
    return digits > 0 and digits * 2 >= len(text)


def _shared_boundary_chars(left: OcrToken, right: OcrToken) -> int:
    """Characters duplicated where two overlapping fragments of one word meet ('상호'+'호명' -> 1).

    The text overlap must be backed by a box overlap at least half that many characters wide,
    so a few pixels of detector padding never collapse genuinely repeated letters.
    """
    lt, rt = _compact_text(left.text), _compact_text(right.text)
    overlap_w = left.bbox.x2 - right.bbox.x1
    if overlap_w <= 0 or not lt or not rt:
        return 0
    char_w = min(left.bbox.width / len(lt), right.bbox.width / len(rt))
    for k in range(min(len(lt), len(rt)) - 1, 0, -1):
        if lt.endswith(rt[:k]) and overlap_w >= 0.5 * k * char_w:
            return k
    return 0


def merge_overlapping_tokens(
    tokens: list[OcrToken],
    polys: list[list[list[float]]],
) -> tuple[list[OcrToken], list[list[list[float]]]]:
    """Remove duplicate detections of the same region and stitch split fragments of one word.

    Large glyphs can come back from the detector as several overlapping boxes, each recognized
    separately. Only boxes that physically overlap are considered, so identical text that really
    repeats elsewhere on the receipt is untouched:

    1. Duplicate: >=80% of the smaller box lies inside the other and its text is contained in the
       other's text -> keep the longer (then more confident) token.
    2. Fragment: boxes on the same line overlap horizontally and share boundary characters backed by
       that overlap -> one token with the duplicated characters collapsed. Numeric-looking tokens
       are never stitched, so amounts/quantities in adjacent columns can't be fused.
    """
    # ponytail: O(n^2) pair scan per page; fine for receipts (~hundreds of boxes).
    items = list(zip(tokens, polys))
    changed = True
    while changed:
        changed = False
        for i in range(len(items)):
            for j in range(i + 1, len(items)):
                (a, pa), (b, pb) = items[i], items[j]
                if a.page != b.page:
                    continue
                inter = _overlap_area(a.bbox, b.bbox)
                if inter <= 0:
                    continue
                at, bt = _compact_text(a.text), _compact_text(b.text)
                small_area = min(
                    a.bbox.width * a.bbox.height, b.bbox.width * b.bbox.height
                ) or 1.0
                if inter / small_area >= 0.8 and (at in bt or bt in at):
                    keep_a = (len(at), a.confidence) >= (len(bt), b.confidence)
                    del items[j if keep_a else i]
                    changed = True
                    break

                left, right = (items[i], items[j]) if a.bbox.x1 <= b.bbox.x1 else (items[j], items[i])
                (lt_tok, lp), (rt_tok, rp) = left, right
                v_overlap = min(a.bbox.y2, b.bbox.y2) - max(a.bbox.y1, b.bbox.y1)
                if (
                    v_overlap < 0.6 * min(a.bbox.height, b.bbox.height)
                    or _is_numeric_text(lt_tok.text)
                    or _is_numeric_text(rt_tok.text)
                ):
                    continue
                k = _shared_boundary_chars(lt_tok, rt_tok)
                if k == 0:
                    continue
                merged_poly = [lp[0], rp[1], rp[2], lp[3]] if len(lp) >= 4 and len(rp) >= 4 else lp
                merged = OcrToken(
                    text=_compact_text(lt_tok.text) + _compact_text(rt_tok.text)[k:],
                    confidence=min(lt_tok.confidence, rt_tok.confidence),
                    bbox=BoundingBox(
                        x1=min(a.bbox.x1, b.bbox.x1),
                        y1=min(a.bbox.y1, b.bbox.y1),
                        x2=max(a.bbox.x2, b.bbox.x2),
                        y2=max(a.bbox.y2, b.bbox.y2),
                    ),
                    page=a.page,
                )
                items[i] = (merged, merged_poly)
                del items[j]
                changed = True
                break
            if changed:
                break
    return [t for t, _ in items], [p for _, p in items]


def _ink_segments(crop: "np.ndarray", min_gap: float) -> list[tuple[int, int]]:
    """Column ranges [start, end) of ink in a text-line crop, split at blank runs >= min_gap px."""
    gray = crop.mean(axis=2) if crop.ndim == 3 else crop
    lo, hi = float(gray.min()), float(gray.max())
    if hi - lo < 60:  # no clear ink/paper contrast -> don't guess
        return []
    cols = [i for i, n in enumerate((gray < (lo + hi) / 2).sum(axis=0)) if n >= 2]
    if not cols:
        return []
    segments, start, prev = [], cols[0], cols[0]
    for c in cols[1:]:
        if c - prev - 1 >= min_gap:
            segments.append((start, prev + 1))
            start = c
        prev = c
    segments.append((start, prev + 1))
    return segments


def split_fused_columns(
    image: "np.ndarray",
    tokens: list[OcrToken],
    polys: list[list[list[float]]],
    recognize: Callable[["np.ndarray"], tuple[str, float]],
    *,
    gap_ratio: float = 0.3,
) -> tuple[list[OcrToken], list[list[list[float]]]]:
    """Split a detected line whose columns the recognizer fused ('생수 1,000 1 1,000' -> '생수1,00011,000').

    The recognizer drops narrow column gaps, which glues adjacent numbers together. A line box that
    contains digits and more blank-column gaps (>= gap_ratio x box height) in the image than spaces in
    its text is cut at those gaps and each piece is recognized again. If any piece comes back empty,
    the original token is kept.
    """
    # ponytail: one extra recognize() call per piece of a fused line; batch them if receipts get slow.
    out_tokens: list[OcrToken] = []
    out_polys: list[list[list[float]]] = []
    h_img, w_img = image.shape[:2]
    for tok, poly in zip(tokens, polys):
        b = tok.bbox
        x1, y1 = max(0, int(b.x1)), max(0, int(b.y1))
        x2, y2 = min(w_img, int(math.ceil(b.x2))), min(h_img, int(math.ceil(b.y2)))
        pieces: list[tuple[OcrToken, list[list[float]]]] = []
        if any(ch.isdigit() for ch in tok.text) and x2 - x1 > 2 and y2 - y1 > 2:
            segments = _ink_segments(image[y1:y2, x1:x2], gap_ratio * (y2 - y1))
            if len(segments) > len(tok.text.split()):
                # Widen each piece halfway into its neighbouring gaps: tight crops misread lone digits.
                bounds = [0] + [(e + s2) // 2 for (_, e), (s2, _) in zip(segments, segments[1:])] + [x2 - x1]
                for i in range(len(segments)):
                    s, e = bounds[i], bounds[i + 1]
                    text, conf = recognize(image[y1:y2, x1 + s : x1 + e])
                    if not text.strip():
                        pieces = []
                        break
                    seg_poly = [[x1 + s, y1], [x1 + e, y1], [x1 + e, y2], [x1 + s, y2]]
                    pieces.append(
                        (
                            OcrToken(text=text.strip(), confidence=conf, bbox=BoundingBox.from_polygon(seg_poly), page=tok.page),
                            [[float(x), float(y)] for x, y in seg_poly],
                        )
                    )
        if pieces:
            out_tokens.extend(t for t, _ in pieces)
            out_polys.extend(p for _, p in pieces)
        else:
            out_tokens.append(tok)
            out_polys.append(poly)
    return out_tokens, out_polys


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


def _result_image(result: Any, fallback: Any) -> Any:
    """The image the result's polygons refer to (after orientation/unwarping, if enabled)."""
    pre = result.get("doc_preprocessor_res") if hasattr(result, "get") else None
    img = pre.get("output_img") if pre is not None and hasattr(pre, "get") else None
    return img if img is not None else fallback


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

    def _recognize_crop(self, crop: "np.ndarray") -> tuple[str, float]:
        """Recognize one small crop (padded with paper color so the detector finds it)."""
        import numpy as np

        pad = max(8, crop.shape[0] // 2)
        widths = ((pad, pad), (pad, pad)) + (((0, 0),) if crop.ndim == 3 else ())
        padded = np.pad(crop, widths, mode="constant", constant_values=int(crop.max()))
        toks: list[OcrToken] = []
        for res in self._get_client().predict(padded):
            toks.extend(_extract_tokens_and_polys(res, page=1)[0])
        if not toks:
            return "", 0.0
        toks.sort(key=lambda t: t.bbox.x1)
        return " ".join(t.text for t in toks), min(t.confidence for t in toks)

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
                src = _result_image(res, image)
                if self.config.split_fused_columns and toks and src is not None:
                    toks, polys = split_fused_columns(src, toks, polys, self._recognize_crop)
                page_tokens.extend(toks)
                page_polys.extend(polys)
            if self.config.merge_overlapping_boxes:
                page_tokens, page_polys = merge_overlapping_tokens(page_tokens, page_polys)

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
