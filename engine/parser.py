from datetime import date
import re

from .schemas import BoundingBox, LineItem, OcrLine, OcrToken, ReceiptData, ReceiptValidation

_BIZ_NO_RE = re.compile(r"(\d{3})\s*[-–—−]\s*(\d{2})\s*[-–—−]\s*(\d{5})")
_BIZ_NO_COMPACT_RE = re.compile(r"(?<!\d)(\d{3})(\d{2})(\d{5})(?!\d)")
_BARCODE_RE = re.compile(r"(?<!\d)(\d{8,14})(?!\d)")
_FIVE_DIGIT_YEAR_RE = re.compile(
    r"(?<!\d)(?P<y>20\d{3})(?P<sep>[-/.])(?P<m>\d{1,2})(?P=sep)(?P<d>\d{1,2})"
    r"(?P<dow>\s*\([월화수목금토일]\))?"
    r"(?:[\s_]*(?P<ampm>오전|오후|AM|PM))?"
    r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
    re.IGNORECASE,
)
_DATE_TIME_PATTERNS = (
    # 2026.11.28 17:11:37, 2026-11-27 오전 10:05:10, 2026–12-03 21 :34 (목)
    re.compile(
        r"(?P<date>(?:19|20)\d{2}[-/.]\d{1,2}[-/.]\d{1,2})"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"(?:[\s_]*(?:[^\d\s]{1,3}\s+)?(?P<ampm>오전|오후|AM|PM))?"
        r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
        re.IGNORECASE,
    ),
    # 2026년 12월 03일 오전 10:05
    re.compile(
        r"(?P<date>(?:19|20)\d{2}\s*년\s*\d{1,2}\s*월\s*\d{1,2}\s*일)"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"(?:[\s_]*(?P<ampm>오전|오후|AM|PM))?"
        r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
        re.IGNORECASE,
    ),
    # Compact 8-digit YYYYMMDD followed by time (e.g., 20250922 10:50:53 or 2025092210:50:53)
    re.compile(
        r"(?<!\d)(?P<y>(?:19|20)\d{2})(?P<m>0[1-9]|1[0-2])(?P<d>0[1-9]|[12]\d|3[01])"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?)"
    ),
    # 2-digit year: 26/12/03 14:25:11 or 26-12-03(목) 15:10
    re.compile(
        r"(?<!\d)(?P<date>\d{2}[-/.]\d{1,2}[-/.]\d{1,2})"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"(?:[\s_]*(?P<ampm>오전|오후|AM|PM))?"
        r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
        re.IGNORECASE,
    ),
)
_AMOUNT_RE = re.compile(r"(-?\d{1,3}(?:,\d{3})+|-?\d+)")

# Compact (whitespace-stripped) lowercase keywords
_MERCHANT_LABEL_PREFIXES = ("가맹점명", "가맹점", "매장명", "점포명", "상호명", "상호", "업소명")
_ADDRESS_HINTS = ("광역시", "특별시", "자치시", "경기도", "강원", "충청", "전라", "경상", "제주", "대로", "로 ", "길 ")
_HEADER_SKIP_KEYWORDS = (
    "영수증",
    "매출전표",
    "거래명세",
    "고객용",
    "가맹점용",
    "매장용",
    "보관용",
    "신용카드",
    "현금영수증",
    "소득공제",
    "지출증빙",
    "주문번호",
    "대기번호",
    "진동벨",
    "포스",
    "pos",
    "receipt",
    "계산서",
)
# Per-item discount rows ('행사할인 -500', '쿠폰할인 (500)', '할인 500-') vs. receipt-level discount totals
_DISCOUNT_LINE_KEYS = ("할인", "쿠폰", "에누리")
_DISCOUNT_TOTAL_KEYS = ("총할인", "할인합계", "할인금액", "할인액계", "할인내역")
_DISCOUNT_AMOUNT_RE = re.compile(r"[(\[]?(-?)\s*(\d{1,3}(?:,\d{3})+|\d{2,7})\s*(-?)[)\]]?원?")
_TABLE_HEADER_KEYWORDS = ("상품명", "품명", "품목", "메뉴", "단가", "수량", "할인", "금액")

# Tax-exempt & taxable subtotals are tracked separately and summed when both exist
_EXEMPT_SUBTOTAL_KEYS = ("면세물품", "면세합계", "면세금액", "면세매출", "면세품", "면세")
_SUBTOTAL_KEYS = (
    "과세물품가액",
    "과세물품",
    "과세합계",
    "과세금액",
    "과세매출",
    "과세표준",
    "물품가액",
    "공급가액",
    "공급가",
    "소계",
    "subtotal",
) + _EXEMPT_SUBTOTAL_KEYS
_TAX_KEYS = ("부가가치세", "부가세", "세액", "vat", "tax")
_FUZZY_TAX_RE = re.compile(r"부.{0,2}가.{0,2}세")

_PRIMARY_TOTAL_KEYS = (
    "결제대상금액",
    "실결제금액",
    "상품합계",
    "판매합계",
    "매출합계",
    "총합계",
    "합계금액",
    "총결제금액",
    "결제할금액",
    "결제금액",
    "청구금액",
    "받을금액",
    "받은금액",
    "영수금액",
    "총액",
    "합계",
    "total",
)
_SECONDARY_TOTAL_KEYS = (
    "승인금액",
    "카드결제액",
    "카드/간편결제",
    "카드간편결제",
    "간편결제",
    "신용카드",
    "카드결제",
    "체크카드",
    "현금결제",
    "적립대상결제금액",
)
_FOOTER_STOP_KEYS = (
    _SUBTOTAL_KEYS
    + _TAX_KEYS
    + _PRIMARY_TOTAL_KEYS
    + _SECONDARY_TOTAL_KEYS
    + (
        "총품목수량",
        "상품총수량",
        "총수량",
        "총구매수량",
        "총할인액",
        "할인금액",
        "할인내역",
        "거스름",
        "승인번호",
        "카드번호",
        "할부",
        "매입사",
        "포인트",
        "적립",
        "멤버십",
    )
)
_POLICY_SKIP_KEYWORDS = (
    "취소",
    "교환",
    "환불",
    "훼손",
    "지참",
    "불가",
    "가능",
    "소요",
    "안내",
    "문의",
    "인증기업",
)
_META_SKIP_KEYS = (
    "사업자",
    "대표자",
    "대표",
    "전화",
    "tel",
    "fax",
    "주소",
    "본사",
    "일시",
    "거래일",
    "판매일",
    "출력일",
    "매장명",
    "가맹점",
    "상호",
    "점포명",
    "pos",
    "p0s",
    "계산원",
    "담당",
    "승인번호",
    "카드번호",
    "영수증번호",
    "주문번호",
    "테이블",
) + _POLICY_SKIP_KEYWORDS


