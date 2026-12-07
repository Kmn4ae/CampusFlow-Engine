from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "examples"))
import ingest_folder  # noqa: E402

from engine.schemas import LineItem, ReceiptData, ReceiptValidation  # noqa: E402


def _receipt(status: str, total: int | None = 1000) -> ReceiptData:
    return ReceiptData(
        merchant_name="샘플",
        total_amount=total,
        items=[LineItem(name="껌", amount=1000)],
        validation=ReceiptValidation(
            items_sum=1000, expected_total=total, diff_amount=0, is_balanced=True,
            has_low_confidence=False, format_status=status,
        ),
    )


class _FakeEngine:
    receipt_store = None

    def __init__(self, cfg) -> None:
        self.learned: list[str] = []

    def process(self, path: Path) -> ReceiptData:
        if path.name == "broken.jpg":
            raise ValueError("cannot identify image file")
        return _receipt("reject" if path.name == "rejected.jpg" else "pass", None if path.name == "nototal.jpg" else 1000)

    def learn(self, receipt, source_filename, **kwargs):
        _FakeEngine.learned.append(source_filename)
        return None


class TestIngestFolder(unittest.TestCase):
    def test_batch_skips_rejects_and_broken_files_and_handles_missing_total(self) -> None:
        _FakeEngine.learned = []
        with tempfile.TemporaryDirectory() as d:
            for name in ("a.jpg", "broken.jpg", "rejected.jpg", "nototal.jpg"):
                (Path(d) / name).write_bytes(b"x")
            out = io.StringIO()
            with (
                mock.patch.object(ingest_folder, "ReceiptOcrEngine", _FakeEngine),
                mock.patch.object(sys, "argv", ["ingest_folder.py", d]),
                redirect_stdout(out),
            ):
                ingest_folder.main()
        # The reject is never stored or learned; the broken file does not stop the batch
        self.assertEqual(sorted(_FakeEngine.learned), ["a.jpg", "nototal.jpg"])
        self.assertIn("inserted=2", out.getvalue())
        self.assertIn("skipped=2", out.getvalue())


if __name__ == "__main__":
    unittest.main()
