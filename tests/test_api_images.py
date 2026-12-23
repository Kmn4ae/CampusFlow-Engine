"""POST /api/v1/images/to-jpeg and the HEIC reading it relies on. Every image is synthetic."""

import asyncio
import threading
import time
import unittest
from io import BytesIO
from types import SimpleNamespace
from unittest import mock

try:
    import fastapi  # noqa: F401
except ImportError:
    raise unittest.SkipTest("needs the [api] extra")

from fastapi import FastAPI
from fastapi.testclient import TestClient
from PIL import Image

from api import routes, service
from api.auth import ApiSettings, CurrentUser, get_current_user, require_active_officer
from engine.converter import is_heif, load_images, to_jpeg_bytes
from tests.heic_fixture import XMP, heic_bytes

URL = "/api/v1/images/to-jpeg"


def _png(size: tuple[int, int]) -> bytes:
    out = BytesIO()
    Image.new("RGB", size, (200, 30, 30)).save(out, "PNG")
    return out.getvalue()


def _post(client: TestClient, data: bytes, name: str = "photo.heic"):
    return client.post(URL, files={"file": (name, data)})


class ToJpegEndpoint(unittest.TestCase):
    def setUp(self) -> None:
        app = FastAPI()
        app.include_router(routes.router)
        app.state.jpeg_slots = asyncio.Semaphore(service.MAX_PARALLEL_JPEG)
        app.state.settings = ApiSettings("http://supabase.test", "pk", rate_limit_enabled=False)
        app.dependency_overrides[get_current_user] = app.dependency_overrides[require_active_officer] = lambda: CurrentUser("u", "t")
        self.client = TestClient(app)

    def test_heic_becomes_an_upright_jpeg_without_metadata(self) -> None:
        r = _post(self.client, heic_bytes((200, 100), orientation=6))  # the camera was turned: stored sideways
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.headers["content-type"], "image/jpeg")
        self.assertEqual(r.headers["cache-control"], "no-store")
        img = Image.open(BytesIO(r.content))
        self.assertEqual((img.format, img.size), ("JPEG", (100, 200)))
        self.assertEqual(len(img.getexif()), 0)
        self.assertNotIn("icc_profile", img.info)

    def test_xmp_and_icc_profile_of_a_phone_photo_do_not_reach_the_jpeg(self) -> None:
        raw = heic_bytes((64, 64), rich=True)
        src = Image.open(BytesIO(raw))
        self.assertTrue(src.info.get("xmp") and src.info.get("icc_profile"))  # the fixture really carries both
        out = _post(self.client, raw).content
        info = Image.open(BytesIO(out)).info
        self.assertFalse({"xmp", "XML:com.adobe.xmp", "icc_profile", "exif"} & set(info))
        for marker in (b"ns.adobe.com", b"xmpmeta", b"PhoneModel", b"37.5,127.0", b"ICC_PROFILE", b"Exif", b"CameraMaker"):
            self.assertNotIn(marker, out)
        self.assertIn(b"xmpmeta", XMP)

    def test_a_jpeg_comment_does_not_survive_conversion(self) -> None:
        raw = BytesIO()
        Image.new("RGB", (20, 20)).save(raw, "JPEG", comment=b"PRIVATE-NOTE")
        self.assertIn(b"PRIVATE-NOTE", raw.getvalue())
        self.assertNotIn(b"PRIVATE-NOTE", _post(self.client, raw.getvalue(), "a.jpg").content)

    def test_a_sideways_jpeg_is_turned_upright_and_loses_its_metadata(self) -> None:
        exif = Image.Exif()
        exif[0x0112] = 6
        exif[0x010F] = "CameraMaker"
        raw = BytesIO()
        Image.new("RGB", (200, 100)).save(raw, "JPEG", exif=exif.tobytes())
        self.assertEqual(len(Image.open(BytesIO(raw.getvalue())).getexif()), 2)  # the fixture does carry metadata
        img = Image.open(BytesIO(_post(self.client, raw.getvalue(), "a.jpg").content))
        self.assertEqual(img.size, (100, 200))
        self.assertEqual(len(img.getexif()), 0)

    def test_other_color_modes_become_rgb_jpegs(self) -> None:
        for mode in ("RGBA", "L", "P", "LA"):
            raw = BytesIO()
            Image.new(mode, (30, 20)).save(raw, "PNG")
            r = _post(self.client, raw.getvalue(), "a.png")
            img = Image.open(BytesIO(r.content))
            self.assertEqual((r.status_code, img.format, img.mode, img.size), (200, "JPEG", "RGB", (30, 20)), mode)

    def test_a_palette_png_with_transparency_and_rotation_converts(self) -> None:
        exif = Image.Exif()
        exif[0x0112] = 6
        raw = BytesIO()
        Image.new("P", (30, 20)).save(raw, "PNG", transparency=0, exif=exif)
        r = _post(self.client, raw.getvalue(), "a.png")
        self.assertEqual((r.status_code, Image.open(BytesIO(r.content)).size), (200, (20, 30)))

    def test_long_side_is_cut_to_2400(self) -> None:
        r = _post(self.client, _png((5000, 3000)), "big.png")
        self.assertEqual(Image.open(BytesIO(r.content)).size, (2400, 1440))
        r = _post(self.client, _png((300, 200)), "small.png")
        self.assertEqual(Image.open(BytesIO(r.content)).size, (300, 200))  # never enlarged

    def test_a_pdf_is_refused_whatever_it_is_called(self) -> None:
        for name in ("a.pdf", "a.jpg"):
            r = _post(self.client, b"%PDF-1.7 minimal", name)
            self.assertEqual(r.status_code, 400)
            self.assertIn("PDF", r.json()["detail"])

    def test_oversize_file_is_refused(self) -> None:
        r = _post(self.client, b"x" * (service.MAX_UPLOAD_BYTES + 1), "a.png")
        self.assertEqual(r.status_code, 413)

    def test_too_many_pixels_is_refused_before_decoding(self) -> None:
        with mock.patch.object(service, "MAX_DECODED_PIXELS", 100):
            self.assertEqual(_post(self.client, _png((10, 10)), "a.png").status_code, 200)  # exactly at the limit
            with mock.patch.object(service, "to_jpeg_bytes") as convert:
                self.assertEqual(_post(self.client, _png((11, 10)), "a.png").status_code, 400)
        convert.assert_not_called()

    def test_not_an_image_or_an_unknown_format_is_refused(self) -> None:
        self.assertEqual(_post(self.client, b"not an image").status_code, 400)
        out = BytesIO()
        Image.new("RGB", (4, 4)).save(out, "GIF")
        self.assertEqual(_post(self.client, out.getvalue(), "a.gif").status_code, 400)

    def test_a_body_that_is_not_multipart_is_refused_with_plain_text(self) -> None:
        r = self.client.post(URL, content=b"raw", headers={"content-type": "application/octet-stream"})
        self.assertEqual(r.status_code, 400)
        self.assertIsInstance(r.json()["detail"], str)  # not the bank parser's {code, line}

    def test_a_missing_file_field_is_refused_with_plain_text(self) -> None:
        r = self.client.post(URL, files={"other": ("a.png", b"x")})
        self.assertEqual(r.status_code, 400)
        self.assertIsInstance(r.json()["detail"], str)

    def test_a_phone_jpeg_with_a_second_picture_inside_is_accepted(self) -> None:
        raw = BytesIO()
        Image.new("RGB", (30, 20)).save(raw, "MPO", save_all=True, append_images=[Image.new("L", (15, 10))])  # an HDR gain map, say
        self.assertEqual(Image.open(BytesIO(raw.getvalue())).format, "MPO")
        img = Image.open(BytesIO(_post(self.client, raw.getvalue(), "a.jpg").content))
        self.assertEqual((img.format, img.size), ("JPEG", (30, 20)))  # the main picture

    def test_every_refusal_has_a_text_detail(self) -> None:
        for r in (_post(self.client, b"%PDF-1", "a.pdf"), _post(self.client, b"junk"),
                  _post(self.client, b"x" * (service.MAX_UPLOAD_BYTES + 1), "a.png")):
            self.assertIsInstance(r.json()["detail"], str)

    def test_nothing_is_written_to_disk(self) -> None:
        with mock.patch("tempfile.SpooledTemporaryFile", side_effect=AssertionError("spooled to disk")), \
             mock.patch("tempfile.TemporaryFile", side_effect=AssertionError("temp file")):
            self.assertEqual(_post(self.client, heic_bytes((64, 64))).status_code, 200)

    def test_the_route_needs_an_officer(self) -> None:
        route = next(r for r in routes.router.routes if getattr(r, "path", "") == URL)
        self.assertIn(require_active_officer, [d.call for d in route.dependant.dependencies])  # type: ignore[attr-defined]