def _compact(text: str) -> str:
    return re.sub(r"[\s.·•\"'`=]+", "", text).lower()


def _normalize_number_spacing(text: str) -> str:
    """Rejoin OCR-split thousand separators like '53, 817' -> '53,817' or '59.200' -> '59,200'."""
    fixed = re.sub(r"(\d),\s+(\d{3})\b", r"\1,\2", text)
    fixed = re.sub(r"(?<!\d)(\d{1,3})\.(\d{3})(?!\d)", r"\1,\2", fixed)
    return fixed


def _parse_int_token(token: str) -> int | None:
    raw = token.strip()
    # Common OCR lookalikes for "1개" on dot-matrix thermal paper (e.g., "↓개", "l개", "I개")
    if re.fullmatch(r"[↓|lI!i]개", raw):
        return 1
    cleaned = re.sub(r"^[￦₩\\]+", "", raw)
    cleaned = re.sub(r"[원개EAea*#]+$", "", cleaned)
    cleaned = cleaned.replace(",", "").strip()
    if not cleaned or not re.fullmatch(r"-?\d+", cleaned):
        return None
    try:
        return int(cleaned)
    except ValueError:
        return None


def _extract_last_amount(text: str) -> int | None:
    normalized = _normalize_number_spacing(text)
    cleaned = re.sub(r"(\d)\s*원", r"\1", normalized)
    matches = _AMOUNT_RE.findall(cleaned)
    if not matches:
        return None
    return _parse_int_token(matches[-1])


def is_valid_korean_biz_number(biz_no: str) -> bool:
    """Validate a 10-digit Korean business registration number using NTS checksum."""
    digits_str = re.sub(r"\D", "", biz_no)
    if len(digits_str) != 10:
        return False
    digits = [int(ch) for ch in digits_str]
    weights = (1, 3, 7, 1, 3, 7, 1, 3, 5)
    total = sum(d * w for d, w in zip(digits[:9], weights)) + (digits[8] * 5) // 10
    check_digit = (10 - (total % 10)) % 10
    return check_digit == digits[9]


def _repair_five_digit_year(raw_year: str) -> str | None:
    """Recover a 4-digit year from a 5-digit OCR insertion typo (e.g. '20326' -> '2026')."""
    if len(raw_year) != 5 or not raw_year.startswith("20"):
        return None
    max_year = date.today().year + 1
    candidates: list[int] = []
    # Remove one inserted digit among the last 3 digits
    tail = raw_year[2:]
    for drop_idx in range(3):
        cand = int("20" + tail[:drop_idx] + tail[drop_idx + 1 :])
        if 2000 <= cand <= max_year:
            candidates.append(cand)
    if not candidates:
        return None
    cur_year = date.today().year
    best = min(candidates, key=lambda y: abs(y - cur_year))
    return str(best)


def _extract_date(text: str) -> str | None:
    normalized = re.sub(r"[–—−]", "-", text)
    for pattern in _DATE_TIME_PATTERNS:
        m = pattern.search(normalized)
        if not m:
            continue
        gd = m.groupdict()
        if gd.get("date"):
            date_part = gd["date"].strip()
            nums = [int(n) for n in re.findall(r"\d+", date_part)[:3]]
            if len(nums) < 3 or not (1 <= nums[1] <= 12 and 1 <= nums[2] <= 31):
                continue
        else:
            date_part = f"{gd['y']}-{gd['m']}-{gd['d']}"
        dow = (gd.get("dow") or "").strip()
        ampm = (gd.get("ampm") or "").strip()
        time_part = re.sub(r"\s*:\s*", ":", (gd.get("time") or "").strip())
        if time_part:
            t_nums = [int(n) for n in time_part.split(":")]
            if not (0 <= t_nums[0] <= 23 and 0 <= t_nums[1] <= 59):
                time_part = ""
        result = date_part + dow
        if ampm and time_part:
            result = f"{result} {ampm} {time_part}"
        elif time_part:
            result = f"{result} {time_part}"
        return result

    # Fallback: recover 5-digit OCR-inserted year (e.g., "20326-11-26 21:33")
    m5 = _FIVE_DIGIT_YEAR_RE.search(normalized)
    if m5:
        repaired_y = _repair_five_digit_year(m5.group("y"))
        month = int(m5.group("m"))
        day = int(m5.group("d"))
        if repaired_y and 1 <= month <= 12 and 1 <= day <= 31:
            sep = m5.group("sep")
            date_part = f"{repaired_y}{sep}{m5.group('m')}{sep}{m5.group('d')}"
            dow = (m5.group("dow") or "").strip()
            ampm = (m5.group("ampm") or "").strip()
            time_part = re.sub(r"\s*:\s*", ":", (m5.group("time") or "").strip())
            if time_part:
                t_nums = [int(n) for n in time_part.split(":")]
                if not (0 <= t_nums[0] <= 23 and 0 <= t_nums[1] <= 59):
                    time_part = ""
            result = date_part + dow
            if ampm and time_part:
                result = f"{result} {ampm} {time_part}"
            elif time_part:
                result = f"{result} {time_part}"
            return result

    return None


def _is_separator_line(text: str) -> bool:
    stripped = re.sub(r"\s+", "", text)
    return not stripped or bool(re.fullmatch(r"[-=_*~.·•+|/\\]+", stripped))


def _is_table_header(text: str) -> tuple[bool, bool | None, bool]:
    """Return (is_header, unit_first, has_discount)."""
    comp = _compact(text)
    if comp.startswith("총") or re.search(r"\d", comp):
        return False, None, False
    hits = [k for k in _TABLE_HEADER_KEYWORDS if k in comp]
    if len(hits) < 2:
        return False, None, False
    has_discount = "할인" in comp
    unit_idx = comp.find("단가")
    qty_idx = comp.find("수량")
    if unit_idx != -1 and qty_idx != -1:
        return True, unit_idx < qty_idx, has_discount
    return True, None, has_discount


def _is_meta_line(text: str) -> bool:
    comp = _compact(text)
    if _is_separator_line(text):
        return True
    if _BIZ_NO_RE.search(text) or _extract_date(text):
        return True
    return any(k in comp for k in _META_SKIP_KEYS)


def _is_footer_line(text: str) -> bool:
    comp = _compact(text)
    return any(k in comp for k in _FOOTER_STOP_KEYS) or bool(_FUZZY_TAX_RE.search(comp))


def _extract_barcode(text: str) -> str:
    m = _BARCODE_RE.search(text)
    return m.group(1) if m else ""


def _clean_item_name(name: str) -> str:
    cleaned = re.sub(r"^\s*(?:\d{1,2}[.)]\s*|(?:[*#•·△▲◇]\s*)+)", "", name)
    # Strip leading or trailing 8-14 digit barcodes (EAN/JAN/POS item codes)
    cleaned = re.sub(r"^\s*\d{8,14}\s+", "", cleaned)
    cleaned = re.sub(r"\s+\d{8,14}\s*$", "", cleaned)
    return cleaned.strip()


