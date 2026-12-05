from io import BytesIO
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageOps


def _resize_bgr(bgr: np.ndarray, max_side: int, max_pixels: int | None = None) -> np.ndarray:
    """Downscale only. ``max_pixels`` caps total area so a tall, narrow receipt keeps the same
    pixel budget as a square photo instead of being shrunk by its long side alone."""
    height, width = bgr.shape[:2]
    longest = max(width, height)
    scale = min(1.0, max_side / float(longest))
    if max_pixels:
        scale = min(scale, (max_pixels / float(width * height)) ** 0.5)
    if scale >= 1.0:
        return bgr
    new_w = max(1, int(round(width * scale)))
    new_h = max(1, int(round(height * scale)))
    try:
        import cv2

        return cv2.resize(bgr, (new_w, new_h), interpolation=cv2.INTER_AREA)
    except ImportError:
        rgb_img = Image.fromarray(bgr[:, :, ::-1])
        resized = rgb_img.resize((new_w, new_h), Image.Resampling.LANCZOS)
        return np.ascontiguousarray(np.asarray(resized, dtype=np.uint8)[:, :, ::-1])


def _crop_to_text_content_bgr(bgr: np.ndarray) -> np.ndarray:
    """Crop empty margins around the printed text so the resize budget goes to the receipt.

    Complements ``_auto_crop_receipt_bgr`` (which needs a darker desk around bright paper):
    this one finds ink directly, so it also works on white/same-colour backgrounds. Text lines
    are found as wide, short ink blobs; big blobs (desk edges, shadows, objects) are ignored.
    It never crops unless the text clearly sits inside a smaller region, so on failure the
    image is returned unchanged.
    """
    try:
        import cv2

        h, w = bgr.shape[:2]
        if min(h, w) < 200:
            return bgr
        scale = min(1.0, 1000.0 / float(max(h, w)))
        small = cv2.resize(bgr, (max(1, int(w * scale)), max(1, int(h * scale))), interpolation=cv2.INTER_AREA)
        sh, sw = small.shape[:2]
        gray = cv2.cvtColor(small, cv2.COLOR_BGR2GRAY)
        ink = cv2.adaptiveThreshold(gray, 255, cv2.ADAPTIVE_THRESH_MEAN_C, cv2.THRESH_BINARY_INV, 31, 15)
        ink = cv2.morphologyEx(ink, cv2.MORPH_OPEN, np.ones((2, 2), np.uint8))  # drop paper grain
        lines = cv2.dilate(ink, cv2.getStructuringElement(cv2.MORPH_RECT, (15, 3)))
        n, _, stats, _ = cv2.connectedComponentsWithStats(lines)

        boxes = [
            (x, y, x + bw, y + bh)
            for x, y, bw, bh, _area in stats[1:n]
            if bw >= 0.03 * sw and bh <= 0.12 * sh and bw > bh  # text-line shaped
        ]
        if len(boxes) < 3:
            return bgr
        x1 = min(b[0] for b in boxes)
        y1 = min(b[1] for b in boxes)
        x2 = max(b[2] for b in boxes)
        y2 = max(b[3] for b in boxes)
        if (x2 - x1) * (y2 - y1) > 0.85 * sw * sh:
            return bgr  # no real margin to remove

        pad = int(0.04 * max(x2 - x1, y2 - y1)) + 8  # keep faint edge text / logo outlines
        X1 = max(0, int((x1 - pad) / scale))
        Y1 = max(0, int((y1 - pad) / scale))
        X2 = min(w, int((x2 + pad) / scale))
        Y2 = min(h, int((y2 + pad) / scale))
        return np.ascontiguousarray(bgr[Y1:Y2, X1:X2])
    except Exception:
        return bgr


