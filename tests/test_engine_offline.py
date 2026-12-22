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
        backend = mock.Mock()
        backend.recognize_pages.return_value = []
        backend.unwarp.return_value = ["the flattened page"]
        backend.unwarp.side_effect = side_effect
        eng: Any = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=True, normalize_lighting=False)
        eng.backend = backend
        eng.parser = ReceiptParser()
        eng.normalizer = None
        eng.receipt_store = None
        with mock.patch("engine.converter.measure_sharpness", return_value=sharpness):
            receipt = eng.process(_pdf_bytes())
        return receipt, backend

    def test_rejected_receipt_on_good_image_skips_retry(self) -> None:
        receipt, backend = self._retry_engine(sharpness=500.0)
        assert receipt.validation is not None
        self.assertEqual(receipt.validation.format_status, "reject")
        backend.unwarp.assert_not_called()
        backend.recognize_pages.assert_called_once()

    def test_poor_image_review_still_retries(self) -> None:
        receipt, backend = self._retry_engine(sharpness=1.0)
        assert receipt.validation is not None
        self.assertEqual(receipt.validation.format_status, "review")
        first, second = backend.recognize_pages.call_args_list
        backend.unwarp.assert_called_once_with(*first.args)  # the page as it was read the first time...
        self.assertEqual(second.args, (["the flattened page"],))  # ...is flattened and read again by the same models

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
        base.parser = ReceiptParser()
        base.catalog_store = base.receipt_store = base.storage_store = base.normalizer = None
        base._owned_stores = []
        catalog, receipts = mock.Mock(), mock.Mock()
        a = base.scoped(catalog_store=catalog, receipt_store=receipts, storage_store=None)
        b = base.scoped(catalog_store=None, receipt_store=None, storage_store=None)
        self.assertIs(a.backend, base.backend)
        self.assertIs(b.backend, base.backend)
        self.assertIs(a.receipt_store, receipts)
        self.assertIsNone(base.receipt_store)
        self.assertFalse(a.normalizer.merchant_only)
        self.assertIsNone(b.normalizer)
        name_only = base.scoped(catalog_store=catalog, receipt_store=None, storage_store=None, merchant_only=True)
        self.assertTrue(name_only.normalizer.merchant_only)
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

        eng: Any = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=True, normalize_lighting=True)
        eng.backend = backend
        eng.parser = ReceiptParser()
        eng.normalizer = None
        eng.receipt_store = None

        with mock.patch("engine.converter.measure_sharpness", return_value=500.0):
            receipt = eng.process(_pdf_bytes())

        self.assertEqual(backend.recognize_pages.call_count, 2)
        backend.unwarp.assert_not_called()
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
            eng.parser = ReceiptParser()
            eng.normalizer = None
            eng.receipt_store = None
            with mock.patch("engine.converter.measure_sharpness", return_value=500.0):
                eng.process(_pdf_bytes())
            self.assertEqual(backend.recognize_pages.call_count, 1)

if __name__ == "__main__":
    unittest.main()


class _Stores:
    """Receipt store and storage that record what the engine hands them."""

    def __init__(self, dup=None) -> None:
        self.dup = dup
        self.uploads: list[dict[str, Any]] = []
        self.saved: list[Any] = []
        self.receipt_store = mock.Mock()
        self.receipt_store.find_duplicate.side_effect = lambda **_kw: self.dup
        self.receipt_store.save_receipt.side_effect = lambda receipt, **kw: self.saved.append((receipt.file_hash, kw)) or 7
        self.storage_store: Any = mock.Mock()
        self.storage_store.upload_receipt_file.side_effect = self._upload

    def _upload(self, source, **kw):
        self.uploads.append({"source": source, **kw})
        return "u/2026/12/object.jpg"


def _learning_engine(stores: _Stores) -> Any:
    eng: Any = object.__new__(ReceiptOcrEngine)
    eng.config = EngineConfig(upload_receipt_images=True)
    eng.normalizer = None
    eng.receipt_store, eng.storage_store = stores.receipt_store, stores.storage_store
    return eng


