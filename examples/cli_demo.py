import argparse
import json
from pathlib import Path

from engine import EngineConfig, ReceiptOcrEngine, export_excel


def main() -> None:
    parser = argparse.ArgumentParser(description="Run receipt OCR engine on a single file.")
    parser.add_argument("input_path", type=Path, help="Path to receipt PDF or image")
    parser.add_argument(
        "--excel",
        type=Path,
        default=Path("output/receipt_settlement.xlsx"),
        help="Output Excel path",
    )
    parser.add_argument(
        "--unwarp",
        action="store_true",
        help="Enable PaddleOCR document unwarping for crumpled receipts",
    )
    args = parser.parse_args()

    config = EngineConfig(use_doc_unwarping=args.unwarp)
    with ReceiptOcrEngine(config) as engine:
        receipt = engine.process(args.input_path)

    print(json.dumps(receipt.to_dict(), ensure_ascii=False, indent=2))
    export_excel([receipt], output_path=args.excel)
    print(f"Saved Excel: {args.excel}")


if __name__ == "__main__":
    main()
