from io import BytesIO
from pathlib import Path

import xlsxwriter

from .schemas import ReceiptData, compute_balance


def export_excel(
    receipts: list[ReceiptData],
    output_path: str | Path | None = None,
) -> bytes:
    """Export one or more ReceiptData records to an Excel workbook.

    Produces two sheets:
    - 요약 (Summary): one row per receipt with validation status.
    - 품목상세 (LineItems): all line items linked by receipt index.

    Returns the workbook bytes (useful for SaaS HTTP responses), and also
    writes to disk if ``output_path`` is provided.
    """
    buffer = BytesIO()
    # OCR and operator text (store, representative, item names) is data: "=..." must stay text, never
    # become a formula that runs when the recipient opens the workbook
    workbook = xlsxwriter.Workbook(buffer, {"in_memory": True, "strings_to_formulas": False, "strings_to_urls": False})

    header_fmt = workbook.add_format({"bold": True, "bg_color": "#EEF2F7", "border": 1})
    money_fmt = workbook.add_format({"num_format": "#,##0"})

    summary_ws = workbook.add_worksheet("요약")
    summary_headers = [
        "번호",
        "가맹점명",
        "사업자번호",
        "대표자",
        "승인번호",
        "거래일시",
        "공급가액",
        "부가세",
        "할인금액",
        "총합계",
        "품목합계",
        "검산일치",
        "차액",
    ]
    for col, title in enumerate(summary_headers):
        summary_ws.write(0, col, title, header_fmt)

    items_ws = workbook.add_worksheet("품목상세")
    item_headers = [
        "영수증번호",
        "가맹점명",
        "품목명",
        "바코드",
        "수량",
        "단가",
        "금액",
        "신뢰도",
    ]
    for col, title in enumerate(item_headers):
        items_ws.write(0, col, title, header_fmt)

    item_row = 1
    for idx, receipt in enumerate(receipts, start=1):
        # Recomputed: an edited receipt's cached validation may be stale or missing
        items_sum, _, diff, is_balanced, _ = compute_balance(receipt)
        summary_ws.write(idx, 0, idx)
        summary_ws.write(idx, 1, receipt.merchant_name)
        summary_ws.write(idx, 2, receipt.business_number)
        summary_ws.write(idx, 3, receipt.representative)
        summary_ws.write_string(idx, 4, receipt.approval_number)
        summary_ws.write(idx, 5, receipt.transaction_date)
        summary_ws.write(idx, 6, receipt.subtotal if receipt.subtotal is not None else "", money_fmt)
        summary_ws.write(idx, 7, receipt.tax if receipt.tax is not None else "", money_fmt)
        summary_ws.write(idx, 8, receipt.discount_amount if receipt.discount_amount is not None else "", money_fmt)
        summary_ws.write(idx, 9, receipt.total_amount if receipt.total_amount is not None else "", money_fmt)
        summary_ws.write(idx, 10, items_sum, money_fmt)
        summary_ws.write(idx, 11, "OK" if is_balanced else "CHECK")
        summary_ws.write(idx, 12, diff, money_fmt)

        for item in receipt.items:
            items_ws.write(item_row, 0, idx)
            items_ws.write(item_row, 1, receipt.merchant_name)
            items_ws.write(item_row, 2, item.name)
            items_ws.write(item_row, 3, item.barcode)
            items_ws.write(item_row, 4, item.quantity)
            items_ws.write(item_row, 5, item.unit_price if item.unit_price is not None else "", money_fmt)
            items_ws.write(item_row, 6, item.amount, money_fmt)
            items_ws.write(item_row, 7, round(item.confidence, 3))
            item_row += 1

    workbook.close()
    excel_bytes = buffer.getvalue()

    if output_path is not None:
        dest = Path(output_path)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(excel_bytes)

    return excel_bytes