def _auto_crop_receipt_bgr(bgr: np.ndarray) -> np.ndarray:
    """Crop bright receipt paper away from darker table/desk background.

    Only crops when a clear single foreground paper region occupies 12%..85%
    of the photo so already-cropped scans and PDFs remain untouched.
    """
    try:
        import cv2

        h, w = bgr.shape[:2]
        if min(h, w) < 200:
            return bgr

        scale = min(1.0, 600.0 / float(max(h, w)))
        small = cv2.resize(
            bgr,
            (max(1, int(w * scale)), max(1, int(h * scale))),
            interpolation=cv2.INTER_AREA,
        )
        gray = cv2.cvtColor(small, cv2.COLOR_BGR2GRAY)
        blur = cv2.GaussianBlur(gray, (9, 9), 0)
        _, mask = cv2.threshold(blur, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)

        contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        if not contours:
            return bgr

        largest = max(contours, key=cv2.contourArea)
        x, y, cw, ch = cv2.boundingRect(largest)
        total_area = float(small.shape[0] * small.shape[1])
        rect_ratio = (cw * ch) / total_area
        contour_fill = cv2.contourArea(largest) / float(max(1, cw * ch))

        # Only crop if it looks like a bright sheet of paper on a darker background
        if 0.12 <= rect_ratio <= 0.85 and contour_fill >= 0.55:
            roi_mean = float(gray[y : y + ch, x : x + cw].mean())
            bg_mask = np.ones_like(gray, dtype=bool)
            bg_mask[y : y + ch, x : x + cw] = False
            bg_mean = float(gray[bg_mask].mean()) if bg_mask.any() else roi_mean
            if roi_mean - bg_mean >= 15.0:
                pad = int(20 / scale)
                x1 = max(0, int(x / scale) - pad)
                y1 = max(0, int(y / scale) - pad)
                x2 = min(w, int((x + cw) / scale) + pad)
                y2 = min(h, int((y + ch) / scale) + pad)
                return np.ascontiguousarray(bgr[y1:y2, x1:x2])
    except Exception:
        return bgr
    return bgr


def measure_sharpness(bgr: np.ndarray) -> float:
    """Return Laplacian variance sharpness score (higher = sharper image)."""
    try:
        import cv2

        gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY) if bgr.ndim == 3 else bgr
        return float(cv2.Laplacian(gray, cv2.CV_64F).var())
    except Exception:
        return 0.0


def _normalize_lighting_bgr(bgr: np.ndarray) -> np.ndarray:
    """Remove uneven shadows using morphological paper-background estimation.

    Using dilation on a downscaled copy estimates the local white paper surface
    without absorbing thick bold/double-height ink strokes (e.g. total lines).
    """
    try:
        import cv2

        h, w = bgr.shape[:2]
        scale = 0.25
        small = cv2.resize(
            bgr,
            (max(1, int(w * scale)), max(1, int(h * scale))),
            interpolation=cv2.INTER_AREA,
        )
        kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (15, 15))
        bg_small = cv2.dilate(small, kernel)
        bg_small = cv2.GaussianBlur(bg_small, (0, 0), sigmaX=7)
        bg = cv2.resize(bg_small, (w, h), interpolation=cv2.INTER_LINEAR)
        return cv2.divide(bgr, np.maximum(bg, 1), scale=255)
    except Exception:
        return bgr


def _enhance_bgr_contrast(bgr: np.ndarray) -> np.ndarray:
    """Apply gentle LAB CLAHE contrast enhancement for faint thermal receipts."""
    try:
        import cv2

        lab = cv2.cvtColor(bgr, cv2.COLOR_BGR2LAB)
        l_chan, a_chan, b_chan = cv2.split(lab)
        clahe = cv2.createCLAHE(clipLimit=2.0, tileGridSize=(8, 8))
        l_enhanced = clahe.apply(l_chan)
        merged = cv2.merge((l_enhanced, a_chan, b_chan))
        return cv2.cvtColor(merged, cv2.COLOR_LAB2BGR)
    except Exception:
        return bgr


def _pil_to_bgr_array(
    img: Image.Image,
    *,
    max_side: int,
    max_pixels: int | None = None,
    auto_crop_receipt: bool = True,
    normalize_lighting: bool = True,
    enhance_contrast: bool = False,
) -> np.ndarray:
    """Convert PIL image to BGR uint8 ndarray (PaddleX/OpenCV expected format)."""
    fixed = ImageOps.exif_transpose(img).convert("RGB")
    rgb = np.asarray(fixed, dtype=np.uint8)
    bgr = np.ascontiguousarray(rgb[:, :, ::-1])
    if auto_crop_receipt:
        bgr = _auto_crop_receipt_bgr(bgr)
        bgr = _crop_to_text_content_bgr(bgr)
    bgr = _resize_bgr(bgr, max_side=max_side, max_pixels=max_pixels)
    if normalize_lighting:
        bgr = _normalize_lighting_bgr(bgr)
    if enhance_contrast:
        bgr = _enhance_bgr_contrast(bgr)
    return bgr


def _is_pdf_bytes(data: bytes) -> bool:
    return data.lstrip().startswith(b"%PDF")


