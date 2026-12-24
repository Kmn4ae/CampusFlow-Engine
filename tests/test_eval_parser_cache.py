"""scripts/eval_parser_cache.py must notice every lost value and never show what a receipt says. All receipts are made up."""

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "eval_parser_cache.py"
_spec = importlib.util.spec_from_file_location("eval_parser_cache", SCRIPT)
assert _spec is not None and _spec.loader is not None
harness = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(harness)

GOOD = ("테스트상점", "123-45-67890", "2026-12-03", "가상음료 5,000 1 5,000", "합계 5,000", "승인번호 30012345")


def _entry(rows: tuple[str, ...]) -> dict[str, Any]:
    """One receipt of the cache, one token per printed row."""
    return {
        "raw_lines": [
            {
                "tokens": [
                    {
                        "text": text,
                        "confidence": 0.95,
                        "bbox": {"x1": 20, "y1": n * 40, "x2": 330, "y2": n * 40 + 24},
                        "page": 1,
                    }
                ],
                "page": 1,
            }
            for n, text in enumerate(rows)
        ]
    }


class TestEvalParserCache(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache, self.baseline = Path(tmp.name) / "cache.json", Path(tmp.name) / "baseline.json"

    def _run(self, option: str, **receipts: tuple[str, ...]) -> tuple[int, str]:
        """(exit code, output) of the script on these receipts."""
        self.cache.write_text(json.dumps({k: _entry(rows) for k, rows in receipts.items()}), encoding="utf-8")
        out = io.StringIO()
        argv = [str(SCRIPT), "--cache", str(self.cache), option, str(self.baseline)]
        with patch("sys.argv", argv), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            try:
                code = harness.main()
            except SystemExit as e:
                code = int(e.code or 0)
        return code, out.getvalue()

    def _compare(self, before: tuple[str, ...], after: tuple[str, ...]) -> tuple[int, str]:
        self.assertEqual(self._run("--save-baseline", shop_photo=before)[0], 0)
        return self._run("--compare", shop_photo=after)

    def test_nothing_changed(self) -> None:
        code, out = self._compare(GOOD, GOOD)
        self.assertEqual(code, 0)
        self.assertIn("regression 0, improvement 0, changed 0, watched 0", out)

    def test_a_lost_value_fails(self) -> None:
        code, out = self._compare(GOOD, GOOD[:-1])
        self.assertEqual(code, 1)
        self.assertRegex(out, r"regression +[0-9a-f]{6}  approval_number")

    def test_a_found_value_passes(self) -> None:
        code, out = self._compare(GOOD[:-1], GOOD)
        self.assertEqual(code, 0)
        self.assertRegex(out, r"improvement +[0-9a-f]{6}  approval_number")

    def test_another_value_fails_only_on_a_receipt_that_balanced(self) -> None:
        other = (*GOOD[:-1], "승인번호 30012346")
        code, out = self._compare(GOOD, other)
        self.assertEqual(code, 1)
        self.assertRegex(out, r"changed +[0-9a-f]{6}  approval_number")

        self.baseline.unlink()
        no_items = tuple(row for row in GOOD if "가상음료" not in row)
        self.assertEqual(self._compare(no_items, (*no_items[:-1], "승인번호 30012346"))[0], 0)

    def test_why_receipts_do_not_balance(self) -> None:
        _, out = self._run(
            "--save-baseline",
            a=(*GOOD[:3], "가상음료 5,000 1 5,000"),
            b=(*GOOD[:3], "합계 5,000"),
            c=(*GOOD[:4], "합계 9,000"),
            d=(*GOOD[:4], "합계 3,000"),
        )
        for name in ("no_total", "no_items", "items_under_total", "items_over_total"):
            self.assertRegex(out, rf"{name} +1 +1\n")

    def test_receipt_text_is_neither_printed_nor_stored(self) -> None:
        _, out = self._compare(GOOD, GOOD[:4])
        shown = out + self.baseline.read_text(encoding="utf-8")
        for secret in ("테스트상점", "123-45-67890", "2026-12", "가상음료", "5,000", "30012345", "shop_photo"):
            self.assertNotIn(secret, shown)

    def test_a_baseline_is_not_overwritten_or_used_for_another_cache(self) -> None:
        self._run("--save-baseline", shop_photo=GOOD)
        saved = self.baseline.read_bytes()
        self.assertEqual(self._run("--save-baseline", shop_photo=GOOD[:4])[0], 2)
        self.assertEqual(self.baseline.read_bytes(), saved)
        self.assertEqual(self._run("--compare", other_photo=GOOD)[0], 2)


if __name__ == "__main__":
    unittest.main()