def _is_quoted_slogan(text: str) -> bool:
    t = text.strip()
    return (t.startswith('"') and t.endswith('"')) or (t.startswith("'") and t.endswith("'"))


def _spaced_label_regex(label: str) -> str:
    return r"\s*".join(re.escape(ch) for ch in label)


def _strip_trailing_phone(text: str) -> str:
    """Remove a trailing phone number glued to a store name (e.g. 'OO점 0313321182')."""
    return re.sub(r"\s+(?:0\d{8,10}|0\d{1,2}[-)]\d{3,4}-\d{4})\s*$", "", text).strip()


# Thermal/dot-matrix digit confusions (both directions listed explicitly)
_DIGIT_CONFUSIONS: dict[str, tuple[str, ...]] = {
    "0": ("8", "9", "6"),
    "8": ("0", "3", "6", "9"),
    "9": ("0", "8"),
    "6": ("0", "8", "5"),
    "3": ("8",),
    "5": ("6",),
    "1": ("7",),
    "7": ("1",),
}


def _digit_variants(value: int) -> list[tuple[int, str]]:
    """All values reachable by one confusable digit substitution: [(new_value, position_key)]."""
    if value <= 0:
        return []
    s = str(value)
    out: list[tuple[int, str]] = []
    for pos, ch in enumerate(s):
        for alt in _DIGIT_CONFUSIONS.get(ch, ()):
            if pos == 0 and alt == "0":
                continue
            out.append((int(s[:pos] + alt + s[pos + 1 :]), str(pos)))
    return out


def _fixes_line_arithmetic(item: LineItem, new_amount: int) -> bool:
    """True if the line is internally inconsistent now and new_amount makes it consistent."""
    if not item.unit_price or item.quantity <= 1:
        return False
    expected = item.unit_price * item.quantity
    return expected != item.amount and expected == new_amount


def _repair_confused_digits(
    items: list[LineItem], target_sum: int, *, has_discount: bool = False
) -> list[tuple[int, int, int]] | None:
    """Find the unique minimal (<=2) confusable-digit edits on item amounts so they sum to target.

    Returns [(item_index, old_amount, new_amount), ...] or None if no unique fix exists.
    """
    delta_needed = target_sum - sum(it.amount for it in items)
    if delta_needed == 0:
        return None

    singles: list[tuple[int, str, int]] = []  # (item_idx, pos_key, new_amount)
    for idx, it in enumerate(items):
        for new_amt, pos in _digit_variants(it.amount):
            qty = max(1, it.quantity)
            if qty > 1 and new_amt % qty != 0:
                continue
            singles.append((idx, pos, new_amt))

    def _delta(edit: tuple[int, str, int]) -> int:
        return edit[2] - items[edit[0]].amount

    one = [e for e in singles if _delta(e) == delta_needed]
    if len(one) > 1 and not has_discount:
        # Tie-break with the line's own arithmetic: prefer the edit that makes unit_price x qty == amount.
        # Skipped on discount tables, where amount < unit_price x qty is legitimate (net of discount).
        line_fixes = [e for e in one if _fixes_line_arithmetic(items[e[0]], e[2])]
        if len(line_fixes) == 1:
            one = line_fixes
    if len(one) == 1:
        e = one[0]
        return [(e[0], items[e[0]].amount, e[2])]
    if one:
        return None

    if len(singles) > 400:
        return None
    two: list[tuple[tuple[int, str, int], tuple[int, str, int]]] = []
    for a in range(len(singles)):
        for b in range(a + 1, len(singles)):
            ea, eb = singles[a], singles[b]
            if ea[0] == eb[0]:
                continue  # keep it simple: at most one edit per item
            if _delta(ea) + _delta(eb) == delta_needed:
                two.append((ea, eb))
                if len(two) > 1:
                    return None
    if len(two) == 1:
        ea, eb = two[0]
        return [(ea[0], items[ea[0]].amount, ea[2]), (eb[0], items[eb[0]].amount, eb[2])]
    return None


def _extract_merchant_name(lines: list[OcrLine]) -> tuple[str, float]:
    # Stop scanning once the item table header or payment footer starts
    header_limit = min(len(lines), 8)
    for idx, line in enumerate(lines[:header_limit]):
        is_hdr, _, _ = _is_table_header(line.text.strip())
        if is_hdr:
            header_limit = idx
            break

    top_lines = lines[:header_limit]

    # 1. Explicit label match first (e.g., "[매장명] ...", "매 장 명 : ...", "(상호) ...")
    for line in top_lines:
        text = line.text.strip()
        for prefix in _MERCHANT_LABEL_PREFIXES:
            spaced = _spaced_label_regex(prefix)
            m = re.match(rf"^\s*[\[\(【]?\s*{spaced}\s*[\]\)】]?\s*[:：]?\s*(.+)$", text)
            if m:
                candidate = m.group(1).strip()
                if (
                    candidate
                    and not _is_separator_line(candidate)
                    and not any(h in candidate for h in _ADDRESS_HINTS)
                ):
                    return candidate, line.avg_confidence

    # 2. Prefer formal store/company lines over quoted brand slogans
    candidates: list[tuple[str, float]] = []
    for line in top_lines[:7]:
        text = line.text.strip()
        comp = _compact(text)
        if not text or _is_separator_line(text):
            continue
        if _BIZ_NO_RE.search(text) or _extract_date(text):
            continue
        if any(k in comp for k in _HEADER_SKIP_KEYWORDS):
            continue
        if any(k in comp for k in _POLICY_SKIP_KEYWORDS):
            continue
        if any(k in comp for k in ("사업자", "대표", "전화", "tel", "주소", "본사", "매장:")):
            continue
        if any(h in text for h in _ADDRESS_HINTS):
            continue
        if re.fullmatch(r"[\d\-./:\s()]+", text):
            continue
        candidates.append((text, line.avg_confidence))

    for cand, conf in candidates:
        if not _is_quoted_slogan(cand) and any(
            k in cand for k in ("(주)", "주식회사", "호점", "지점", "점", "마트", "카페", "편의점")
        ):
            return _strip_trailing_phone(cand), conf

    for cand, conf in candidates:
        if not _is_quoted_slogan(cand):
            return _strip_trailing_phone(cand), conf

    return candidates[0] if candidates else ("", 1.0)


