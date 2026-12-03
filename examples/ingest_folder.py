"""Batch-ingest a folder of receipt images/PDFs into Supabase (or local SQLite)."""

import argparse
from pathlib import Path

from engine import EngineConfig, ReceiptOcrEngine


def main() -> None:
    parser = argparse.ArgumentParser(description="Batch-ingest receipt files into DB.")
    parser.add_argument("folder", type=Path, help="Folder containing receipt images/PDFs")
    args = parser.parse_args()

    engine = ReceiptOcrEngine(EngineConfig())
    mode = "Supabase" if engine.receipt_store is not None else "Local SQLite"
    print(f"Target store: {mode}")

    exts = {".jpg", ".jpeg", ".png", ".webp", ".pdf"}
    files = sorted(p for p in args.folder.iterdir() if p.is_file() and p.suffix.lower() in exts)
    for path in files:
        receipt = engine.process(path)
        val = receipt.validation
        if val and val.is_balanced:
            rid = engine.learn(receipt, source_filename=path.name)
            print(f"[OK] {path.name} -> {receipt.merchant_name} ({receipt.total_amount:,}원, db_id={rid})")
        else:
            print(f"[SKIP/CHECK] {path.name} -> unbalanced or incomplete ({val.warnings if val else ''})")


if __name__ == "__main__":
    main()
