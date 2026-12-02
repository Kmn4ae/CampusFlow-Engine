import re

from .schemas import LineItem, OcrLine, ReceiptData, ReceiptValidation

_BIZ_NO_RE = re.compile(r"\b(\d{3}-\d{2}-\d{5})\b")
_DATE_RE = re.compile(
    r"(\d{4}[-/.]\d{1,2}[-/.]\d{1,2}(?:\s+\d{1,2}:\d{2}(?::\d{2})?)?)"
)
_AMOUNT_RE = re.compile(r"(-?\d{1,3}(?:,\d{3})+|-?\d+)")

_SUBTOTAL_KEYS = ("공급가", "과세물품", "물품가액", "소계", "subtotal")
_TAX_KEYS = ("부가세", "세액", "vat", "tax")
_TOTAL_KEYS = ("합계", "총액", "결제금액", "승인금액", "청구금액", "받을금액", "total")
_ITEM_STOP_KEYS = _SUBTOTAL_KEYS + _TAX_KEYS + _TOTAL_KEYS + (
    "사업자",
    "대표",
    "전화",
    "주소",
    "승인번호",
    "카드번호",
    "거스름",
    "현금",
    "신용카드",
)


def _parse_int(text: str) -> int | None:
    cleaned = text.replace(",", "").strip()
    if not cleaned:
        return None
    try:
        return int(cleaned)
    except ValueError:
        return None


def _extract_last_amount(text: str) -> int | None:
    matches = _AMOUNT_RE.findall(text)
    if not matches:
        return None
    return _parse_int(matches[-1])


def _looks_like_metadata_line(text: str) -> bool:
    lowered = text.lower()
    return any(key in lowered for key in _ITEM_STOP_KEYS) or bool(
        _BIZ_NO_RE.search(text) or _DATE_RE.search(text)
    )


def _parse_item_line(line: OcrLine) -> LineItem | None:
    text = line.text.strip()
    if not text or _looks_like_metadata_line(text):
        return None

    # Pattern 1: "상품명  수량  단가  금액" or "상품명  수량  금액"
    tokens = line.tokens
    if len(tokens) >= 3:
        last_num = _parse_int(tokens[-1].text)
        prev_num = _parse_int(tokens[-2].text)
        if last_num is not None and prev_num is not None:
            # Check if there's also a unit price before amount
            if len(tokens) >= 4:
                qty_cand = _parse_int(tokens[-3].text)
                if qty_cand is not None and 0 < qty_cand <= 999 and qty_cand * prev_num == last_num:
                    name = " ".join(t.text for t in tokens[:-3]).strip()
                    if name:
                        return LineItem(
                            name=name,
                            quantity=qty_cand,
                            unit_price=prev_num,
                            amount=last_num,
                            confidence=line.avg_confidence,
                            raw_line=text,
                            bbox=line.bbox,
                        )
            if 0 < prev_num <= 999:
                name = " ".join(t.text for t in tokens[:-2]).strip()
                if name:
                    return LineItem(
                        name=name,
                        quantity=prev_num,
                        unit_price=last_num // prev_num if prev_num else None,
                        amount=last_num,
                        confidence=line.avg_confidence,
                        raw_line=text,
                        bbox=line.bbox,
                    )

    # Pattern 2: single line ending with amount, e.g. "아메리카노(ICE) 4,500"
    m = re.match(r"^(.+?)\s+(-?\d{1,3}(?:,\d{3})+|-?\d{3,})$", text)
    if m:
        name = m.group(1).strip()
        amount = _parse_int(m.group(2))
        if name and amount is not None and not name.isdigit():
            return LineItem(
                name=name,
                quantity=1,
                unit_price=amount,
                amount=amount,
                confidence=line.avg_confidence,
                raw_line=text,
                bbox=line.bbox,
            )

    return None


class ReceiptParser:
    """Rule- and coordinate-based Korean receipt parser with arithmetic validation."""

    def __init__(self, low_confidence_threshold: float = 0.80) -> None:
        self.low_confidence_threshold = low_confidence_threshold

    def parse(self, lines: list[OcrLine]) -> ReceiptData:
        data = ReceiptData(raw_lines=lines)
        if not lines:
            data.validation = ReceiptValidation(
                items_sum=0,
                expected_total=None,
                diff_amount=0,
                is_balanced=False,
                has_low_confidence=False,
                warnings=["No text lines detected."],
            )
            return data

        # Merchant name heuristic: first non-empty line without digits-only content
        for line in lines[:5]:
            txt = line.text.strip()
            if txt and not txt.replace("-", "").isdigit() and "영수증" not in txt:
                data.merchant_name = txt
                break

        for line in lines:
            text = line.text.strip()
            lowered = text.lower()

            if not data.business_number:
                m_biz = _BIZ_NO_RE.search(text)
                if m_biz:
                    data.business_number = m_biz.group(1)

            if not data.transaction_date:
                m_date = _DATE_RE.search(text)
                if m_date:
                    data.transaction_date = m_date.group(1)

            if any(k in lowered for k in _TOTAL_KEYS):
                amt = _extract_last_amount(text)
                if amt is not None:
                    data.total_amount = amt
                continue

            if any(k in lowered for k in _TAX_KEYS):
                amt = _extract_last_amount(text)
                if amt is not None:
                    data.tax = amt
                continue

            if any(k in lowered for k in _SUBTOTAL_KEYS):
                amt = _extract_last_amount(text)
                if amt is not None:
                    data.subtotal = amt
                continue

            item = _parse_item_line(line)
            if item is not None:
                data.items.append(item)

        data.validation = self._validate(data, lines)
        return data

    def _validate(self, data: ReceiptData, lines: list[OcrLine]) -> ReceiptValidation:
        items_sum = sum(item.amount for item in data.items)
        warnings: list[str] = []

        has_low_conf = any(
            line.avg_confidence < self.low_confidence_threshold for line in lines
        )
        if has_low_conf:
            warnings.append("Low OCR confidence detected on one or more lines.")

        expected_total = data.total_amount
        if expected_total is None and data.subtotal is not None:
            expected_total = data.subtotal + (data.tax or 0)

        if expected_total is None:
            warnings.append("Total amount could not be detected.")
            return ReceiptValidation(
                items_sum=items_sum,
                expected_total=None,
                diff_amount=0,
                is_balanced=False,
                has_low_confidence=has_low_conf,
                warnings=warnings,
            )

        diff = expected_total - items_sum
        is_balanced = diff == 0
        if not is_balanced and data.items:
            warnings.append(f"Items sum ({items_sum:,}) differs from total ({expected_total:,}) by {diff:,}.")

        return ReceiptValidation(
            items_sum=items_sum,
            expected_total=expected_total,
            diff_amount=diff,
            is_balanced=is_balanced,
            has_low_confidence=has_low_conf,
            warnings=warnings,
        )