_APPROVAL_RE = re.compile(r"승\s*인\s*번\s*호\s*[\]\)】>]?\s*[:：]?\s*(.*)")
# A calendar date or a time on the same line ends the approval field, so its digits are not taken.
# A date is recognised by a real year/month/day (2026-12-03), so separators inside the number itself
# (1234-56-78) are kept; a two-digit-year date (26.12.03) counts only as a separate token.
_DATE_MD = r"[-./](?:0?[1-9]|1[0-2])[-./](?:0?[1-9]|[12]\d|3[01])(?!\d)"
_APPROVAL_STOP_RE = re.compile(rf"(?:^|\s)(?:(?:19|20)\d{{2}}{_DATE_MD}|\d{{1,2}}:\d{{2}})|\s\d{{2}}{_DATE_MD}")
# Label suffix after "대표": 이사 / 자 / 자명 / 자성명 / 성명 / 명. Joined to "대표" it is always the label;
# after a space it is the label only if a boundary follows, so "대표 이사라" keeps 이사라 as the name.
# The match is greedy with nothing after it, so a bare label is never captured as the name.
# shortcut: a name joined to "대표" with no space ("대표이사라") loses its label-like start; rare on real slips.
_REP_SUFFIX = r"(?:이\s*사|자\s*(?:성\s*명|명)?|성\s*명|명)"
_REPRESENTATIVE_LABEL_RE = re.compile(
    rf"대\s*표(?:{_REP_SUFFIX}|\s+{_REP_SUFFIX}(?=[\s:：\]\)】>]|$))?\s*[\]\)】>]?\s*[:：]?\s*"
)
_REPRESENTATIVE_NAME_RE = re.compile(r"[가-힣]{2,12}|[A-Za-z][A-Za-z.]*(?:\s[A-Za-z][A-Za-z.]*){0,3}")
# Words that follow "대표" but are not a person's name (대표전화, 대표메뉴, …), or trail a name without spacing
_REPRESENTATIVE_STOP = ("전화", "번호", "메뉴", "상품", "사업자", "주소", "tel", "TEL", "Tel", "팩스")

FORMAT_REJECT_MESSAGE = "올바르지 않은 영수증 형식입니다."
FORMAT_REVIEW_MESSAGE = "영수증 형식 검수가 필요합니다."


def _approval_digits(text: str) -> str:
    """Leading digits of an approval field, cut at a following date or time."""
    lead = re.match(r"[0-9][0-9\s\-]*", _APPROVAL_STOP_RE.split(text)[0])
    return re.sub(r"\D", "", lead.group(0)) if lead else ""


def _extract_approval_number(lines: list[OcrLine]) -> str:
    """Card / cash-receipt approval number (승인번호), label on the same line or value on the next."""
    for idx, line in enumerate(lines):
        m = _APPROVAL_RE.search(line.text)
        if not m:
            continue
        digits = _approval_digits(m.group(1))
        if not digits and idx + 1 < len(lines):
            nxt = lines[idx + 1].text.strip()
            if re.fullmatch(r"[0-9\s\-]+", nxt):
                digits = _approval_digits(nxt)
        if 6 <= len(digits) <= 12:
            return digits
    return ""


def _extract_representative(lines: list[OcrLine]) -> str:
    """Representative name (대표 / 대표자 / 대표자명 / 대표이사)."""
    for line in lines:
        for m in _REPRESENTATIVE_LABEL_RE.finditer(line.text):
            nm = _REPRESENTATIVE_NAME_RE.match(line.text, m.end())
            if not nm:
                continue
            name = nm.group(0).strip()
            for stop in _REPRESENTATIVE_STOP:
                cut = name.find(stop)
                if cut != -1:
                    name = name[:cut].strip()
            if len(name) >= 2:
                return name
    return ""


def classify_receipt_format(receipt: ReceiptData, *, image_quality_poor: bool = False) -> None:
    """Accept only card/cash-receipt slips: approval number, store name, representative and
    business number must all be present. Fills validation.format_* in place.

    reject: 간이영수증, or a required field is absent (order bills and plain cash slips have no
            approval number). If the image itself is poor, an absent field may be an OCR miss,
            so it becomes review instead.
    review: every field is present but the business number fails the NTS checksum.
    """
    val = receipt.validation
    if val is None:
        return
    raw_comp = "".join(_compact(line.text) for line in receipt.raw_lines)

    missing: list[str] = []
    if not receipt.approval_number:
        missing.append("승인번호 없음")
    if not re.search(r"[가-힣A-Za-z]", receipt.merchant_name):
        missing.append("점포명 없음")
    if not receipt.representative:
        missing.append("대표자명 없음")
    if not receipt.business_number:
        missing.append("사업자등록번호 없음")

    if "간이영수증" in raw_comp:
        status, reasons = "reject", ["간이영수증은 처리 대상이 아닙니다"] + missing
    elif missing:
        status, reasons = ("review" if image_quality_poor else "reject"), missing
    elif val.business_number_valid is False:
        status, reasons = "review", ["사업자등록번호 체크섬 불일치"]
    else:
        status, reasons = "pass", []

    val.format_status = status
    val.format_reasons = reasons
    val.format_message = {
        "reject": FORMAT_REJECT_MESSAGE,
        "review": FORMAT_REVIEW_MESSAGE,
    }.get(status, "")


def _split_line_parts(line: OcrLine) -> list[str]:
    joined = _normalize_number_spacing(" ".join(tok.text.strip() for tok in line.tokens if tok.text.strip()))
    return [piece for piece in joined.split() if piece]