def _render_pdf_with_pypdfium2(
    source: str | Path | bytes,
    *,
    dpi: int,
    max_side: int,
    max_pixels: int | None = None,
    normalize_lighting: bool,
    enhance_contrast: bool,
) -> list[np.ndarray]:
    import pypdfium2 as pdfium

    doc_input: str | bytes = str(source) if isinstance(source, Path) else source
    pdf = pdfium.PdfDocument(doc_input)
    scale = dpi / 72.0
    pages: list[np.ndarray] = []
    try:
        for page in pdf:
            bitmap = page.render(scale=scale)
            pil_img = bitmap.to_pil()
            pages.append(
                _pil_to_bgr_array(
                    pil_img,
                    max_side=max_side,
                    max_pixels=max_pixels,
                    auto_crop_receipt=False,
                    normalize_lighting=normalize_lighting,
                    enhance_contrast=enhance_contrast,
                )
            )
    finally:
        pdf.close()
    return pages


def _render_pdf(
    source: str | Path | bytes,
    *,
    dpi: int,
    max_side: int,
    max_pixels: int | None = None,
    normalize_lighting: bool,
    enhance_contrast: bool,
) -> list[np.ndarray]:
    try:
        return _render_pdf_with_pypdfium2(
            source,
            dpi=dpi,
            max_side=max_side,
            max_pixels=max_pixels,
            normalize_lighting=normalize_lighting,
            enhance_contrast=enhance_contrast,
        )
    except ImportError:
        from pdf2image import convert_from_bytes, convert_from_path

        if isinstance(source, (bytes, bytearray)):
            pil_pages: list[Any] = convert_from_bytes(bytes(source), dpi=dpi)
        else:
            pil_pages = convert_from_path(str(source), dpi=dpi)
        return [
            _pil_to_bgr_array(
                page,
                max_side=max_side,
                max_pixels=max_pixels,
                auto_crop_receipt=False,
                normalize_lighting=normalize_lighting,
                enhance_contrast=enhance_contrast,
            )
            for page in pil_pages
        ]


def load_images(
    source: str | Path | bytes,
    *,
    max_side: int = 1600,
    max_pixels: int | None = None,
    pdf_dpi: int = 200,
    auto_crop_receipt: bool = True,
    normalize_lighting: bool = True,
    enhance_contrast: bool = False,
) -> list[np.ndarray]:
    """Load an image or PDF from a path or raw bytes into BGR numpy arrays.

    PaddleX/PaddleOCR expects OpenCV-style BGR uint8 ndarrays.

    Args:
        source: File path or raw file bytes.
        max_side: Maximum pixel length for the longer image side.
        max_pixels: Optional cap on total pixels (width x height); the stricter cap wins.
        pdf_dpi: DPI used when rasterizing PDF pages.
        auto_crop_receipt: Auto-crop receipt paper from the desk, then trim empty margins around the text.
        normalize_lighting: Normalize uneven shadows/lighting on photographed receipts.
        enhance_contrast: Apply gentle LAB CLAHE enhancement for faint photos.

    Returns:
        List of BGR uint8 numpy arrays (one per page).
    """
    if isinstance(source, (str, Path)):
        path = Path(source)
        if not path.exists():
            raise FileNotFoundError(f"Input file not found: {path}")
        if path.suffix.lower() == ".pdf":
            return _render_pdf(
                path,
                dpi=pdf_dpi,
                max_side=max_side,
                max_pixels=max_pixels,
                normalize_lighting=normalize_lighting,
                enhance_contrast=enhance_contrast,
            )
        with Image.open(path) as img:
            return [
                _pil_to_bgr_array(
                    img,
                    max_side=max_side,
                    max_pixels=max_pixels,
                    auto_crop_receipt=auto_crop_receipt,
                    normalize_lighting=normalize_lighting,
                    enhance_contrast=enhance_contrast,
                )
            ]

    if isinstance(source, (bytes, bytearray)):
        raw = bytes(source)
        if _is_pdf_bytes(raw):
            return _render_pdf(
                raw,
                dpi=pdf_dpi,
                max_side=max_side,
                max_pixels=max_pixels,
                normalize_lighting=normalize_lighting,
                enhance_contrast=enhance_contrast,
            )
        with Image.open(BytesIO(raw)) as img:
            return [
                _pil_to_bgr_array(
                    img,
                    max_side=max_side,
                    max_pixels=max_pixels,
                    auto_crop_receipt=auto_crop_receipt,
                    normalize_lighting=normalize_lighting,
                    enhance_contrast=enhance_contrast,
                )
            ]

    raise TypeError(f"Unsupported source type: {type(source).__name__}")
