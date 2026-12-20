"""Synthetic HEIC photos for tests (no real photo is ever used)."""

from io import BytesIO

from PIL import Image

import engine.converter  # noqa: F401  (registers the HEIC reader and writer)


XMP = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:Description gps="37.5,127.0" device="PhoneModel"/></x:xmpmeta>'


def heic_bytes(
    size: tuple[int, int] = (200, 100), *, orientation: int | None = None, color=(10, 200, 10), rich: bool = False
) -> bytes:
    """rich = also carry XMP (location, device) and an ICC profile, like a real phone photo."""
    exif = Image.Exif()
    exif[0x010F] = "CameraMaker"  # metadata that must not reach a converted file
    if orientation:
        exif[0x0112] = orientation
    extra = {}
    if rich:
        from PIL import ImageCms

        extra = {"xmp": XMP, "icc_profile": ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()}
    out = BytesIO()
    Image.new("RGB", size, color).save(out, "HEIF", exif=exif.tobytes(), **extra)
    return out.getvalue()
