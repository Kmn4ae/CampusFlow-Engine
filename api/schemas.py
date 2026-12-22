from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field

from engine.parser import is_valid_korean_biz_number
from engine.schemas import LineItem, ReceiptData, ReceiptValidation, compute_balance


class LineItemIn(BaseModel):
    name: str
    quantity: int = 1
    unit_price: int | None = None
    amount: int = 0
    barcode: str = ""
    raw_name: str = ""  # OCR-time text: catalog alias learning compares it with the confirmed name
    confidence: float = 1.0
    raw_line: str = ""


class LineItemOut(LineItemIn):
    suggested_name: str = ""
    match_score: float | None = None


class ReceiptValidationOut(BaseModel):
    items_sum: int
    expected_total: int | None = None
    diff_amount: int
    is_balanced: bool
    has_low_confidence: bool
    business_number_valid: bool | None = None
    tax_consistent: bool | None = None
    blur_score: float | None = None
    warnings: list[str] = []
    format_status: str = ""
    format_message: str = ""
    format_reasons: list[str] = []
    image_quality_poor: bool = False


class _ReceiptFields(BaseModel):
    merchant_name: str = ""
    raw_merchant_name: str = ""
    business_number: str = ""
    transaction_date: str = ""
    subtotal: int | None = None
    tax: int | None = None
    total_amount: int | None = None
    discount_amount: int | None = None
    representative: str = ""
    approval_number: str = ""
    file_hash: str = ""


class ReceiptIn(_ReceiptFields):
    items: list[LineItemIn] = []

    def to_receipt_data(self) -> ReceiptData:
        data = ReceiptData(
            **self.model_dump(exclude={"items"}),
            items=[LineItem(**it.model_dump()) for it in self.items],
        )
        # Fresh validation (no OCR context): the caller refreshes the balance and classifies the format
        items_sum, expected, diff, balanced, tax_ok = compute_balance(data)
        data.validation = ReceiptValidation(
            items_sum=items_sum,
            expected_total=expected,
            diff_amount=diff,
            is_balanced=balanced,
            has_low_confidence=False,
            business_number_valid=is_valid_korean_biz_number(data.business_number) if data.business_number else None,
            tax_consistent=tax_ok,
        )
        return data


class ReceiptOut(_ReceiptFields):
    """The editable fields plus server-computed ones; raw_lines and bboxes are never exposed."""

    items: list[LineItemOut] = []
    suggested_merchant_name: str = ""
    merchant_confidence: float | None = None
    receipt_fingerprint: str = ""
    image_path: str = ""
    duplicate_of_id: int | None = None
    duplicate_reason: str = ""
    validation: ReceiptValidationOut | None = None
    ocr_token: str = ""  # signed by the server; send it back with /receipts/confirm


def receipt_to_out(data: ReceiptData) -> ReceiptOut:
    return ReceiptOut.model_validate(data, from_attributes=True)


class ConfirmReceiptRequest(BaseModel):
    receipt: ReceiptIn
    update_if_duplicate: bool = False
    learn_catalog_only: bool = False  # still accepted (the web app sends it); it has no effect
    org_id: int | None = None  # the org whose catalog learns this receipt; None: nothing is learned
    source_filename: str = ""
    ocr_token: str = ""  # from ReceiptOut, unchanged
    edit_reason: str = ""  # shortcut: accepted and not stored or logged yet; add a column or an audit line when a reason must be kept


class SaveResultOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    receipt_id: int
    is_duplicate: bool = False
    duplicate_reason: str = ""
    image_path: str = ""
    image_backfilled: bool = False
    updated_existing: bool = False


class ReceiptSummaryOut(BaseModel):
    id: int
    source_filename: str = ""
    merchant_name: str = ""
    business_number: str = ""
    transaction_date: str = ""
    total_amount: int | None = None
    is_balanced: bool = False
    image_path: str = ""
    created_at: str = ""


class ReceiptDetailItemOut(BaseModel):
    line_order: int = 1
    name: str
    barcode: str = ""
    quantity: int = 1
    unit_price: int | None = None
    amount: int = 0
    confidence: float = 1.0
    raw_line: str = ""


class ReceiptDetailOut(ReceiptSummaryOut):
    file_hash: str = ""
    receipt_fingerprint: str = ""
    representative: str = ""
    approval_number: str = ""
    subtotal: int | None = None
    tax: int | None = None
    discount_amount: int | None = None
    items_sum: int = 0
    business_number_valid: bool | None = None
    tax_consistent: bool | None = None
    blur_score: float | None = None
    warnings: list[str] = []
    updated_at: str = ""
    items: list[ReceiptDetailItemOut] = []


class BatchFileOutcome(BaseModel):
    filename: str
    status: Literal["ok", "duplicate", "skipped", "error"]
    receipt: ReceiptOut | None = None
    receipt_id: int | None = None
    duplicate_of_id: int | None = None
    error: str | None = None


class ExportExcelRequest(BaseModel):
    receipt_ids: list[int] = Field(min_length=1, max_length=100)


def receipt_from_row(row: dict[str, Any]) -> ReceiptData:
    """DB row (with "items") back to ReceiptData for export; the exporter recomputes validation itself."""
    return ReceiptData(
        merchant_name=row.get("merchant_name") or "",
        business_number=row.get("business_number") or "",
        transaction_date=row.get("transaction_date") or "",
        subtotal=row.get("subtotal"),
        tax=row.get("tax"),
        total_amount=row.get("total_amount"),
        discount_amount=row.get("discount_amount"),
        representative=row.get("representative") or "",
        approval_number=row.get("approval_number") or "",
        file_hash=row.get("file_hash") or "",
        receipt_fingerprint=row.get("receipt_fingerprint") or "",
        image_path=row.get("image_path") or "",
        items=[
            LineItem(
                name=it.get("name") or "",
                quantity=1 if it.get("quantity") is None else it["quantity"],
                unit_price=it.get("unit_price"),
                amount=it.get("amount") or 0,
                barcode=it.get("barcode") or "",
                confidence=it.get("confidence") if it.get("confidence") is not None else 1.0,
                raw_line=it.get("raw_line") or "",
            )
            for it in row.get("items") or []
        ],
    )
