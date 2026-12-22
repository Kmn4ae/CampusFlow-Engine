from pydantic import BaseModel

from engine.schemas import ReceiptData


class LineItemOut(BaseModel):
    name: str
    quantity: int = 1
    unit_price: int | None = None
    amount: int = 0
    barcode: str = ""
    raw_name: str = ""  # OCR-time text
    confidence: float = 1.0
    raw_line: str = ""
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


class ReceiptOut(BaseModel):
    """What OCR read plus what the server computed from it; raw_lines and bboxes are never exposed."""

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
    items: list[LineItemOut] = []
    suggested_merchant_name: str = ""
    merchant_confidence: float | None = None
    receipt_fingerprint: str = ""
    image_path: str = ""
    duplicate_of_id: int | None = None
    duplicate_reason: str = ""
    validation: ReceiptValidationOut | None = None


def receipt_to_out(data: ReceiptData) -> ReceiptOut:
    return ReceiptOut.model_validate(data, from_attributes=True)
