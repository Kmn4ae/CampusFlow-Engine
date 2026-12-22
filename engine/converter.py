from io import BytesIO
from pathlib import Path

import numpy as np
from PIL import Image, ImageOps

try:  # iPhone photos are HEIC: with the opener registered, Image.open() reads them like any other image
    from pillow_heif import register_heif_opener

    register_heif_opener()  # at import, so once per process; it only adds a PIL plugin
except ImportError:  # without pillow-heif the engine still reads JPEG/PNG/WebP/PDF
    pass

JPEG_MAX_SIDE = 2400
JPEG_QUALITY = 88


def is_heif(data: bytes) -> bool:
    """True when the bytes are an HEIC/HEIF image (by content, not by file name). Reads the header only."""
    try:
        with Image.open(BytesIO(data)) as img:
            return img.format == "HEIF"
    except Exception:
        return False


def to_jpeg_bytes(data: bytes, *, max_side: int = JPEG_MAX_SIDE, quality: int = JPEG_QUALITY) -> bytes:
    """Any readable image as an upright RGB JPEG whose longer side is at most max_side. In memory only; EXIF and
    other metadata (location, camera) are not carried into the JPEG."""
    with Image.open(BytesIO(data)) as img:
        # In place and only when needed: each full-size copy of a 25 MP photo is ~75 MB, and the HEIC decoder
        # alone already holds ~340 MB. Everything that uses the pixels happens inside this block.
        ImageOps.exif_transpose(img, in_place=True)
        image = img if img.mode == "RGB" else img.convert("RGB")
        longest = max(image.size)
        if longest > max_side:
            scale = max_side / longest
            image = image.resize(
                (max(1, round(image.width * scale)), max(1, round(image.height * scale))), Image.Resampling.LANCZOS
            )
        image.info.clear()  # the JPEG writer would otherwise copy a comment, ICC profile or DPI from the input
        out = BytesIO()
        image.save(out, "JPEG", quality=quality)
    return out.getvalue()


def _resize_bgr(bgr: np.ndarray, max_side: int) -> np.ndarray:
    height, width = bgr.shape[:2]
    longest = max(width, height)
    if longest <= max_side:
        return bgr
    scale = max_side / float(longest)
    new_w = max(1, int(round(width * scale)))
    new_h = max(1, int(round(height * scale)))
    try:
        import cv2

        return cv2.resize(bgr, (new_w, new_h), interpolation=cv2.INTER_AREA)
    except ImportError:
        rgb_img = Image.fromarray(bgr[:, :, ::-1])
        resized = rgb_img.resize((new_w, new_h), Image.Resampling.LANCZOS)
        return np.ascontiguousarray(np.asarray(resized, dtype=np.uint8)[:, :, ::-1])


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
                return bgr[y1:y2, x1:x2]  # a view: the caller scales it down before anything copies it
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


def _to_bgr(img: Image.Image) -> np.ndarray:
    """An RGB image as a BGR array, filled in strips: np.asarray(img) needs the whole photo two more times."""
    bgr = np.empty((img.height, img.width, 3), dtype=np.uint8)
    for top in range(0, img.height, 256):
        strip = img.crop((0, top, img.width, min(top + 256, img.height)))
        bgr[top : top + 256] = np.asarray(strip)[:, :, ::-1]
    return bgr


def _pil_to_bgr_array(
    img: Image.Image,
    *,
    max_side: int,
    auto_crop_receipt: bool = True,
    normalize_lighting: bool = True,
    enhance_contrast: bool = False,
) -> np.ndarray:
    """Convert PIL image to BGR uint8 ndarray (PaddleX/OpenCV expected format)."""
    # In place and only when needed, as in to_jpeg_bytes: one full-size copy of a 25 MP photo is 75-100 MB
    ImageOps.exif_transpose(img, in_place=True)
    bgr = _to_bgr(img if img.mode == "RGB" else img.convert("RGB"))
    if auto_crop_receipt:
        bgr = _auto_crop_receipt_bgr(bgr)  # before scaling: a receipt that is small in the photo keeps its detail
    bgr = np.ascontiguousarray(_resize_bgr(bgr, max_side=max_side))
    if normalize_lighting:
        bgr = _normalize_lighting_bgr(bgr)
    if enhance_contrast:
        bgr = _enhance_bgr_contrast(bgr)
    return bgr


def _is_pdf_bytes(data: bytes) -> bool:
    return data.lstrip().startswith(b"%PDF")


def _render_pdf(
    source: str | Path | bytes,
    *,
    dpi: int,
    max_side: int,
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
            # pdfium objects are not thread-safe: close them here, inside the caller's lock, not in a later GC pass
            try:
                bitmap = page.render(scale=scale)
                try:
                    # to_pil may share the bitmap's buffer: finish the copy (an ndarray) before closing it
                    pages.append(
                        _pil_to_bgr_array(
                            bitmap.to_pil(),
                            max_side=max_side,
                            auto_crop_receipt=False,
                            normalize_lighting=normalize_lighting,
                            enhance_contrast=enhance_contrast,
                        )
                    )
                finally:
                    bitmap.close()
            finally:
                page.close()
    finally:
        pdf.close()
    return pages


def load_images(
    source: str | Path | bytes,
    *,
    max_side: int = 1600,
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
        pdf_dpi: DPI used when rasterizing PDF pages.
        auto_crop_receipt: Auto-crop bright receipt paper from darker desk background.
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
                normalize_lighting=normalize_lighting,
                enhance_contrast=enhance_contrast,
            )
        with Image.open(path) as img:
            return [
                _pil_to_bgr_array(
                    img,
                    max_side=max_side,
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
                normalize_lighting=normalize_lighting,
                enhance_contrast=enhance_contrast,
            )
        with Image.open(BytesIO(raw)) as img:
            return [
                _pil_to_bgr_array(
                    img,
                    max_side=max_side,
                    auto_crop_receipt=auto_crop_receipt,
                    normalize_lighting=normalize_lighting,
                    enhance_contrast=enhance_contrast,
                )
            ]

    raise TypeError(f"Unsupported source type: {type(source).__name__}")
