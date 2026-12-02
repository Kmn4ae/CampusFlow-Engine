from io import BytesIO
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageOps


def _resize_image(img: Image.Image, max_side: int) -> Image.Image:
    width, height = img.size
    longest = max(width, height)
    if longest <= max_side:
        return img
    scale = max_side / float(longest)
    new_size = (max(1, int(round(width * scale))), max(1, int(round(height * scale))))
    return img.resize(new_size, Image.Resampling.LANCZOS)


def _pil_to_rgb_array(img: Image.Image, max_side: int) -> np.ndarray:
    fixed = ImageOps.exif_transpose(img).convert("RGB")
    resized = _resize_image(fixed, max_side=max_side)
    return np.asarray(resized, dtype=np.uint8)


def _is_pdf_bytes(data: bytes) -> bool:
    return data.lstrip().startswith(b"%PDF")


def _render_pdf_with_pypdfium2(
    source: str | Path | bytes,
    *,
    dpi: int,
    max_side: int,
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
            pages.append(_pil_to_rgb_array(pil_img, max_side=max_side))
    finally:
        pdf.close()
    return pages


def _render_pdf(
    source: str | Path | bytes,
    *,
    dpi: int,
    max_side: int,
) -> list[np.ndarray]:
    try:
        return _render_pdf_with_pypdfium2(source, dpi=dpi, max_side=max_side)
    except ImportError:
        from pdf2image import convert_from_bytes, convert_from_path

        if isinstance(source, (bytes, bytearray)):
            pil_pages: list[Any] = convert_from_bytes(bytes(source), dpi=dpi)
        else:
            pil_pages = convert_from_path(str(source), dpi=dpi)
        return [_pil_to_rgb_array(page, max_side=max_side) for page in pil_pages]


def load_images(
    source: str | Path | bytes,
    *,
    max_side: int = 2000,
    pdf_dpi: int = 200,
) -> list[np.ndarray]:
    """Load an image or PDF from a path or raw bytes into RGB numpy arrays.

    Args:
        source: File path or raw file bytes.
        max_side: Maximum pixel length for the longer image side.
        pdf_dpi: DPI used when rasterizing PDF pages.

    Returns:
        List of RGB uint8 numpy arrays (one per page).
    """
    if isinstance(source, (str, Path)):
        path = Path(source)
        if not path.exists():
            raise FileNotFoundError(f"Input file not found: {path}")
        if path.suffix.lower() == ".pdf":
            return _render_pdf(path, dpi=pdf_dpi, max_side=max_side)
        with Image.open(path) as img:
            return [_pil_to_rgb_array(img, max_side=max_side)]

    if isinstance(source, (bytes, bytearray)):
        raw = bytes(source)
        if _is_pdf_bytes(raw):
            return _render_pdf(raw, dpi=pdf_dpi, max_side=max_side)
        with Image.open(BytesIO(raw)) as img:
            return [_pil_to_rgb_array(img, max_side=max_side)]

    raise TypeError(f"Unsupported source type: {type(source).__name__}")
