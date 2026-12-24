"""Parse a cache of OCR results again and compare every field with a saved baseline. Run it after each parser rule.

    .venv/bin/python scripts/eval_parser_cache.py --cache output/cache.json --save-baseline output/baseline.json
    .venv/bin/python scripts/eval_parser_cache.py --cache output/cache.json --compare output/baseline.json

The cache is {key: {"raw_lines": [{"tokens": [{"text", "confidence", "bbox", "page"}], "page"}]}} and holds real
receipts: keep it in output/ (.gitignore). Only anonymous ids, field names and counts are printed, and the baseline
stores hashes instead of values. The counts say "read", not "read correctly". Exit code 1 when a field that used to
be read is missing, or when a value changed on a receipt that used to balance: look at that one by eye.
"""

import argparse
import hashlib
import json
import sys
from collections import Counter
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from engine.parser import ReceiptParser  # noqa: E402
from engine.schemas import BoundingBox, OcrLine, OcrToken, ReceiptData, compute_balance  # noqa: E402

FIELDS = (
    "merchant",
    "business_number",
    "transaction_date",
    "approval_number",
    "total_amount",
    "has_items",
    "is_balanced",
)
# Reported when they differ, but not part of the pass/fail gate
WATCHED = ("items", "subtotal", "tax", "discount_amount", "representative", "format_status")


def _digest(value: Any) -> str:
    return hashlib.sha256(repr(value).encode()).hexdigest()[:12]


def to_lines(raw_lines: list[dict[str, Any]]) -> list[OcrLine]:
    return [
        OcrLine(
            tokens=[
                OcrToken(t["text"], t["confidence"], BoundingBox(**t["bbox"]), t.get("page", 1)) for t in line["tokens"]
            ],
            page=line.get("page", 1),
        )
        for line in raw_lines
    ]


def failure(receipt: ReceiptData) -> str:
    """Why the receipt does not balance ("" when it does)."""
    _, expected, diff, balanced, _ = compute_balance(receipt)
    if balanced:
        return ""
    if not expected:  # a garbled 0 is not a total
        return "no_total"
    if not receipt.items:
        return "no_items"
    return "items_under_total" if diff > 0 else "items_over_total"


def snapshot(receipt: ReceiptData) -> dict[str, str]:
    """A hash of each field, "" when the field was not read."""
    val = receipt.validation
    values: dict[str, Any] = {
        "merchant": receipt.merchant_name,
        "business_number": receipt.business_number,
        "transaction_date": receipt.transaction_date,
        "approval_number": receipt.approval_number,
        "total_amount": receipt.total_amount or None,
        "has_items": bool(receipt.items) or None,
        "is_balanced": (val is not None and val.is_balanced) or None,
        "items": [(it.name, it.quantity, it.unit_price, it.amount) for it in receipt.items] or None,
        "subtotal": receipt.subtotal,
        "tax": receipt.tax,
        "discount_amount": receipt.discount_amount,
        "representative": receipt.representative,
        "format_status": val.format_status if val else "",
    }
    out = {name: "" if value in (None, "") else _digest(value) for name, value in values.items()}
    out["failure"] = failure(receipt)
    return out


def evaluate(cache: dict[str, Any]) -> dict[str, dict[str, str]]:
    parser = ReceiptParser()
    return {
        hashlib.sha256(key.encode()).hexdigest()[:6]: snapshot(parser.parse(to_lines(entry["raw_lines"])))
        for key, entry in cache.items()
    }


def differences(base: dict[str, dict[str, str]], now: dict[str, dict[str, str]]) -> list[tuple[str, str, str]]:
    """(kind, receipt id, field) with kind regression / improvement / changed / watched."""
    out: list[tuple[str, str, str]] = []
    for rid in base:
        for name in FIELDS + WATCHED:
            old, new = base[rid][name], now[rid][name]
            if old == new:
                continue
            if name in WATCHED:
                kind = "watched"
            else:
                kind = "regression" if not new else "improvement" if not old else "changed"
            out.append((kind, rid, name))
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Regression check of the receipt parser on a cache of OCR results.")
    ap.add_argument("--cache", type=Path, required=True)
    ap.add_argument("--save-baseline", type=Path, metavar="JSON")
    ap.add_argument("--compare", type=Path, metavar="JSON")
    args = ap.parse_args()

    cache = json.loads(args.cache.read_text(encoding="utf-8"))
    now = evaluate(cache)
    if len(now) != len(cache):
        ap.error("two receipts share an id")
    base = json.loads(args.compare.read_text(encoding="utf-8")) if args.compare else now
    if base.keys() != now.keys():
        ap.error("the baseline was made from another cache")

    print(f"{'receipts: ' + str(len(now)):<20}{'baseline':>9}{'now':>6}")
    for name in FIELDS:
        print(f"{name:<20}{sum(bool(r[name]) for r in base.values()):>9}{sum(bool(r[name]) for r in now.values()):>6}")
    old_fail, new_fail = (Counter(r["failure"] for r in rows.values() if r["failure"]) for rows in (base, now))
    for name in ("no_total", "items_over_total", "items_under_total", "no_items"):
        print(f"  {name:<18}{old_fail[name]:>9}{new_fail[name]:>6}")

    diffs = differences(base, now)
    if args.compare:
        kinds = Counter(kind for kind, _, _ in diffs)
        print(", ".join(f"{kind} {kinds[kind]}" for kind in ("regression", "improvement", "changed", "watched")))
        for kind, rid, name in sorted(diffs):
            print(f"  {kind:<12}{rid}  {name}")
    if args.save_baseline:
        if args.save_baseline.exists():
            ap.error("the baseline exists already: delete it first if it really has to move")
        args.save_baseline.write_text(json.dumps(now, indent=1), encoding="utf-8")
        print(f"saved {args.save_baseline}")
    return int(any(kind == "regression" or kind == "changed" and base[rid]["is_balanced"] for kind, rid, _ in diffs))


if __name__ == "__main__":
    sys.exit(main())
