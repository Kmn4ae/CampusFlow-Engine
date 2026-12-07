from dataclasses import asdict, dataclass, field
from typing import Any


@dataclass(slots=True)
class BoundingBox:
    """Axis-aligned bounding box in pixel coordinates."""

    x1: float
    y1: float
    x2: float
    y2: float

    @property
    def width(self) -> float:
        return max(0.0, self.x2 - self.x1)

    @property
    def height(self) -> float:
        return max(0.0, self.y2 - self.y1)

    @property
    def center_y(self) -> float:
        return (self.y1 + self.y2) / 2.0

    @classmethod
    def from_polygon(cls, poly: list[list[float]] | tuple[Any, ...]) -> "BoundingBox":
        xs = [float(p[0]) for p in poly]
        ys = [float(p[1]) for p in poly]
        return cls(x1=min(xs), y1=min(ys), x2=max(xs), y2=max(ys))


@dataclass(slots=True)
class OcrToken:
    """Single recognized text segment with coordinates and confidence."""

    text: str
    confidence: float
    bbox: BoundingBox
    page: int = 1


@dataclass(slots=True)
class OcrLine:
    """Tokens grouped into a single horizontal reading line."""

    tokens: list[OcrToken]
    page: int = 1

    @property
    def text(self) -> str:
        return " ".join(t.text for t in self.tokens if t.text)

    @property
    def avg_confidence(self) -> float:
        if not self.tokens:
            return 0.0
        return sum(t.confidence for t in self.tokens) / len(self.tokens)

    @property
    def bbox(self) -> BoundingBox:
        return BoundingBox(
            x1=min(t.bbox.x1 for t in self.tokens),
            y1=min(t.bbox.y1 for t in self.tokens),
            x2=max(t.bbox.x2 for t in self.tokens),
            y2=max(t.bbox.y2 for t in self.tokens),
        )


@dataclass(slots=True)
class LineItem:
    """Parsed receipt line item."""

    name: str
    quantity: int = 1
    unit_price: int | None = None
    amount: int = 0
    barcode: str = ""
    raw_name: str = ""
    suggested_name: str = ""
    match_score: float | None = None
    confidence: float = 1.0
    raw_line: str = ""
    bbox: BoundingBox | None = None


@dataclass(slots=True)
class ReceiptValidation:
    """Arithmetic, checksum, and image quality validation summary."""

    items_sum: int
    expected_total: int | None
    diff_amount: int
    is_balanced: bool
    has_low_confidence: bool
    business_number_valid: bool | None = None
    tax_consistent: bool | None = None
    blur_score: float | None = None
    warnings: list[str] = field(default_factory=list)
    # Receipt format gate: "pass" | "review" | "reject" (see parser.classify_receipt_format)
    format_status: str = ""
    format_message: str = ""
    format_reasons: list[str] = field(default_factory=list)
    # Low resolution or blur: a missing field may be an OCR miss (review, not reject)
    image_quality_poor: bool = False


@dataclass(slots=True)
class ReceiptData:
    """Structured receipt extraction result (GUI & SaaS API shared schema)."""

    merchant_name: str = ""
    raw_merchant_name: str = ""
    business_number: str = ""
    transaction_date: str = ""
    subtotal: int | None = None
    tax: int | None = None
    total_amount: int | None = None
    items: list[LineItem] = field(default_factory=list)
    validation: ReceiptValidation | None = None
    raw_lines: list[OcrLine] = field(default_factory=list)
    file_hash: str = ""
    receipt_fingerprint: str = ""
    image_path: str = ""
    duplicate_of_id: int | None = None
    duplicate_reason: str = ""
    # Appended last so existing positional constructor calls keep their meaning
    representative: str = ""
    approval_number: str = ""
    # OCR confidence of the line the store name was read from (None when not read by OCR)
    merchant_confidence: float | None = None
    # A catalog store name offered to the reviewer; the name itself is left as read
    suggested_merchant_name: str = ""
    discount_amount: int | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)
