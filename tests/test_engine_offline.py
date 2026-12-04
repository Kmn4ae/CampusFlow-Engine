from io import BytesIO
import unittest
from unittest import mock

from PIL import Image

from engine import EngineConfig, ReceiptOcrEngine
from engine.converter import load_images
from engine.parser import ReceiptParser


def _pdf_bytes() -> bytes:
    buf = BytesIO()
    Image.new("RGB", (400, 600), color="white").save(buf, format="PDF")
    return buf.getvalue()


class _BrokenNormalizer:
    def normalize(self, receipt):
        raise ConnectionError("supabase down")


class _FakeBackend:
    def recognize_pages(self, pages):
        return []


class TestEngineOffline(unittest.TestCase):
    def test_pdf_respects_normalize_lighting_flag(self) -> None:
        with mock.patch("engine.converter._normalize_lighting_bgr", side_effect=lambda x: x) as norm:
            load_images(_pdf_bytes(), normalize_lighting=False)
            self.assertEqual(norm.call_count, 0)
            load_images(_pdf_bytes(), normalize_lighting=True)
            self.assertEqual(norm.call_count, 1)

    def test_catalog_failure_does_not_break_ocr(self) -> None:
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=False, normalize_lighting=False)
        eng.backend = _FakeBackend()
        eng.parser = ReceiptParser()
        eng.normalizer = _BrokenNormalizer()
        eng.receipt_store = None

        receipt = eng.process(_pdf_bytes())
        assert receipt.validation is not None
        self.assertTrue(any("supabase down" in w for w in receipt.validation.warnings))


if __name__ == "__main__":
    unittest.main()
