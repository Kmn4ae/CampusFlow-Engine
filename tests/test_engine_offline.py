from io import BytesIO
from typing import Any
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


class _HalfwayNormalizer:
    """Applies a merchant edit, then fails on the next catalog lookup."""

    def normalize(self, receipt):
        receipt.merchant_name = "CANONICAL"
        raise ConnectionError("GET https://x.supabase.co/rest/v1/items?secret=1")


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
        self.assertTrue(any("ConnectionError" in w for w in receipt.validation.warnings))

    def test_partial_catalog_failure_rolls_back_and_hides_raw_error(self) -> None:
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=False, normalize_lighting=False)
        eng.backend = _FakeBackend()
        eng.parser = ReceiptParser()
        eng.normalizer = _HalfwayNormalizer()
        eng.receipt_store = None

        receipt = eng.process(_pdf_bytes())
        self.assertNotEqual(receipt.merchant_name, "CANONICAL")
        assert receipt.validation is not None
        joined = " ".join(receipt.validation.warnings)
        self.assertIn("카탈로그 보정 실패", joined)
        self.assertNotIn("supabase.co", joined)


    def test_process_reads_the_file_once_for_ocr_and_hash(self) -> None:
        import hashlib
        import tempfile
        from pathlib import Path

        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=False, normalize_lighting=False)
        eng.backend = _FakeBackend()
        eng.parser = ReceiptParser()
        eng.normalizer = None
        eng.receipt_store = None
        data = _pdf_bytes()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "r.pdf"
            path.write_bytes(data)
            with mock.patch("engine.converter.load_images", wraps=load_images) as loader:
                receipt = eng.process(path)
        self.assertEqual(loader.call_args.args[0], data)
        self.assertEqual(receipt.file_hash, hashlib.sha256(data).hexdigest())

    def _retry_engine(self, sharpness: float, *, side_effect: Exception | None = None):
        retry = mock.Mock()
        if side_effect is not None:
            retry.recognize_pages.side_effect = side_effect
        else:
            retry.recognize_pages.return_value = []
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=True, normalize_lighting=False)
        eng.backend = _FakeBackend()
        eng.parser = ReceiptParser()
        eng.normalizer = None
        eng.receipt_store = None
        eng._unwarp_backend = retry
        with mock.patch("engine.converter.measure_sharpness", return_value=sharpness):
            receipt = eng.process(_pdf_bytes())
        return receipt, retry

    def test_rejected_receipt_on_good_image_skips_retry(self) -> None:
        receipt, retry = self._retry_engine(sharpness=500.0)
        assert receipt.validation is not None
        self.assertEqual(receipt.validation.format_status, "reject")
        retry.recognize_pages.assert_not_called()

    def test_poor_image_review_still_retries(self) -> None:
        receipt, retry = self._retry_engine(sharpness=1.0)
        assert receipt.validation is not None
        self.assertEqual(receipt.validation.format_status, "review")
        retry.recognize_pages.assert_called_once()

    def test_unwarp_retry_failure_adds_warning_without_raw_message(self) -> None:
        receipt, _ = self._retry_engine(
            sharpness=1.0, side_effect=RuntimeError("/secret/model/path failed")
        )
        assert receipt.validation is not None
        joined = " ".join(receipt.validation.warnings)
        self.assertIn("2차 구김 펴기 인식 실패 (RuntimeError)", joined)
        self.assertNotIn("/secret/model/path", joined)

    def test_close_only_closes_owned_stores(self) -> None:
        injected = mock.Mock()
        owned = mock.Mock()
        with (
            mock.patch("engine.ocr_paddle.PaddleOcrBackend"),
            mock.patch("engine.get_supabase_credentials", return_value=None),
            mock.patch("engine.SQLiteCatalogStore", return_value=owned),
        ):
            with ReceiptOcrEngine(EngineConfig(enable_normalizer=True)):
                pass
            owned.close.assert_called_once()

            with ReceiptOcrEngine(EngineConfig(enable_normalizer=True), catalog_store=injected):
                pass
            injected.close.assert_not_called()

    def test_scoped_shares_models_and_swaps_stores(self) -> None:
        base: Any = object.__new__(ReceiptOcrEngine)
        base.config = EngineConfig(auto_retry_unwarping=True, normalize_lighting=False)
        base.backend = _FakeBackend()
        base._unwarp_backend = None
        base.parser = ReceiptParser()
        base.catalog_store = base.receipt_store = base.storage_store = base.normalizer = None
        base._owned_stores = []
        loads = []
        with mock.patch("engine.ocr_paddle.PaddleOcrBackend", side_effect=lambda cfg: loads.append(cfg) or _FakeBackend()):
            catalog, receipts = mock.Mock(), mock.Mock()
            a = base.scoped(catalog_store=catalog, receipt_store=receipts, storage_store=None)
            b = base.scoped(catalog_store=None, receipt_store=None, storage_store=None)
        self.assertEqual(len(loads), 1)  # the unwarp model is loaded once, on the shared engine
        self.assertIs(a.backend, base.backend)
        self.assertIs(a._unwarp_backend, b._unwarp_backend)
        self.assertIs(a.receipt_store, receipts)
        self.assertIsNone(base.receipt_store)
        self.assertIsNotNone(a.normalizer)
        self.assertIsNone(b.normalizer)
        a.close()
        receipts.close.assert_not_called()  # caller-owned stores stay open

    def _make_line(self, text: str, idx: int) -> Any:
        from engine.schemas import BoundingBox, OcrLine, OcrToken

        y1 = float(idx * 24)
        return OcrLine(
            tokens=[OcrToken(text=text, confidence=0.95, bbox=BoundingBox(0, y1, 200, y1 + 20), page=1)],
            page=1,
        )

    def test_lighting_retry_recovers_missing_approval_on_raw_pages(self) -> None:
        base_texts = ["샘플식당", "220-81-62517", "2026-12-20 01:01:32", "상품명 수량 금액", "음료 1 5,000", "합계 5,000"]
        pass1_lines = [self._make_line(t, i) for i, t in enumerate(base_texts)]
        pass2_lines = [self._make_line(t, i) for i, t in enumerate(base_texts + ["승인번호: 00112233"])]

        backend = mock.Mock()
        backend.recognize_pages.side_effect = [pass1_lines, pass2_lines]
        unwarp = mock.Mock()

        eng: Any = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=True, normalize_lighting=True)
        eng.backend = backend
        eng._unwarp_backend = unwarp
        eng.parser = ReceiptParser()
        eng.normalizer = None
        eng.receipt_store = None

        with mock.patch("engine.converter.measure_sharpness", return_value=500.0):
            receipt = eng.process(_pdf_bytes())

        self.assertEqual(backend.recognize_pages.call_count, 2)
        unwarp.recognize_pages.assert_not_called()
        self.assertEqual(receipt.approval_number, "00112233")
        assert receipt.validation is not None
        self.assertEqual(receipt.validation.format_status, "pass")

    def test_lighting_retry_skipped_when_pass1_passes_or_is_empty(self) -> None:
        ok_texts = [
            "샘플식당",
            "220-81-62517",
            "2026-12-20 01:01:32",
            "상품명 수량 금액",
            "음료 1 5,000",
            "합계 5,000",
            "승인번호: 00112233",
        ]
        for lines in ([self._make_line(t, i) for i, t in enumerate(ok_texts)], []):
            backend = mock.Mock()
            backend.recognize_pages.return_value = lines
            eng: Any = object.__new__(ReceiptOcrEngine)
            eng.config = EngineConfig(auto_retry_unwarping=False, normalize_lighting=True)
            eng.backend = backend
            eng._unwarp_backend = None
            eng.parser = ReceiptParser()
            eng.normalizer = None
            eng.receipt_store = None
            with mock.patch("engine.converter.measure_sharpness", return_value=500.0):
                eng.process(_pdf_bytes())
            self.assertEqual(backend.recognize_pages.call_count, 1)

if __name__ == "__main__":
    unittest.main()
