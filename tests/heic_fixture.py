"""Synthetic HEIC photos for tests (no real photo is ever used)."""

from io import BytesIO

from PIL import Image

import engine.converter  # noqa: F401  (registers the HEIC reader and writer)


def heic_bytes(size: tuple[int, int] = (200, 100), *, orientation: int | None = None, color=(10, 200, 10)) -> bytes:
    exif = Image.Exif()
    exif[0x010F] = "CameraMaker"  # metadata that must not reach a converted file
    if orientation:
        exif[0x0112] = orientation
    out = BytesIO()
    Image.new("RGB", size, color).save(out, "HEIF", exif=exif.tobytes())
    return out.getvalue()