class TestTwoStageProcess(unittest.TestCase):
    def _engine(self) -> Any:
        eng: Any = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig(auto_retry_unwarping=False, normalize_lighting=False)
        eng.backend = mock.Mock(wraps=_FakeBackend())
        eng.parser = ReceiptParser()
        eng.normalizer = mock.Mock()
        eng.receipt_store = mock.Mock()
        eng.receipt_store.find_duplicate.return_value = None
        return eng

    def test_ocr_pass_needs_no_catalog_or_receipt_store(self) -> None:
        eng = self._engine()
        found = eng.ocr_pass(_pdf_bytes())
        eng.backend.recognize_pages.assert_called_once()
        eng.normalizer.normalize.assert_not_called()
        eng.receipt_store.find_duplicate.assert_not_called()
        self.assertEqual(found.receipt.file_hash, "")  # hashing belongs to the second stage

    def test_postprocess_needs_no_ocr(self) -> None:
        eng = self._engine()
        found = eng.ocr_pass(_pdf_bytes())
        eng.backend.reset_mock()
        with mock.patch("engine.converter.load_images", side_effect=AssertionError("re-read")):
            receipt = eng.postprocess(found, user_id="u1")
        eng.backend.recognize_pages.assert_not_called()
        eng.normalizer.normalize.assert_called_once()
        eng.receipt_store.find_duplicate.assert_called_once()
        self.assertEqual(eng.receipt_store.find_duplicate.call_args.kwargs["user_id"], "u1")
        self.assertTrue(receipt.file_hash)

    def test_process_is_exactly_the_two_stages(self) -> None:
        data = _pdf_bytes()
        whole = self._engine().process(data, user_id="u1")
        eng = self._engine()
        split = eng.postprocess(eng.ocr_pass(data), user_id="u1")
        self.assertEqual(whole, split)