class ConversionSlots(unittest.TestCase):
    def test_at_most_two_conversions_run_at_once(self) -> None:
        running = peak = 0
        guard = threading.Lock()

        def slow(_data: bytes) -> bytes:
            nonlocal running, peak
            with guard:
                running += 1
                peak = max(peak, running)
            time.sleep(0.05)
            with guard:
                running -= 1
            return b"jpeg"

        async def run() -> list[bytes]:
            request = SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(jpeg_slots=asyncio.Semaphore(service.MAX_PARALLEL_JPEG))))
            return await asyncio.gather(*(service.jpeg_of(request, b"x") for _ in range(6)))  # type: ignore[arg-type]

        with mock.patch.object(service, "to_jpeg_bytes", slow):
            self.assertEqual(asyncio.run(run()), [b"jpeg"] * 6)
        self.assertEqual(peak, 2)
        self.assertEqual(service.MAX_PARALLEL_JPEG, 2)


class HeicReading(unittest.TestCase):
    def test_the_engine_reads_heic_like_any_photo(self) -> None:
        raw = heic_bytes((200, 100), orientation=6)
        self.assertTrue(is_heif(raw))
        self.assertFalse(is_heif(_png((4, 4))))
        self.assertFalse(is_heif(b"junk"))
        pages = load_images(raw, normalize_lighting=False)
        self.assertEqual(pages[0].shape[:2], (200, 100))  # rotated upright: height 200, width 100

    def test_heic_headers_are_read_for_the_pixel_budget(self) -> None:
        service.check_image_bytes(heic_bytes((64, 48)))
        with mock.patch.object(service, "MAX_DECODED_PIXELS", 100), self.assertRaises(Exception) as cm:
            service.check_image_bytes(heic_bytes((64, 48)))
        self.assertEqual(getattr(cm.exception, "status_code", None), 400)

    def test_the_converter_handles_every_color_mode_and_leaves_the_input_alone(self) -> None:
        for mode in ("RGB", "RGBA", "L", "P", "CMYK", "I;16"):
            raw = BytesIO()
            Image.new(mode, (30, 20)).save(raw, "TIFF")
            out = Image.open(BytesIO(to_jpeg_bytes(raw.getvalue())))
            self.assertEqual((out.format, out.mode, out.size), ("JPEG", "RGB", (30, 20)), mode)

    def test_conversion_makes_no_full_size_copy_it_does_not_need(self) -> None:
        from PIL import ImageOps

        rgb = BytesIO()
        Image.new("RGB", (30, 20)).save(rgb, "PNG")
        with mock.patch.object(Image.Image, "convert", autospec=True, side_effect=AssertionError("copied")), \
             mock.patch.object(ImageOps, "exif_transpose", wraps=ImageOps.exif_transpose) as transpose:
            to_jpeg_bytes(rgb.getvalue())  # already RGB: no convert()
        self.assertIs(transpose.call_args.kwargs.get("in_place"), True)  # and no second copy for the rotation


if __name__ == "__main__":
    unittest.main()
