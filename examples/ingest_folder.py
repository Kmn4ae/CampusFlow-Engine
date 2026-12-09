"""Batch-ingest a folder of receipt images/PDFs into Supabase DB + Storage (or local SQLite)."""

import argparse
from pathlib import Path

from engine import EngineConfig, ReceiptOcrEngine


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Batch-ingest receipt files into Supabase DB & Storage (with dedup guard)."
    )
    parser.add_argument("folder", type=Path, help="Folder containing receipt images/PDFs")
    parser.add_argument(
        "--no-upload",
        action="store_true",
        help="Skip uploading original receipt files to Supabase Storage.",
    )
    parser.add_argument(
        "--allow-duplicate",
        action="store_true",
        help="Insert rows even if a matching file_hash or fingerprint already exists.",
    )
    args = parser.parse_args()

    cfg = EngineConfig(upload_receipt_images=not args.no_upload)
    engine = ReceiptOcrEngine(cfg)
    mode = "Supabase (DB + Storage)" if engine.receipt_store is not None else "Local SQLite"
    print(f"Target store: {mode}")

    exts = {".jpg", ".jpeg", ".png", ".webp", ".pdf"}
    files = sorted(p for p in args.folder.iterdir() if p.is_file() and p.suffix.lower() in exts)

    inserted = 0
    duplicates = 0
    backfilled = 0
    skipped = 0  # intended skips: unbalanced / rejected receipts
    failed = 0  # exceptions from process() or learn()

    try:
        for path in files:
            try:
                receipt = engine.process(path)
            except Exception as exc:  # one broken file must not stop the batch
                failed += 1
                print(f"[ERROR] {path.name} -> {exc}")
                continue
            val = receipt.validation
            if val and val.is_balanced and val.format_status != "reject":
                try:
                    res = engine.learn(
                        receipt,
                        source_filename=path.name,
                        source_file=path,
                        upload_image=not args.no_upload,
                        allow_duplicate=args.allow_duplicate,
                    )
                except Exception as exc:
                    failed += 1
                    print(f"[ERROR] {path.name} -> {exc}")
                    continue
                if res is None:
                    inserted += 1
                    print(f"[OK] {path.name} -> {receipt.merchant_name} ({receipt.total_amount or 0:,}원, local)")
                elif res.is_duplicate and res.image_backfilled:
                    duplicates += 1
                    backfilled += 1
                    print(
                        f"[DUPLICATE+IMAGE] {path.name} -> existing id={res.receipt_id} "
                        f"({res.duplicate_reason}), uploaded image={res.image_path}"
                    )
                elif res.is_duplicate:
                    duplicates += 1
                    print(
                        f"[DUPLICATE] {path.name} -> existing id={res.receipt_id} "
                        f"({res.duplicate_reason}), skipped"
                    )
                else:
                    inserted += 1
                    img_str = f", image={res.image_path}" if res.image_path else ""
                    print(
                        f"[OK] {path.name} -> {receipt.merchant_name} "
                        f"({receipt.total_amount or 0:,}원, db_id={res.receipt_id}{img_str})"
                    )
            else:
                skipped += 1
                print(f"[SKIP/CHECK] {path.name} -> unbalanced, rejected or incomplete ({val.warnings if val else ''})")
    finally:
        if hasattr(engine, "close"):
            engine.close()

    print(
        f"\nSummary: inserted={inserted}, duplicates={duplicates} "
        f"(images_backfilled={backfilled}), skipped={skipped}, failed={failed}"
    )
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