class TestHeicArchive(unittest.TestCase):
    def setUp(self) -> None:
        import hashlib

        from tests.heic_fixture import heic_bytes

        self.heic = heic_bytes((120, 80), orientation=6)
        self.hash = hashlib.sha256(self.heic).hexdigest()
        self.sha = lambda b: hashlib.sha256(b).hexdigest()

    def _receipt(self, **kw):
        from engine.schemas import ReceiptData

        return ReceiptData(merchant_name="Cafe", business_number="2208162517", total_amount=1000, file_hash=self.hash, **kw)

    def test_the_jpeg_is_archived_while_the_receipt_keeps_the_heic_hash(self) -> None:
        from PIL import Image

        stores = _Stores()
        receipt = self._receipt()
        _learning_engine(stores).learn(receipt, source_filename="IMG_0001.HEIC", source_file=self.heic, user_id="u1")
        (up,) = stores.uploads
        self.assertEqual(up["filename"], "receipt.jpg")
        self.assertEqual(Image.open(BytesIO(up["source"])).format, "JPEG")
        self.assertEqual(Image.open(BytesIO(up["source"])).size, (80, 120))  # upright
        self.assertEqual(up["file_hash"], self.sha(up["source"]))  # the store re-checks the bytes it is given
        self.assertEqual(receipt.file_hash, self.hash)  # duplicate detection still speaks about the original file
        self.assertEqual(stores.saved[0][0], self.hash)
        self.assertEqual(stores.receipt_store.find_duplicate.call_args.kwargs["file_hash"], self.hash)
        self.assertEqual(stores.saved[0][1]["image_path"], "u/2026/12/object.jpg")

    def test_a_heic_that_changed_since_ocr_is_still_refused(self) -> None:
        from engine.supabase_store import FILE_CHANGED_MESSAGE
        from tests.heic_fixture import heic_bytes

        stores = _Stores()
        with self.assertRaisesRegex(ValueError, FILE_CHANGED_MESSAGE):
            _learning_engine(stores).learn(self._receipt(), source_filename="a.heic", source_file=heic_bytes((10, 10)))
        self.assertEqual(stores.uploads, [])

    def test_other_photos_are_archived_untouched(self) -> None:
        stores = _Stores()
        png = BytesIO()
        Image.new("RGB", (8, 8)).save(png, "PNG")
        receipt = self._receipt()
        receipt.file_hash = self.sha(png.getvalue())
        _learning_engine(stores).learn(receipt, source_filename="r.png", source_file=png.getvalue())
        (up,) = stores.uploads
        self.assertEqual((up["source"], up["filename"], up["file_hash"]), (png.getvalue(), "r.png", receipt.file_hash))

    def test_a_cut_off_heic_is_refused_before_anything_is_written(self) -> None:
        import os

        from engine import ArchiveImageError

        out = BytesIO()
        Image.frombytes("RGB", (400, 300), os.urandom(400 * 300 * 3)).save(out, "HEIF", quality=60)
        bad = out.getvalue()[: out.tell() // 2]
        with Image.open(BytesIO(bad)) as img:
            self.assertEqual(img.format, "HEIF")  # the header is fine, so the upload check lets it in
        for file_hash in (self.sha(bad), ""):
            stores = _Stores()
            eng = _learning_engine(stores)
            eng.normalizer = mock.Mock()
            receipt = self._receipt()
            receipt.file_hash = file_hash
            with self.assertRaises(ArchiveImageError):
                eng.learn(receipt, source_filename="a.heic", source_file=bad)
            eng.normalizer.learn.assert_not_called()  # the catalog is not taught from a photo that cannot be kept
            self.assertEqual((stores.uploads, stores.saved), ([], []))
            stores.receipt_store.find_duplicate.assert_not_called()

    def test_running_out_of_memory_is_not_reported_as_a_corrupt_photo(self) -> None:
        stores = _Stores()
        with mock.patch("engine.converter.to_jpeg_bytes", side_effect=MemoryError), self.assertRaises(MemoryError):
            _learning_engine(stores).learn(self._receipt(), source_filename="a.heic", source_file=self.heic)
        self.assertEqual(stores.uploads, [])

    def test_a_changed_file_is_still_reported_as_changed_before_it_is_decoded(self) -> None:
        from engine.supabase_store import FILE_CHANGED_MESSAGE

        stores = _Stores()
        with self.assertRaisesRegex(ValueError, FILE_CHANGED_MESSAGE):
            _learning_engine(stores).learn(self._receipt(), source_filename="a.heic", source_file=b"not an image at all")

    def test_a_pdf_named_heic_is_archived_as_a_pdf(self) -> None:
        stores = _Stores()
        pdf = _pdf_bytes()
        receipt = self._receipt()
        receipt.file_hash = self.sha(pdf)
        _learning_engine(stores).learn(receipt, source_filename="scan.HEIC", source_file=pdf)
        (up,) = stores.uploads
        self.assertEqual((up["source"], up["filename"]), (pdf, "receipt.pdf"))

    def test_a_non_heic_photo_named_heic_is_archived_under_its_real_type(self) -> None:
        for fmt, ext in (("JPEG", ".jpg"), ("PNG", ".png")):
            stores = _Stores()
            raw = BytesIO()
            Image.new("RGB", (8, 8)).save(raw, fmt)
            receipt = self._receipt()
            receipt.file_hash = self.sha(raw.getvalue())
            _learning_engine(stores).learn(receipt, source_filename="IMG_0001.HEIC", source_file=raw.getvalue())
            (up,) = stores.uploads
            self.assertEqual((up["source"], up["filename"]), (raw.getvalue(), "receipt" + ext))

    def test_a_duplicate_without_an_image_gets_the_jpeg_backfilled(self) -> None:
        from engine.supabase_store import DuplicateMatch

        stores = _Stores(dup=DuplicateMatch(receipt_id=5, match_type="file_hash", image_path=""))
        result = _learning_engine(stores).learn(self._receipt(), source_filename="a.heic", source_file=self.heic)
        self.assertTrue(result.image_backfilled)
        self.assertEqual(stores.uploads[0]["filename"], "receipt.jpg")
        stores.receipt_store.update_image_path.assert_called_once_with(5, "u/2026/12/object.jpg")

    def test_the_real_storage_store_keeps_it_as_a_jpeg_object(self) -> None:
        from engine.supabase_store import SupabaseStorageStore
        from tests.test_supabase_store import _FakeHttpClient

        fake = _FakeHttpClient()
        storage = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", bucket="receipt-images", client=fake)
        stores = _Stores()
        stores.storage_store = storage
        eng = _learning_engine(stores)
        eng.storage_store = storage
        receipt = self._receipt()
        eng.learn(receipt, source_filename="IMG_0001.HEIC", source_file=self.heic, user_id="u1")
        (path, (body, headers)), = [(k, v) for k, v in fake.objects.items()]
        self.assertTrue(path.endswith(".jpg"))
        self.assertEqual(headers["Content-Type"], "image/jpeg")
        self.assertEqual(Image.open(BytesIO(body)).format, "JPEG")
        self.assertEqual(receipt.file_hash, self.hash)

    def test_the_real_storage_store_does_not_label_a_jpeg_named_heic_as_heic(self) -> None:
        from engine.supabase_store import SupabaseStorageStore
        from tests.test_supabase_store import _FakeHttpClient

        fake = _FakeHttpClient()
        storage = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", bucket="receipt-images", client=fake)
        stores = _Stores()
        eng = _learning_engine(stores)
        eng.storage_store = storage
        raw = BytesIO()
        Image.new("RGB", (8, 8)).save(raw, "JPEG")
        receipt = self._receipt()
        receipt.file_hash = self.sha(raw.getvalue())
        eng.learn(receipt, source_filename="IMG_0001.HEIC", source_file=raw.getvalue(), user_id="u1")
        ((path, (_, headers)),) = fake.objects.items()
        self.assertTrue(path.endswith(".jpg"))
        self.assertEqual(headers["Content-Type"], "image/jpeg")
