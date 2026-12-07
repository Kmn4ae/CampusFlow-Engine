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
        if source_filename == "learnfail.jpg":
            raise RuntimeError("db down")
        _FakeEngine.learned.append(source_filename)
        return None


class TestIngestFolder(unittest.TestCase):
    def _run(self, names: tuple[str, ...]) -> tuple[str, int | None]:
        """Run main() on a temp folder; return (stdout, SystemExit code or None)."""
        _FakeEngine.learned = []
        code = None
        with tempfile.TemporaryDirectory() as d:
            for name in names:
                (Path(d) / name).write_bytes(b"x")
            out = io.StringIO()
            with (
                mock.patch.object(ingest_folder, "ReceiptOcrEngine", _FakeEngine),
                mock.patch.object(sys, "argv", ["ingest_folder.py", d]),
                redirect_stdout(out),
            ):
                try:
                    ingest_folder.main()
                except SystemExit as exc:
                    code = exc.code
        return out.getvalue(), code

    def test_failures_counted_apart_from_skips_and_exit_nonzero(self) -> None:
        out, code = self._run(("a.jpg", "broken.jpg", "learnfail.jpg", "rejected.jpg", "nototal.jpg"))
        # The reject is never learned; broken/learn-failing files do not stop the batch
        self.assertEqual(sorted(_FakeEngine.learned), ["a.jpg", "nototal.jpg"])
        # skipped = intended reject only; failed = process + learn exceptions, no double count
        self.assertIn("inserted=2, duplicates=0 (images_backfilled=0), skipped=1, failed=2", out)
        self.assertEqual(code, 1)

    def test_only_rejects_exit_zero(self) -> None:
        out, code = self._run(("a.jpg", "rejected.jpg"))
        self.assertIn("inserted=1, duplicates=0 (images_backfilled=0), skipped=1, failed=0", out)
        self.assertIn(code, (None, 0))


if __name__ == "__main__":
    unittest.main()