def _parse_numeric_columns(
    nums: list[int],
    *,
    unit_first: bool,
    has_discount: bool = False,
) -> tuple[int, int | None, int] | None:
    """Given 1-4 trailing integer columns, infer (quantity, unit_price, amount)."""
    # 4-column pattern: [unit_price, qty, discount, amount] (e.g. 5,000 | 2개 | 0 | 10,000)
    if len(nums) >= 4:
        n0, n1, n2, n3 = nums[-4], nums[-3], nums[-2], nums[-1]
        if 0 < n1 <= 999 and (n0 * n1 - n2 == n3 or n0 * n1 + n2 == n3):
            return n1, n0, n3
        if 0 < n0 <= 999 and (n1 * n0 - n2 == n3 or n1 * n0 + n2 == n3):
            return n0, n1, n3
        if has_discount and 0 < n1 <= 999:
            return n1, n0, n3

    if len(nums) >= 3:
        n1, n2, n3 = nums[-3], nums[-2], nums[-1]
        if n1 * n2 == n3 and n3 != 0:
            if unit_first:
                if 0 < n2 <= 999:
                    return n2, n1, n3
                if 0 < n1 <= 999:
                    return n1, n2, n3
            else:
                if 0 < n1 <= 999:
                    return n1, n2, n3
                if 0 < n2 <= 999:
                    return n2, n1, n3
        # Heuristic fallback when OCR misread quantity (e.g. '1' -> '7') while unit*qty=amount is exact
        if unit_first and n1 > 0 and n3 > 0 and n3 % n1 == 0 and 1 <= (n3 // n1) <= 999:
            return n3 // n1, n1, n3
        if not unit_first and n2 > 0 and n3 > 0 and n3 % n2 == 0 and 1 <= (n3 // n2) <= 999:
            return n3 // n2, n2, n3
        if unit_first and 0 < n2 <= 999:
            return n2, n1, n3
        if not unit_first and 0 < n1 <= 999:
            return n1, n2, n3
        return 1, n1, n3

    if len(nums) == 2:
        n1, n2 = nums[0], nums[1]
        if 0 < n1 <= 999 and (abs(n2) >= n1 or (n1 != 0 and n2 % n1 == 0)):
            return n1, n2 // n1, n2
        if n1 == n2:
            return 1, n1, n2
        if 0 < n2 <= 999:
            return n2, n1, n1 * n2
        return 1, n1, n2

    if len(nums) == 1:
        amt = nums[0]
        return 1, amt, amt

    return None


def _parse_numbers_only_line(
    line: OcrLine,
    *,
    unit_first: bool,
    has_discount: bool = False,
) -> tuple[int, int | None, int] | None:
    """Parse a continuation line like '4,500 2 9,000' or '5,000 2개 0 10,000'."""
    parts = _split_line_parts(line)
    if not parts:
        return None
    if len(parts) == 1 and re.fullmatch(r"\[\d+\]", parts[0]):
        return None
    if len(parts) >= 2 and re.fullmatch(r"\d{8,14}", parts[0]):
        parts = parts[1:]

    parsed: list[int | None] = [_parse_int_token(p) for p in parts]
    missing_indices = [idx for idx, v in enumerate(parsed) if v is None]

    # Recover a single corrupted qty token between numeric columns (e.g., "4,500 ?개 0 4,500")
    if len(missing_indices) == 1 and len(parts) >= 3 and 0 < missing_indices[0] < len(parts) - 1:
        bad_idx = missing_indices[0]
        first_num = parsed[0]
        last_num = parsed[-1]
        if first_num is not None and last_num is not None:
            if first_num > 0 and last_num % first_num == 0:
                parsed[bad_idx] = max(1, last_num // first_num)
            else:
                parsed[bad_idx] = 1
            missing_indices = []

    if missing_indices:
        return None

    nums = [v for v in parsed if v is not None]
    if len(nums) < 2 and abs(nums[0]) < 100:
        return None
    return _parse_numeric_columns(nums, unit_first=unit_first, has_discount=has_discount)


def _parse_single_item_line(
    line: OcrLine,
    *,
    unit_first: bool,
    has_discount: bool = False,
) -> LineItem | None:
    parts = _split_line_parts(line)
    if len(parts) < 2:
        return None

    max_cols = 4
    trailing_nums: list[int] = []
    split_idx = len(parts)
    for idx in range(len(parts) - 1, -1, -1):
        # Never treat an 8-14 digit bare barcode (no commas) as a price or quantity
        if re.fullmatch(r"\d{8,14}", parts[idx]):
            break
        val = _parse_int_token(parts[idx])
        if val is None or len(trailing_nums) >= max_cols:
            break
        trailing_nums.insert(0, val)
        split_idx = idx

    if not trailing_nums:
        return None
    # Without a 할인 header, accept a 4th column only when the row is an exact discounted line and the
    # last three numbers don't already form unit x qty = amount ('콜라 500 1,000 2 2,000' keeps '500').
    if len(trailing_nums) == 4 and not has_discount:
        a, b, c = trailing_nums[1:]
        if not _exact_four_columns(trailing_nums) or a * b == c:
            trailing_nums = trailing_nums[1:]
            split_idx += 1

    raw_name = " ".join(parts[:split_idx]).strip()
    name = _clean_item_name(raw_name)
    if not name or re.fullmatch(r"[\d\-./:\s\[\]()]+", name):
        return None

    if len(trailing_nums) == 1:
        last_part = parts[-1]
        if "," not in last_part and abs(trailing_nums[0]) < 100:
            return None

    parsed_cols = _parse_numeric_columns(
        trailing_nums,
        unit_first=unit_first,
        has_discount=has_discount,
    )
    if parsed_cols is None:
        return None
    qty, unit_price, amount = parsed_cols
    discount = 0
    if len(trailing_nums) == 4 and unit_price is not None and unit_price * qty > amount:
        discount = unit_price * qty - amount

    return LineItem(
        name=name,
        quantity=qty,
        unit_price=unit_price,
        amount=amount,
        discount=discount,
        barcode=_extract_barcode(line.text),
        confidence=line.avg_confidence,
        raw_line=line.text.strip(),
        bbox=line.bbox,
    )


def _normalize_discount_line(line: OcrLine) -> tuple[OcrLine, bool]:
    """Rewrite a pure discount row to the canonical '-N' form the item parser already understands.

    Handles '500-', '(500)', '[500]' and a lost minus sign ('행사할인 500'). Only rows whose single
    number is the last token and whose text names a discount are touched, so '(행사) 콜라 1,500 1 1,500'
    and discount totals ('총할인액 500') are left alone. Returns (line, sign_was_inferred).
    """
    comp = _compact(line.text)
    if not any(k in comp for k in _DISCOUNT_LINE_KEYS) or any(k in comp for k in _DISCOUNT_TOTAL_KEYS):
        return line, False
    if "합계" in comp or comp.startswith("총"):
        return line, False
    parts = _split_line_parts(line)
    if len(parts) < 2 or any(_parse_int_token(p) is not None for p in parts[:-1]):
        return line, False
    m = _DISCOUNT_AMOUNT_RE.fullmatch(parts[-1])
    if not m:
        return line, False
    value = int(m.group(2).replace(",", ""))
    if value < 10:
        return line, False
    explicit = bool(m.group(1) or m.group(3) or parts[-1][0] in "([")
    text = f"{' '.join(parts[:-1])} -{value:,}"
    if text == line.text.strip():
        return line, False
    token = OcrToken(text=text, confidence=line.avg_confidence, bbox=line.bbox, page=line.page)
    return OcrLine(tokens=[token], page=line.page), not explicit


def _exact_four_columns(nums: list[int]) -> bool:
    """[unit, qty, discount, amount] (either order) with exact arithmetic, e.g. 1,800 2 600 3,000."""
    n0, n1, n2, n3 = nums
    return (0 < n1 <= 999 or 0 < n0 <= 999) and n0 * n1 - n2 == n3 and n2 > 0


def _merge_bboxes(a: BoundingBox, b: BoundingBox) -> BoundingBox:
    return BoundingBox(
        x1=min(a.x1, b.x1),
        y1=min(a.y1, b.y1),
        x2=max(a.x2, b.x2),
        y2=max(a.y2, b.y2),
    )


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
            classify_receipt_format(data)
            return data

        data.merchant_name, merchant_conf = _extract_merchant_name(lines)
        data.approval_number = _extract_approval_number(lines)
        data.representative = _extract_representative(lines)
        field_confidences: list[float] = []
        if data.merchant_name:
            field_confidences.append(merchant_conf)

        # Canonicalise discount rows ('500-', '(500)', lost minus) on a working copy; raw_lines stay original
        original_text: dict[str, str] = {}
        sign_inferred: set[str] = set()
        work_lines: list[OcrLine] = []
        for ln in lines:
            fixed, inferred = _normalize_discount_line(ln)
            if fixed is not ln:
                original_text[fixed.text.strip()] = ln.text.strip()
                if inferred:
                    sign_inferred.add(fixed.text.strip())
            work_lines.append(fixed)
        lines = work_lines
        total_discount: tuple[int, str, float] | None = None

        unit_first = True
        has_discount = False
        in_footer = False
        exempt_subtotal: int | None = None
        taxable_subtotal: int | None = None
        primary_totals: list[tuple[int, float]] = []
        secondary_totals: list[tuple[int, float]] = []
        footer_amounts: list[int] = []
        pending_discounts: list[LineItem] = []
        pending_name_line: OcrLine | None = None
        pending_num_line: tuple[OcrLine, tuple[int, int | None, int]] | None = None

        i = 0
        while i < len(lines):
            line = lines[i]
            text = line.text.strip()
            comp = _compact(text)

            if not text or _is_separator_line(text):
                i += 1
                continue

            # 1. Business registration number & transaction date (anywhere)
            if not data.business_number:
                m_biz = _BIZ_NO_RE.search(text)
                if m_biz:
                    data.business_number = f"{m_biz.group(1)}-{m_biz.group(2)}-{m_biz.group(3)}"
                    field_confidences.append(line.avg_confidence)
                elif "사업자" in comp:
                    m_compact = _BIZ_NO_COMPACT_RE.search(text)
                    if m_compact:
                        data.business_number = (
                            f"{m_compact.group(1)}-{m_compact.group(2)}-{m_compact.group(3)}"
                        )
                        field_confidences.append(line.avg_confidence)

            if not data.transaction_date or ":" not in data.transaction_date:
                dt = _extract_date(text)
                if dt:
                    if not data.transaction_date:
                        data.transaction_date = dt
                        field_confidences.append(line.avg_confidence)
                    elif ":" in dt:
                        cur_d = re.sub(r"\D", "", data.transaction_date.split()[0])
                        new_parts = dt.split(maxsplit=1)
                        new_d = re.sub(r"\D", "", new_parts[0])
                        if new_d == cur_d or (len(cur_d) == 8 and len(new_d) == 6 and cur_d.endswith(new_d)):
                            data.transaction_date = f"{data.transaction_date.split()[0]} {new_parts[1]}"
                            field_confidences.append(line.avg_confidence)

            # 2. Table header detection (e.g., 상품명 단가 수량 금액 / 상품명 수량 할인 금액)
            is_hdr, detected_unit_first, detected_discount = _is_table_header(text)
            if is_hdr:
                if detected_unit_first is not None:
                    unit_first = detected_unit_first
                if detected_discount:
                    has_discount = True
                pending_name_line = None
                i += 1
                continue

            # 2b. Receipt-level discount total ('총할인액 500'); applied later only if it balances
            if any(k in comp for k in _DISCOUNT_TOTAL_KEYS):
                amt_d = _extract_last_amount(text)
                if amt_d is not None:
                    total_discount = (abs(amt_d), text, line.avg_confidence)
                    footer_amounts.append(abs(amt_d))
                    in_footer = True
                    pending_name_line = None
                    i += 1
                    continue

            def _grab_summary_amount(cur_idx: int, cur_text: str) -> tuple[int | None, float, int]:
                amt = _extract_last_amount(cur_text)
                if amt is not None:
                    return amt, lines[cur_idx].avg_confidence, cur_idx
                if cur_idx + 1 < len(lines):
                    nxt_text = lines[cur_idx + 1].text.strip()
                    nxt_val = _parse_int_token(nxt_text)
                    if nxt_val is not None:
                        avg_c = (lines[cur_idx].avg_confidence + lines[cur_idx + 1].avg_confidence) / 2.0
                        return nxt_val, avg_c, cur_idx + 1
                return None, lines[cur_idx].avg_confidence, cur_idx

            # 3. Summary amounts (SUBTOTAL -> TAX -> SECONDARY TOTAL -> PRIMARY TOTAL)
            is_title_like = any(k in comp for k in _HEADER_SKIP_KEYWORDS) or any(
                k in comp for k in _POLICY_SKIP_KEYWORDS
            )

            if not is_title_like and any(k in comp for k in _SUBTOTAL_KEYS):
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None:
                    if any(k in comp for k in _EXEMPT_SUBTOTAL_KEYS):
                        exempt_subtotal = amt
                    else:
                        taxable_subtotal = amt
                    if exempt_subtotal is not None and taxable_subtotal is not None:
                        data.subtotal = exempt_subtotal + taxable_subtotal
                    else:
                        data.subtotal = amt
                    field_confidences.append(conf)
                    footer_amounts.append(amt)
                    in_footer = True
                elif i >= 4 or data.items:
                    in_footer = True
                i += 1
                continue

            if not is_title_like and (
                any(k in comp for k in _TAX_KEYS) or _FUZZY_TAX_RE.search(comp)
            ):
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None:
                    data.tax = amt
                    field_confidences.append(conf)
                    footer_amounts.append(amt)
                    in_footer = True
                elif i >= 4 or data.items:
                    in_footer = True
                i += 1
                continue

            if not is_title_like and any(k in comp for k in _SECONDARY_TOTAL_KEYS):
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None and abs(amt) >= 100:
                    secondary_totals.append((amt, conf))
                    footer_amounts.append(amt)
                    in_footer = True
                elif data.items or primary_totals:
                    in_footer = True
                i += 1
                continue

            if not is_title_like and any(k in comp for k in _PRIMARY_TOTAL_KEYS):
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None:
                    primary_totals.append((amt, conf))
                    footer_amounts.append(amt)
                    in_footer = True
                elif i >= 4 or data.items:
                    in_footer = True
                i += 1
                continue

            if not is_title_like and _is_footer_line(text) and (data.items or primary_totals):
                in_footer = True
                pending_name_line = None
                amt = _extract_last_amount(text)
                if amt is not None:
                    footer_amounts.append(amt)
                i += 1
                continue

            if in_footer:
                # Footer discount line before VAT summary (e.g. '판촉/팝 할인 -420'); applied later only if it helps balance
                parts_f = _split_line_parts(line)
                if (
                    data.items
                    and data.subtotal is None
                    and data.tax is None
                    and len(parts_f) >= 2
                    and re.fullmatch(r"-\d{1,3}(?:,\d{3})*|-\d{2,7}", parts_f[-1])
                    and "*" not in text
                ):
                    disc = _parse_int_token(parts_f[-1])
                    if disc is not None and disc < 0:
                        pending_discounts.append(
                            LineItem(
                                name=_clean_item_name(" ".join(parts_f[:-1])) or "할인",
                                quantity=1,
                                unit_price=disc,
                                amount=disc,
                                confidence=line.avg_confidence,
                                raw_line=text,
                                bbox=line.bbox,
                            )
                        )
                        i += 1
                        continue
                amt = _extract_last_amount(text)
                if amt is not None:
                    footer_amounts.append(amt)
                i += 1
                continue

            # 4. Line-item parsing (only before footer starts)
            if not _is_meta_line(text):
                # 4a. Name-first 2-line item: previous line was name, current line is numbers
                if pending_name_line is not None:
                    num_cols = _parse_numbers_only_line(
                        line,
                        unit_first=unit_first,
                        has_discount=has_discount,
                    )
                    if num_cols is not None:
                        qty, unit_price, amount = num_cols
                        item_name = _clean_item_name(pending_name_line.text)
                        if item_name:
                            data.items.append(
                                LineItem(
                                    name=item_name,
                                    quantity=qty,
                                    unit_price=unit_price,
                                    amount=amount,
                                    barcode=(
                                        _extract_barcode(pending_name_line.text)
                                        or _extract_barcode(text)
                                    ),
                                    confidence=(
                                        pending_name_line.avg_confidence + line.avg_confidence
                                    )
                                    / 2.0,
                                    raw_line=f"{pending_name_line.text.strip()} | {text}",
                                    bbox=_merge_bboxes(pending_name_line.bbox, line.bbox),
                                )
                            )
                            pending_name_line = None
                            i += 1
                            continue

                # 4b. Reverse 2-line item: previous line was [barcode] + numbers, current line has name
                if pending_num_line is not None:
                    prev_line, (p_qty, p_unit, p_amt) = pending_num_line
                    item = _parse_single_item_line(
                        line,
                        unit_first=unit_first,
                        has_discount=has_discount,
                    )
                    # Curved receipt merged prev item's name with next item's barcode+numbers
                    if item is not None and re.match(r"^\s*\d{8,14}\s+", text):
                        data.items.append(
                            LineItem(
                                name=item.name,
                                quantity=p_qty,
                                unit_price=p_unit,
                                amount=p_amt,
                                barcode=_extract_barcode(prev_line.text),
                                confidence=(prev_line.avg_confidence + line.avg_confidence) / 2.0,
                                raw_line=f"{prev_line.text.strip()} | {item.name}",
                                bbox=_merge_bboxes(prev_line.bbox, line.bbox),
                            )
                        )
                        pending_num_line = (
                            line,
                            (item.quantity, item.unit_price, item.amount),
                        )
                        i += 1
                        continue

                    if item is None:
                        num_cols = _parse_numbers_only_line(
                            line,
                            unit_first=unit_first,
                            has_discount=has_discount,
                        )
                        if num_cols is not None:
                            pending_num_line = (line, num_cols)
                            i += 1
                            continue

                        cleaned_cand = _clean_item_name(text)
                        if (
                            cleaned_cand
                            and cleaned_cand != data.merchant_name
                            and not any(k in comp for k in _HEADER_SKIP_KEYWORDS)
                            and not re.fullmatch(r"[\d\-./:\s\[\]()]+", cleaned_cand)
                        ):
                            data.items.append(
                                LineItem(
                                    name=cleaned_cand,
                                    quantity=p_qty,
                                    unit_price=p_unit,
                                    amount=p_amt,
                                    barcode=_extract_barcode(prev_line.text),
                                    confidence=(prev_line.avg_confidence + line.avg_confidence)
                                    / 2.0,
                                    raw_line=f"{prev_line.text.strip()} | {text}",
                                    bbox=_merge_bboxes(prev_line.bbox, line.bbox),
                                )
                            )
                            pending_num_line = None
                            i += 1
                            continue

                    pending_num_line = None

                # 4c. Start of reverse 2-line item: "[barcode] unit qty amount"
                if pending_name_line is None and re.match(r"^\s*\d{8,14}\s+", text):
                    num_cols = _parse_numbers_only_line(
                        line,
                        unit_first=unit_first,
                        has_discount=has_discount,
                    )
                    if num_cols is not None:
                        pending_num_line = (line, num_cols)
                        i += 1
                        continue

                # 4d. Standard single-line item
                item = _parse_single_item_line(
                    line,
                    unit_first=unit_first,
                    has_discount=has_discount,
                )
                if item is not None:
                    data.items.append(item)
                    pending_name_line = None
                    i += 1
                    continue

                # Bracketed POS product codes like [1065598] belong to the item right above
                m_code = re.fullmatch(r"\[(\d{4,14})\]", text)
                if m_code:
                    if data.items and not data.items[-1].barcode:
                        data.items[-1].barcode = m_code.group(1)
                    pending_name_line = None
                    i += 1
                    continue

                cleaned_cand = _clean_item_name(text)
                if (
                    cleaned_cand
                    and cleaned_cand != data.merchant_name
                    and not any(k in comp for k in _HEADER_SKIP_KEYWORDS)
                    and not re.fullmatch(r"[\d\-./:\s\[\]()]+", cleaned_cand)
                ):
                    pending_name_line = line
                else:
                    pending_name_line = None

            i += 1

        # 4e. Unlabeled business number: checksum-valid 10-digit number in header (phones start with 0)
        if not data.business_number:
            for hdr_line in lines[:8]:
                for m_c in _BIZ_NO_COMPACT_RE.finditer(hdr_line.text):
                    cand = f"{m_c.group(1)}-{m_c.group(2)}-{m_c.group(3)}"
                    if not cand.startswith("0") and is_valid_korean_biz_number(cand):
                        data.business_number = cand
                        field_confidences.append(hdr_line.avg_confidence)
                        break
                if data.business_number:
                    break

        # 5. Select best total_amount using arithmetic agreement & OCR confidence
        items_sum = sum(item.amount for item in data.items)
        tax_sum = (
            (data.subtotal + data.tax)
            if (data.subtotal is not None and data.tax is not None)
            else None
        )

        def _pick_best_total(candidates: list[tuple[int, float]]) -> tuple[int, float] | None:
            if not candidates:
                return None
            # Ignore garbled 0 totals when positive candidates exist
            positive = [(a, c) for a, c in candidates if a != 0]
            pool = positive if positive else candidates
            if items_sum > 0:
                matched = [(a, c) for a, c in pool if a == items_sum]
                if matched:
                    return max(matched, key=lambda x: x[1])
            if tax_sum is not None and tax_sum > 0:
                matched = [(a, c) for a, c in pool if a == tax_sum]
                if matched:
                    return max(matched, key=lambda x: x[1])
            # Otherwise prefer highest OCR confidence (protects against garbled bold lines)
            return max(pool, key=lambda x: x[1])

        picked_total = _pick_best_total(primary_totals) or _pick_best_total(secondary_totals)
        if picked_total is not None:
            data.total_amount = picked_total[0]
            field_confidences.append(picked_total[1])
        elif tax_sum is not None:
            data.total_amount = tax_sum

        # 5b. Apply footer discounts only when they move the item sum closer to the total
        if pending_discounts and data.total_amount is not None:
            disc_sum = sum(d.amount for d in pending_discounts)
            cur_sum = sum(it.amount for it in data.items)
            if abs(cur_sum + disc_sum - data.total_amount) < abs(cur_sum - data.total_amount):
                data.items.extend(pending_discounts)

        # 5b-2. Gross item amounts + receipt-level discount total: add it as one discount row
        if total_discount is not None and data.total_amount is not None and data.items:
            td, td_text, td_conf = total_discount
            cur_sum = sum(it.amount for it in data.items)
            if (
                cur_sum != data.total_amount
                and cur_sum - td == data.total_amount
                and not any(it.amount < 0 for it in data.items)
            ):
                data.items.append(
                    LineItem(name="총할인", quantity=1, unit_price=-td, amount=-td, confidence=td_conf, raw_line=td_text)
                )

        # 5b-3. A discount row whose minus sign was inferred: keep it positive if that is what balances
        if sign_inferred and data.total_amount is not None:
            guessed = [it for it in data.items if it.raw_line in sign_inferred and it.amount < 0]
            cur_sum = sum(it.amount for it in data.items)
            if guessed and cur_sum != data.total_amount and cur_sum - 2 * sum(it.amount for it in guessed) == data.total_amount:
                for it in guessed:
                    it.amount = -it.amount
                    it.unit_price = it.amount
        for it in data.items:
            it.raw_line = original_text.get(it.raw_line, it.raw_line)
        has_discount = has_discount or any(it.discount > 0 or it.amount < 0 for it in data.items)

        # 5c. Repair thermal digit confusions (0<->8/9, 1<->7 ...) when the total is independently confirmed
        repair_notes: list[str] = []
        if data.items and data.total_amount is not None:
            all_totals = [a for a, _ in primary_totals + secondary_totals]
            total_confirmed = (
                tax_sum is not None and tax_sum == data.total_amount
            ) or all_totals.count(data.total_amount) >= 2
            if total_confirmed and sum(it.amount for it in data.items) != data.total_amount:
                fixes = _repair_confused_digits(
                    data.items, data.total_amount, has_discount=has_discount
                )
                if fixes:
                    for idx, old_amt, new_amt in fixes:
                        it = data.items[idx]
                        it.amount = new_amt
                        if it.quantity <= 1 or it.unit_price is None or it.unit_price == old_amt:
                            it.unit_price = new_amt // max(1, it.quantity)
                        elif it.unit_price * it.quantity != new_amt:
                            it.unit_price = new_amt // it.quantity
                        repair_notes.append(f"{it.name}: {old_amt:,}→{new_amt:,}")

        # 6. Recover tax/subtotal/exempt amount via exact arithmetic if noise corrupted one label
        if data.total_amount is not None:
            if data.subtotal is not None and data.tax is None:
                diff_vat = data.total_amount - data.subtotal
                if 0 < diff_vat <= int(data.subtotal * 0.2) and (
                    diff_vat in footer_amounts or abs(diff_vat - round(data.total_amount / 11)) <= 5
                ):
                    data.tax = diff_vat
            elif data.tax is not None and data.subtotal is None:
                cand_sub = data.total_amount - data.tax
                if cand_sub > 0 and cand_sub in footer_amounts:
                    data.subtotal = cand_sub
            elif data.subtotal is not None and data.tax is not None:
                missing_exempt = data.total_amount - (data.subtotal + data.tax)
                if missing_exempt > 0 and missing_exempt in footer_amounts:
                    data.subtotal += missing_exempt

        data.validation = self._validate(data, lines, field_confidences)
        if repair_notes:
            data.validation.warnings.append(
                "Auto-repaired OCR digit confusion using total arithmetic: " + "; ".join(repair_notes)
            )
        classify_receipt_format(data)
        return data

    def _validate(
        self,
        data: ReceiptData,
        lines: list[OcrLine],
        field_confidences: list[float] | None = None,
    ) -> ReceiptValidation:
        items_sum = sum(item.amount for item in data.items)
        warnings: list[str] = []

        expected_total = data.total_amount
        if expected_total is None and data.subtotal is not None:
            expected_total = data.subtotal + (data.tax or 0)

        diff = (expected_total - items_sum) if expected_total is not None else 0
        is_balanced = expected_total is not None and diff == 0

        # 1. Business registration number NTS checksum check
        biz_valid: bool | None = None
        if data.business_number:
            biz_valid = is_valid_korean_biz_number(data.business_number)
            if not biz_valid:
                warnings.append(
                    f"Business number ({data.business_number}) failed NTS checksum verification."
                )

        # 2. Tax arithmetic consistency check (subtotal + tax == expected_total)
        tax_consistent: bool | None = None
        if expected_total is not None and data.subtotal is not None and data.tax is not None:
            tax_diff = abs((data.subtotal + data.tax) - expected_total)
            tax_consistent = tax_diff <= 10
            if not tax_consistent:
                warnings.append(
                    f"Subtotal ({data.subtotal:,}) + tax ({data.tax:,}) differs from total ({expected_total:,})."
                )

        # 3. Evaluate OCR confidence on extracted accounting fields & items first;
        # only include decorative/unparsed raw lines when arithmetic is unbalanced.
        checked_confs = list(field_confidences or []) + [item.confidence for item in data.items]
        if not is_balanced or not checked_confs:
            checked_confs.extend(line.avg_confidence for line in lines)

        has_low_conf = any(conf < self.low_confidence_threshold for conf in checked_confs)
        if has_low_conf:
            warnings.append("Low OCR confidence detected on one or more extracted fields.")

        if expected_total is None:
            warnings.append("Total amount could not be detected.")
            return ReceiptValidation(
                items_sum=items_sum,
                expected_total=None,
                diff_amount=0,
                is_balanced=False,
                has_low_confidence=has_low_conf,
                business_number_valid=biz_valid,
                tax_consistent=tax_consistent,
                warnings=warnings,
            )

        if not is_balanced and data.items:
            warnings.append(
                f"Items sum ({items_sum:,}) differs from total ({expected_total:,}) by {diff:,}."
            )

        return ReceiptValidation(
            items_sum=items_sum,
            expected_total=expected_total,
            diff_amount=diff,
            is_balanced=is_balanced,
            has_low_confidence=has_low_conf,
            business_number_valid=biz_valid,
            tax_consistent=tax_consistent,
            warnings=warnings,
        )
