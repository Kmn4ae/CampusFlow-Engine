from io import BytesIO
from pathlib import Path
import sys
import tempfile
import tracemalloc
import unittest
from unittest.mock import patch

import numpy as np
from PIL import Image, ImageDraw, ImageOps

from engine.converter import _auto_crop_receipt_bgr, _resize_bgr, load_images, measure_sharpness
from tests.heic_fixture import heic_bytes


def _reference_page(raw: bytes, *, max_side: int = 1600, auto_crop: bool = True) -> np.ndarray:
    """How a photo became a page before its full-size copies were removed. The OCR results were checked on these exact
    pixels, so a cheaper conversion has to give the same array."""
    with Image.open(BytesIO(raw)) as img:
        rgb = np.asarray(ImageOps.exif_transpose(img).convert("RGB"), dtype=np.uint8)
        bgr = np.ascontiguousarray(rgb[:, :, ::-1])
    if auto_crop:
        bgr = _auto_crop_receipt_bgr(bgr)
    return _resize_bgr(bgr, max_side=max_side)


def _picture(size: tuple[int, int] = (640, 420)) -> Image.Image:
    """Different in every corner and in every channel, so a wrong rotation, mirror or channel order shows."""
    w, h = size
    yy, xx = np.mgrid[0:h, 0:w]
    rgb = np.stack([xx * 255 // w, yy * 255 // h, (xx * 7 + yy * 13) % 256], axis=2).astype(np.uint8)
    img = Image.fromarray(rgb)
    ImageDraw.Draw(img).rectangle([0, 0, w // 5, h // 8], fill=(250, 10, 10))  # a red top-left corner
    return img


def _encode(img: Image.Image, fmt: str, *, orientation: int | None = None, **options) -> bytes:
    out = BytesIO()
    if orientation is not None:
        exif = Image.Exif()
        exif[0x0112] = orientation
        options["exif"] = exif.tobytes()
    img.save(out, fmt, **options)
    return out.getvalue()


def _receipt_on_a_desk(photo: tuple[int, int], paper: tuple[int, int, int, int], *, orientation: int | None = None) -> bytes:
    img = Image.new("RGB", photo, (40, 45, 50))
    draw = ImageDraw.Draw(img)
    draw.rectangle(paper, fill=(240, 240, 235))
    for y in range(paper[1] + 40, paper[3] - 40, 60):
        draw.line([(paper[0] + 30, y), (paper[2] - 30, y)], fill=(20, 20, 20), width=6)
    return _encode(img, "JPEG", quality=92, orientation=orientation)


class TestPhotoToPage(unittest.TestCase):
    def check(self, raw: bytes, **options) -> np.ndarray:
        (page,) = load_images(raw, normalize_lighting=False, auto_crop_receipt=options.get("auto_crop", True), max_side=options.get("max_side", 1600))
        want = _reference_page(raw, **options)
        self.assertEqual((page.dtype, page.shape), (np.uint8, want.shape))
        np.testing.assert_array_equal(page, want)
        return page

    def test_every_exif_orientation_gives_the_reference_pixels(self) -> None:
        for orientation in (None, 1, 2, 3, 4, 5, 6, 7, 8):
            for size in ((640, 420), (2100, 1300)):  # kept as it is, and scaled down
                with self.subTest(orientation=orientation, size=size):
                    self.check(_encode(_picture(size), "JPEG", quality=95, orientation=orientation))

    def test_every_kind_of_file_gives_the_reference_pixels(self) -> None:
        photo = _picture()
        alpha = photo.convert("RGBA")
        alpha.putalpha(Image.linear_gradient("L").resize(photo.size))
        gray16 = Image.fromarray((np.asarray(photo.convert("L"), dtype=np.uint16) * 257).astype(np.uint16))
        files = {
            "jpeg gray": _encode(photo.convert("L"), "JPEG"),
            "jpeg cmyk": _encode(photo.convert("CMYK"), "JPEG"),
            "png rgb, rotated": _encode(photo, "PNG", orientation=6),
            "png rgba": _encode(alpha, "PNG"),
            "png palette": _encode(photo.quantize(64), "PNG"),
            "png palette with a transparent colour": _encode(photo.quantize(64), "PNG", transparency=3),
            "png 1 bit": _encode(photo.convert("1"), "PNG"),
            "png 16 bit": _encode(gray16, "PNG"),
            "webp rgba": _encode(alpha, "WEBP", lossless=True),
            "mpo, rotated": _encode(photo, "MPO", save_all=True, append_images=[_picture((64, 64))], orientation=8),
            "heic, rotated": heic_bytes((320, 200), orientation=6),
        }
        for name, raw in files.items():
            with self.subTest(name):
                self.check(raw)

    def test_a_sideways_photo_comes_out_upright_and_in_bgr(self) -> None:
        # orientation 6 = the camera was turned: the stored top-left corner is the upright picture's top-right one
        page = self.check(_encode(_picture(), "JPEG", quality=95, orientation=6), auto_crop=False)
        self.assertEqual(page.shape, (640, 420, 3))
        b, g, r = (int(v) for v in page[20, -20])
        self.assertTrue(r > 200 and g < 60 and b < 60, (b, g, r))

    def test_the_receipt_is_cut_out_of_the_desk_before_the_photo_is_scaled_down(self) -> None:
        # Scaling first would leave this receipt 720 px high; cut out first, it keeps the full 1600
        for orientation in (None, 6):
            with self.subTest(orientation=orientation):
                page = self.check(_receipt_on_a_desk((3000, 4000), (900, 1100, 2100, 2900), orientation=orientation))
                self.assertEqual(max(page.shape), 1600)
                self.assertGreater(float(np.median(page)), 200)  # mostly paper

    def test_a_photo_is_never_copied_whole(self) -> None:
        w, h = 3000, 2000
        raw = _receipt_on_a_desk((w, h), (250, 150, 2750, 1850))  # large on the photo: a copy of the cut-out would show too
        load_images(raw)  # the first call also imports OpenCV
        tracemalloc.start()  # counts arrays and bytes, not the picture inside PIL
        try:
            load_images(raw, normalize_lighting=False)
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        self.assertLess(peak, 1.5 * w * h * 3)  # one BGR array and a strip; it used to be three times the photo

    def test_the_desk_stays_when_cropping_is_off_or_nothing_looks_like_paper(self) -> None:
        raw = _receipt_on_a_desk((900, 1200), (270, 330, 630, 870))
        self.assertEqual(self.check(raw, auto_crop=False).shape, (1200, 900, 3))
        self.assertLess(self.check(raw).shape[0], 700)
        self.assertEqual(self.check(_encode(Image.new("RGB", (500, 400), "white"), "PNG")).shape, (400, 500, 3))
        self.assertEqual(self.check(_encode(_picture((180, 900)), "PNG")).shape, (900, 180, 3))  # too narrow to judge

    def test_the_longer_side_is_limited_and_never_enlarged(self) -> None:
        self.assertEqual(self.check(_encode(_picture((1000, 500)), "PNG"), max_side=400, auto_crop=False).shape, (200, 400, 3))
        self.assertEqual(self.check(_encode(_picture((300, 210)), "PNG"), max_side=400, auto_crop=False).shape, (210, 300, 3))

    def test_the_page_owns_its_pixels(self) -> None:
        # OCR keeps the page after the file is closed, and writes to it must be possible
        page = load_images(_receipt_on_a_desk((900, 1200), (270, 330, 630, 870)), normalize_lighting=False)[0]
        self.assertTrue(page.flags["C_CONTIGUOUS"] and page.flags["WRITEABLE"])

    def test_lighting_and_contrast_are_switchable(self) -> None:
        shade = np.linspace(110, 250, 600, dtype=np.uint8)
        raw = _encode(Image.fromarray(np.repeat(shade[None, :], 400, axis=0)).convert("RGB"), "PNG")
        plain = load_images(raw, normalize_lighting=False)[0]
        flat = load_images(raw, normalize_lighting=True)[0]
        self.assertLess(float(flat.std()), float(plain.std()) / 3)  # the shadow is gone
        vivid = load_images(raw, normalize_lighting=False, enhance_contrast=True)[0]
        self.assertEqual(vivid.shape, plain.shape)
        self.assertFalse(np.array_equal(vivid, plain))

    def test_without_opencv_a_photo_is_still_scaled_in_bgr(self) -> None:
        raw = _encode(_picture((2000, 1000)), "PNG")
        with patch.dict(sys.modules, {"cv2": None}):  # import cv2 now raises ImportError
            page = load_images(raw, normalize_lighting=False)[0]
        self.assertEqual(page.shape, (800, 1600, 3))
        b, g, r = (int(v) for v in page[20, 20])
        self.assertTrue(r > 200 and g < 60 and b < 60, (b, g, r))


class TestSources(unittest.TestCase):
    def test_a_path_reads_like_its_bytes(self) -> None:
        pdf = BytesIO()
        Image.new("RGB", (200, 300), "white").save(pdf, "PDF")
        with tempfile.TemporaryDirectory() as tmp:
            for name, raw in (("r.jpg", _encode(_picture(), "JPEG", orientation=3)), ("r.pdf", pdf.getvalue())):
                path = Path(tmp) / name
                path.write_bytes(raw)
                for source in (path, str(path)):
                    with self.subTest(name=name, kind=type(source).__name__):
                        np.testing.assert_array_equal(load_images(source)[0], load_images(raw)[0])

    def test_what_cannot_be_read_is_an_error(self) -> None:
        with self.assertRaises(FileNotFoundError):
            load_images("/no/such/receipt.jpg")
        with self.assertRaises(TypeError):
            load_images(123)  # type: ignore[arg-type]
        cut_off = _encode(_picture((1200, 900)), "JPEG")[:5000]  # the header is fine, the pixels are not all there
        for raw in (b"not an image", cut_off):
            with self.assertRaises(OSError):
                load_images(raw)

    def test_sharpness_tells_a_sharp_page_from_a_blurred_one(self) -> None:
        noise = np.random.default_rng(1).integers(0, 255, (200, 200, 3), dtype=np.uint8)
        self.assertGreater(measure_sharpness(noise), 1000)
        self.assertEqual(measure_sharpness(np.full((200, 200), 128, dtype=np.uint8)), 0.0)  # grey pages work too
        self.assertEqual(measure_sharpness(np.zeros((0, 0, 3), dtype=np.uint8)), 0.0)  # no pixels: not a crash


class TestConverter(unittest.TestCase):
    def test_load_pdf_bytes_without_poppler(self) -> None:
        buf = BytesIO()
        img = Image.new("RGB", (400, 600), color="white")
        img.save(buf, format="PDF")

        pages = load_images(buf.getvalue(), max_side=500, pdf_dpi=150)
        self.assertEqual(len(pages), 1)
        self.assertEqual(pages[0].ndim, 3)
        self.assertEqual(pages[0].shape[2], 3)
        self.assertLessEqual(max(pages[0].shape[0], pages[0].shape[1]), 500)

    def test_pdf_pages_keep_their_order(self) -> None:
        buf = BytesIO()
        Image.new("RGB", (200, 200), (250, 0, 0)).save(buf, "PDF", save_all=True, append_images=[Image.new("RGB", (200, 200), (0, 0, 250))])
        red, blue = load_images(buf.getvalue(), pdf_dpi=72, normalize_lighting=False)
        self.assertEqual([int(np.argmax(p[p.shape[0] // 2, p.shape[1] // 2])) for p in (red, blue)], [2, 0])  # BGR

    def test_pdf_pixels_survive_closing_the_pdfium_bitmap(self) -> None:
        # the page image is built from the bitmap's buffer: closing the bitmap must come after the copy
        buf = BytesIO()
        Image.new("RGB", (200, 200), color=(250, 0, 0)).save(buf, format="PDF")
        page = load_images(buf.getvalue(), max_side=500, pdf_dpi=72, normalize_lighting=False)[0]
        b, g, r = (int(v) for v in page[page.shape[0] // 2, page.shape[1] // 2])  # BGR
        self.assertGreater(r, 200)
        self.assertLess(g, 60)
        self.assertLess(b, 60)

    def test_pdf_bitmap_and_page_are_closed_even_when_the_copy_fails(self) -> None:
        import pypdfium2 as pdfium

        buf = BytesIO()
        Image.new("RGB", (100, 100), color="white").save(buf, format="PDF")
        closed: list[str] = []
        real_bitmap_close, real_page_close = pdfium.PdfBitmap.close, pdfium.PdfPage.close

        def bitmap_close(self):  # type: ignore[no-untyped-def]
            closed.append("bitmap")
            return real_bitmap_close(self)

        def page_close(self):  # type: ignore[no-untyped-def]
            closed.append("page")
            return real_page_close(self)

        with (
            patch.object(pdfium.PdfBitmap, "close", bitmap_close),
            patch.object(pdfium.PdfPage, "close", page_close),
            patch("engine.converter._pil_to_bgr_array", side_effect=RuntimeError("boom")),
        ):
            with self.assertRaises(RuntimeError):
                load_images(buf.getvalue())
        self.assertIn("bitmap", closed)
        self.assertIn("page", closed)


if __name__ == "__main__":
    unittest.main()
