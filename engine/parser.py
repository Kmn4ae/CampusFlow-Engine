from collections import Counter
from dataclasses import replace
from datetime import date
from functools import lru_cache
import re

from .normalizer import jamo_similarity
from .schemas import (
    BoundingBox,
    LineItem,
    OcrLine,
    OcrToken,
    ReceiptData,
    ReceiptValidation,
    balance_warnings,
    compute_balance,
)

_BIZ_NO_RE = re.compile(r"(\d{3})\s*[-–—−]\s*(\d{2})\s*[-–—−]\s*(\d{5})")
_BIZ_NO_COMPACT_RE = re.compile(r"(?<!\d)(\d{3})(\d{2})(\d{5})(?!\d)")
_BARCODE_RE = re.compile(r"(?<!\d)(\d{8,14})(?!\d)")
_FIVE_DIGIT_YEAR_RE = re.compile(
    r"(?<!\d)(?P<y>2\d{4})(?P<sep>[-/.])(?P<m>\d{1,2})(?P=sep)(?P<d>\d{1,2})"
    r"(?P<dow>\s*\([월화수목금토일]\))?"
    r"(?:[\s_]*(?P<ampm>오전|오후|AM|PM))?"
    r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
    re.IGNORECASE,
)
_DATE_TIME_PATTERNS = (
    # 2026.12.23 12:34:56, 2026-12-23 오전 10:12:34, 2026–11-05 12 :34 (목)
    re.compile(
        r"(?P<date>(?:19|20)\d{2}[-/.]\d{1,2}[-/.]\d{1,2})"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"(?:[\s_]*(?:[^\d\s]{1,3}\s+)?(?P<ampm>오전|오후|AM|PM))?"
        r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
        re.IGNORECASE,
    ),
    # 2026년 11월 02일 오전 10:12
    re.compile(
        r"(?P<date>(?:19|20)\d{2}\s*년\s*\d{1,2}\s*월\s*\d{1,2}\s*일)"
        r"(?P<dow>\s*\([월화수목금토일]\))?"
        r"(?:[\s_]*(?P<ampm>오전|오후|AM|PM))?"
        r"(?:[\s_]*(?P<time>\d{1,2}\s*:\s*\d{2}(?:\s*:\s*\d{2})?))?",
        re.IGNORECASE,
    ),
    # Compact 8-digit YYYYMMDD followed by time (e.g., 20250123 12:34:56 or 2025012312:34:56)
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
_AMOUNT_RE = re.compile(r"(?<![,\d])(-?\d{1,3}(?:,\d{3})+(?!\d|,\d)|-?\d+(?!\d|,\d))")

# Compact (whitespace-stripped) lowercase keywords
_MERCHANT_LABEL_PREFIXES = ("가맹점명", "가맹점", "매장명", "점포명", "정모명", "마트명", "상호명", "상호", "업소명")
_DELIVERY_MERCHANT_LABELS = ("주문매장",)
_ADDRESS_HINTS = ("광역시", "특별시", "자치시", "경기도", "강원", "충청", "전라", "경상", "제주", "대로", "로 ", "길 ")
_HEADER_SKIP_KEYWORDS = (
    "영수증",
    "매출전표",
    "거래명세",
    "고객용",
    "가맹점용",
    "매장용",
    "보관용",
    "현금영수증",
    "소득공제",
    "지출증빙",
    "주문번호",
    "대기번호",
    "픽업번호",
    "호출번호",
    "진동벨",
    "진동별",
    "교환권",
    "수저포크",
    "포스구분",
    "포스",
    "pos",
    "receipt",
    "계산서",
    "마트코드",
    "포장주문",
    "모장주문",
    "매장주문",
    "여신금융협회",
    "신고안내",
    "포상금",
)
_TABLE_HEADER_KEYWORDS = ("상품명", "품명", "품목", "메뉴", "단가", "수량", "할인", "금액")

# Tax-exempt & taxable subtotals are tracked separately and summed when both exist
_EXEMPT_SUBTOTAL_KEYS = ("면세물품가액", "면세물품", "면세합계", "면세금액", "면세매출", "면세품", "면세가액")
_TAXABLE_SUBTOTAL_KEYS = (
    "과세물품가액",
    "과세물품",
    "과세합계",
    "과세금액",
    "과세매출",
    "과세표준",
    "물품가액",
    "공급가액",
    "공급가",
)
_GENERIC_SUBTOTAL_KEYS = ("소계", "subtotal")
_SUBTOTAL_KEYS = _TAXABLE_SUBTOTAL_KEYS + _GENERIC_SUBTOTAL_KEYS + _EXEMPT_SUBTOTAL_KEYS
_TAX_KEYS = ("부가가치세", "부가세", "세액", "vat", "tax")
_FUZZY_TAX_RE = re.compile(r"부.{0,2}가.{0,2}세")
_FUZZY_TAXABLE_SUB_RE = re.compile(r"과세.{1,2}품가액")
_POINT_SKIP_KEYS = ("포인트", "point", "마일리지", "스탬프", "적립금")
_DISCOUNT_TOTAL_KEYS = ("총할인금액", "총할인액", "총할인", "할인금액", "할인합계", "할인총액", "할인액")
_DISCOUNT_SECONDARY_KEYS = ("제휴할인", "행사할인", "즉시할인", "쿠폰할인")
# Words that mark an item line as a discount (할긴/말인 are thermal-OCR misreads of 할인)
_DISCOUNT_NAME_WORDS = ("할인", "할긴", "말인", "dc", "에누리", "쿠폰")
_FUZZY_DISCOUNT_RE = re.compile(r"(?:총\s*)?할\s*[인긴]\s*(?:[금글]\s*)?액")
# Thermal OCR variants of summary labels (판매금액/판매글액, 받을금액/받물금액, 할인금액/할긴금액, 주문금액)
_FUZZY_FOOTER_RE = re.compile(r"(?:판매|주문|받[을물은]|할[인긴]|결제|청구|영수|합계).{0,2}[금글]액")
# A spaced 시/군/구 word followed by a road/dong word ("강남구 테헤란로"), never item names like 고구마라면 / 콜라제로 1
_ADDRESS_LINE_RE = re.compile(r"(?:^|\s)[가-힣]{1,3}[시군구]\s+[가-힣]{2,}(?:로|길|동|읍|면)")

_PRIMARY_TOTAL_KEYS = (
    "결제대상금액",
    "실결제금액",
    "상품합계",
    "판매합계",
    "매출합계",
    "총합계",
    "총합제",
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
        "판매금액",
        "주문금액",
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
# Compared as whole labels with a line that matches no key above: one misread jamo ("함계", "공금가액") still counts
_SUMMARY_LABELS = (
    "합계",
    "총합계",
    "합계금액",
    "결제금액",
    "받을금액",
    "공급가액",
    "과세물품가액",
    "면세물품가액",
    "과세매출",
    "부가세",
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
    "마트코드",
    "마트점장",
    "포스구분",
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
    # "합계 35. 000": only at the end of a line that starts with something else, so "1. 500ml" stays a list number
    return re.sub(r"(?<=\S\s)(\d{1,3})\.\s+(\d{3})(?=\s*원?\s*$)", r"\1,\2", fixed)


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
    """Recover a 4-digit year from a 5-digit OCR insertion typo (e.g. '20326' -> '2026', '21025' -> '2025')."""
    if len(raw_year) != 5 or raw_year[0] != "2":
        return None
    max_year = date.today().year + 1
    candidates: list[int] = []
    # Remove one inserted digit among the last 4 digits
    for drop_idx in range(1, 5):
        cand_str = raw_year[:drop_idx] + raw_year[drop_idx + 1 :]
        if not cand_str.startswith("20"):
            continue
        cand = int(cand_str)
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

    # Fallback: recover 5-digit OCR-inserted year (e.g., "20326-10-15 12:34")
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


def _is_address_line(text: str) -> bool:
    if text.lstrip().startswith("*"):
        return False
    return (
        any(h in text for h in ("광역시", "특별시", "자치시"))
        or bool(_ADDRESS_LINE_RE.search(text))
    )


def _is_meta_line(text: str) -> bool:
    comp = _compact(text)
    if _is_separator_line(text):
        return True
    if _BIZ_NO_RE.search(text) or _extract_date(text) or _is_address_line(text):
        return True
    # "OO번호: 12" is a label and its number whatever the first word is; "번호키 35,000" is a product
    return any(k in comp for k in _META_SKIP_KEYS) or re.search(r"번호[:：\])]*[\d-]*$", comp) is not None


def _matches_exempt_subtotal(comp: str) -> bool:
    # Bare "면세" only at line start (not "(면세)" inside an item name like "*샘플꽃농원(면세)")
    return any(k in comp for k in _EXEMPT_SUBTOTAL_KEYS) or bool(
        re.match(r"^[\(\)\[\]（）]*면세", comp)
    )


def _is_footer_line(text: str) -> bool:
    comp = _compact(text)
    return (
        any(k in comp for k in _FOOTER_STOP_KEYS)
        or _matches_exempt_subtotal(comp)
        or bool(_FUZZY_TAX_RE.search(comp))
        or bool(_FUZZY_FOOTER_RE.search(comp))
    )


def _is_misread_summary_label(text: str) -> bool:
    """The text before the first number is a summary label with about one jamo misread."""
    m = re.match(r"([^\d-]+?)[\s:：]*-?\d", text)
    return m is not None and any(jamo_similarity(_compact(m.group(1)), label) >= 0.79 for label in _SUMMARY_LABELS)


def _is_label_column(token: OcrToken) -> bool:
    """Taller than wide with two or more syllables: the spaced-out labels of several rows ("합 계" over "부 가 세")
    read from top to bottom as one word."""
    box = token.bbox
    return box.height >= 1.5 * box.width > 0 and len(re.findall(r"[가-힣]", token.text)) >= 2


def _is_stacked_summary(line: OcrLine) -> bool:
    """A summary block read as one line: two or more label columns next to an amount."""
    return sum(map(_is_label_column, line.tokens)) >= 2 and re.search(r"\d,\s?\d{3}", line.text) is not None


def _split_merged_rows(line: OcrLine) -> list[OcrLine]:
    """[upper, lower] when two item rows were read as one line: two amounts stand one above the other.

    Two tokens in one column go top to top, any other token goes to the amount it is level with, and a number that
    covers both rows (their quantities read as one) goes to neither. [] when a word could belong to either row."""

    def stacked(a: OcrToken) -> list[OcrToken]:
        """The tokens in the column of a, itself included, from top to bottom."""
        column = [
            b
            for b in line.tokens
            if min(a.bbox.x2, b.bbox.x2) - max(a.bbox.x1, b.bbox.x1) >= 0.5 * min(a.bbox.width, b.bbox.width)
        ]
        return sorted(column, key=lambda b: b.bbox.center_y)

    amounts = [t for t in line.tokens if re.fullmatch(r"\d{1,3}(?:,\d{3})+", t.text)]
    if len(amounts) < 2:
        return []
    last = stacked(max(amounts, key=lambda t: t.bbox.x2))
    if len(last) != 2 or not all(t in amounts for t in last):
        return []
    top, bottom = (t.bbox.center_y for t in last)
    if bottom - top <= 0.5 * min(t.bbox.height for t in last):
        return []

    rows: tuple[list[OcrToken], list[OcrToken]] = ([], [])
    for token in line.tokens:
        column, box = stacked(token), token.bbox
        if len(column) == 2:
            rows[column.index(token)].append(token)
        elif box.y1 <= top and box.y2 >= bottom:
            if re.search(r"[가-힣A-Za-z]{2}", token.text):
                return []
        elif abs(abs(box.center_y - top) - abs(box.center_y - bottom)) < (bottom - top) / 2:
            return []
        else:
            rows[abs(box.center_y - top) > abs(box.center_y - bottom)].append(token)
    if not any(re.search(r"[가-힣A-Za-z]{2}", t.text) for row in rows for t in row):
        return []
    return [OcrLine(row, line.page) for row in rows]


def _extract_barcode(text: str) -> str:
    m = _BARCODE_RE.search(text)
    return m.group(1) if m else ""


def _clean_item_name(name: str) -> str:
    cleaned = re.sub(r"^\s*(?:\d{1,2}[.)]\s*|(?:[*#•·△▲◇]\s*)+)", "", name)
    # Strip leading or trailing 8-14 digit barcodes (EAN/JAN/POS item codes)
    cleaned = re.sub(r"^\s*\d{8,14}\s+", "", cleaned)
    cleaned = re.sub(r"\s+\d{8,14}\s*$", "", cleaned)
    return cleaned.strip()


def _is_item_name_candidate(cleaned: str, comp: str, merchant_name: str) -> bool:
    return bool(
        cleaned
        and cleaned != merchant_name
        and not any(k in comp for k in _HEADER_SKIP_KEYWORDS)
        and not re.fullmatch(r"[\d\-./:\s\[\]()]+", cleaned)
    )


def _is_quoted_slogan(text: str) -> bool:
    t = text.strip()
    return (t.startswith('"') and t.endswith('"')) or (t.startswith("'") and t.endswith("'"))


def _spaced_label_regex(label: str) -> str:
    return r"\s*".join(re.escape(ch) for ch in label)


_DISCOUNT_TOTAL_STRIP_RE = re.compile("|".join(_spaced_label_regex(k) for k in _DISCOUNT_TOTAL_KEYS))
_EXEMPT_SUBTOTAL_STRIP_RE = re.compile("|".join(_spaced_label_regex(k) for k in _EXEMPT_SUBTOTAL_KEYS))
_FUZZY_DISCOUNT_AMOUNT_RE = re.compile(
    r"(?:총\s*)?할\s*[인긴]\s*(?:[금글]\s*)?액\s*[\]\)】>]?\s*[:：]?\s*[￦₩\\]?\s*(-?\d{1,3}(?:,\d{3})+|-?\d+)(?![\d,]*\s*%)"
)


@lru_cache(maxsize=64)
def _merchant_label_re(prefix: str) -> re.Pattern[str]:
    spaced = _spaced_label_regex(prefix)
    return re.compile(rf"^\s*[\[\(【]?\s*{spaced}\s*[\]\)】]?\s*[:：]?\s*(.+)$")


@lru_cache(maxsize=128)
def _merchant_inline_label_re(prefix: str) -> re.Pattern[str]:
    spaced = _spaced_label_regex(prefix)
    return re.compile(rf"(?:^|\s)[\[\(【]?\s*{spaced}\s*[\]\)】]?\s*[:：]\s*(.+)$")


def _trim_merchant_meta(text: str) -> str:
    """Cut business number, phone/TEL or representative suffixes that share a line with an explicit store label."""
    bm = _BIZ_NO_RE.search(text)
    if bm and bm.start() > 0:
        text = text[: bm.start()]
    text = re.sub(
        r"\s+(?:TEL|T\.|전화|☎|대표|성명)\s*[):：].*$",
        "",
        text,
        flags=re.IGNORECASE,
    )
    return _strip_trailing_phone(text.strip(" /|"))


@lru_cache(maxsize=128)
def _label_amount_re(label: str) -> re.Pattern[str]:
    spaced = _spaced_label_regex(label)
    return re.compile(
        rf"{spaced}\s*(?:\([^)]*\))?\s*[\]\)】>]?\s*(?:\d{{1,2}}(?:\.\d)?\s*%\s*)?[:：]?\s*[￦₩\\]?\s*(-?\d{{1,3}}(?:,\d{{3}})+|-?\d+)(?![\d,]*\s*%)",
        re.IGNORECASE,
    )


def _strip_trailing_phone(text: str) -> str:
    """Remove a trailing phone number or TID glued to a store name (e.g. 'OO점 T.02-1500-5678')."""
    cleaned = re.sub(r"\s+TID(?:\s*[:：]\s*|\s+)\S+\s*$", "", text, flags=re.IGNORECASE)
    return re.sub(
        r"\s+(?:(?:T\.?|TEL\.?|전화|☎)\s*[:：]?\s*)?(?:0\d{8,10}|0\d{1,2}[-).]\d{3,4}-\d{4}|1[568]\d{2}-\d{4})\s*$",
        "",
        cleaned,
        flags=re.IGNORECASE,
    ).strip()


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
    if not item.unit_price:
        return False
    expected = item.unit_price * item.quantity
    return expected != item.amount and expected == new_amount


def _columns_agree(item: LineItem) -> bool:
    """True if the printed line confirms its own amount: unit price x quantity (less a discount column), or the same
    number twice."""
    nums = [v for p in _normalize_number_spacing(item.raw_line).split() if (v := _parse_int_token(p)) is not None]
    return (
        (len(nums) >= 3 and nums[-3] * nums[-2] == nums[-1])
        or (len(nums) >= 2 and nums[-2] == nums[-1])
        or (len(nums) >= 4 and nums[-4] * nums[-3] - abs(nums[-2]) == nums[-1])
    )


def _repair_confused_digits(
    items: list[LineItem], target_sum: int, *, has_discount: bool = False
) -> list[tuple[int, int, int]] | None:
    """Find the unique minimal (<=2) confusable-digit edits on item amounts so they sum to target.

    A sum below the target also means a line that was not read, and nothing in the total tells the two apart:
    then only edits that the line's own arithmetic proves are taken.
    Returns [(item_index, old_amount, new_amount), ...] or None if no unique fix exists.
    """
    delta_needed = target_sum - sum(it.amount for it in items)
    if delta_needed == 0:
        return None

    singles: list[tuple[int, str, int]] = []  # (item_idx, pos_key, new_amount)
    for idx, it in enumerate(items):
        if _columns_agree(it):
            continue
        for new_amt, pos in _digit_variants(it.amount):
            qty = max(1, it.quantity)
            if qty > 1 and new_amt % qty != 0:
                continue
            if delta_needed > 0 and (has_discount or not _fixes_line_arithmetic(it, new_amt)):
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
    for pattern_fn in (_merchant_label_re, _merchant_inline_label_re):
        for line in top_lines:
            text = line.text.strip()
            for prefix in _MERCHANT_LABEL_PREFIXES:
                m = pattern_fn(prefix).search(text) if pattern_fn is _merchant_inline_label_re else pattern_fn(prefix).match(text)
                if m:
                    candidate = _trim_merchant_meta(m.group(1).strip())
                    if (
                        candidate
                        and not _is_separator_line(candidate)
                        and not any(h in candidate for h in _ADDRESS_HINTS)
                    ):
                        return candidate, line.avg_confidence

    # 1b. Delivery receipts often print the store name below the item table ("주문매장:OO점")
    for line in lines:
        text = line.text.strip()
        for prefix in _DELIVERY_MERCHANT_LABELS:
            m = _merchant_label_re(prefix).match(text)
            if m:
                candidate = m.group(1).strip()
                if (
                    candidate
                    and not _is_separator_line(candidate)
                    and not any(h in candidate for h in _ADDRESS_HINTS)
                ):
                    return _strip_trailing_phone(candidate), line.avg_confidence

    # 1c. Compact slash/pipe header line carrying store name + business number
    #     (e.g., "샘플식당 중앙점 / 220-81-62517 / 홍길동")
    for line in top_lines[:4]:
        text = line.text.strip()
        bm = _BIZ_NO_RE.search(text)
        if not bm:
            continue
        before = text[: bm.start()].strip()
        if before.endswith(("/", "|")):
            cand = before.rstrip("/| ").strip()
            comp_cand = _compact(cand)
            if (
                len(cand) >= 2
                and not _is_separator_line(cand)
                and not any(k in comp_cand for k in ("사업자", "등록번호", "번호", "대표", "전화", "tel"))
                and not any(k in comp_cand for k in _HEADER_SKIP_KEYWORDS)
                and not any(h in cand for h in _ADDRESS_HINTS)
            ):
                return _strip_trailing_phone(cand), line.avg_confidence

    # 2. Prefer formal store/company lines over quoted brand slogans
    candidates: list[tuple[str, float]] = []
    for line in top_lines[:7]:
        text = line.text.strip()
        comp = _compact(text)
        if len(re.findall(r"\w", comp)) < 2 and line.avg_confidence < 0.5:
            continue  # background texture read as a letter
        if "매장:" in comp:
            # A tilted photo can put the company's line and the "매장:" line on one row: go on with the company's boxes
            rest = " ".join(t.text for t in line.tokens if "매장:" not in _compact(t.text))
            if "(주)" in rest or "주식회사" in rest:
                text, comp = rest, _compact(rest)
        comp_alpha = re.sub(r"[,:;]+", "", comp)
        if not text or _is_separator_line(text):
            continue
        if _BIZ_NO_RE.search(text) or _extract_date(text) or re.search(r"\b\d{1,2}:\d{2}:\d{2}\b", text):
            continue
        # Card-sale slip headers name no store, but stay out of is_title_like so "신용카드 28,000" still totals
        if any(k in comp_alpha for k in _HEADER_SKIP_KEYWORDS + ("신용카드", "신용매출", "현금매출", "카드매출")):
            continue
        if any(k in comp_alpha for k in _POLICY_SKIP_KEYWORDS) or text.startswith("※"):
            continue
        if any(k in comp for k in ("대표", "전화", "tel", "주소", "본사", "매장:", "유형:")):
            continue
        if "사업자" in comp:
            # Keep a store name printed before a trailing label ("샘플마트 사업자")
            stripped = re.sub(r"\s+사업자(?:등록)?(?:번호)?.*$", "", text).strip()
            if not stripped or "사업자" in _compact(stripped):
                continue
            text = stripped
        if any(h in text for h in _ADDRESS_HINTS):
            continue
        if re.fullmatch(r"[\d\-./:\s()]+", text) or re.fullmatch(r"번\s*호\s*[:：]?\s*\d+", text):
            continue
        text = re.sub(r"^명\s*[:：]\s*", "", text)  # the end of a clipped "매장명:" / "상호명:"
        candidates.append((text, line.avg_confidence))

    for cand, conf in candidates:
        if not _is_quoted_slogan(cand) and any(
            k in cand for k in ("(주)", "주식회사", "호점", "지점", "점", "마트", "카페", "편의점")
        ):
            return _strip_trailing_phone(cand), conf

    for cand, conf in candidates:
        if not _is_quoted_slogan(cand):
            return _strip_trailing_phone(cand), conf

    if candidates:
        return candidates[0]

    # 3. Last resort: compact single-line header containing store name + business number + phone
    #    (e.g., "samplemart 123-45-67890 홍길동 샘플마트 중앙점 (043)123-4567")
    for line in top_lines[:3]:
        text = line.text.strip()
        bm = _BIZ_NO_RE.search(text)
        if not bm:
            continue
        after = re.sub(r"\(?\d{2,4}\)?[-.)\s]?\d{3,4}-\d{4}", "", text[bm.end() :]).strip()
        sm = re.search(
            r"([가-힣A-Za-z0-9()]+(?:\s+[가-힣A-Za-z0-9()]+)?(?:호점|지점|점|마트|스토어|카페|편의점))\s*$",
            after,
        )
        if sm and not any(h in sm.group(1) for h in _ADDRESS_HINTS):
            return sm.group(1).strip(), line.avg_confidence
        before = text[: bm.start()].strip()
        if (
            before
            and len(before) >= 2
            and not any(k in _compact(before) for k in ("사업자", "등록번호", "번호"))
            and not any(h in before for h in _ADDRESS_HINTS)
        ):
            return before, line.avg_confidence

    return "", 1.0


# 승인번호 / 승인No / 승인 alone, with common OCR misreads (숭인, 빈호, 번효) and a short bracketed note
# such as 승인번호(카드). Bare "승인" stays safe: 승인금액 / 승인일시 continue with Hangul, not digits.
# Rarer misreads of 승 (증인번호, 송인번호) and a dropped 승 ("[ 인 번호]") count only with 번호 spelled
# out, and the dropped form only right after an opening bracket: bare 송인 / 보증인 (a name, a
# guarantor) and 개인번호 / 법인번호 / 회원번호 never become the label.
# Defined once: the same label shapes start a match and end the field of the label before it, so a
# new label form can never be swallowed by an earlier 승인금액 / 승인일시 on the same line.
_APPROVAL_LABEL = (
    r"[승숭]\s*인\s*(?P<num>[번빈]\s*[호효]|[Nn]\s*[Oo0])?"
    r"|[승숭증송즘]\s*[인민]\s*(?P<num_misread>[번빈]\s*[호효])"
    r"|(?:^|(?<=[\s\[【(]))\s*인\s*(?P<num_dropped>[번빈]\s*[호효]|[번빈](?=\s*[:：\]\)】>]))"
)
_APPROVAL_RE = re.compile(
    "(?:" + _APPROVAL_LABEL + ")"
    + r"\s*(?:\([^)]{0,6}\))?\s*[\]\)】>]?(?P<field>.*?)"
    + "(?=(?:" + re.sub(r"\(\?P<\w+>", "(?:", _APPROVAL_LABEL) + ")|$)"
)
# A calendar date or a time on the same line ends the approval field, so its digits are not taken.
# A date is recognised by a real year/month/day (2026-12-03), so separators inside the number itself
# (1234-56-78) are kept; a two-digit-year date (26.12.03) counts only as a separate token.
_DATE_MD = r"[-./](?:0?[1-9]|1[0-2])[-./](?:0?[1-9]|[12]\d|3[01])(?!\d)"
_APPROVAL_STOP_RE = re.compile(rf"(?:^|\s)(?:(?:19|20)\d{{2}}{_DATE_MD}|\d{{1,2}}:\d{{2}}(?::\d{{2}})?)|\s\d{{2}}{_DATE_MD}")
# Label suffix after "대표": 이사 / 자 / 자명 / 자성명 / 성명 / 명. Joined to "대표" it is always the label;
# after a space it is the label only if a boundary follows, so "대표 이사라" keeps 이사라 as the name.
# The match is greedy with nothing after it, so a bare label is never captured as the name.
# shortcut: a name joined to "대표" with no space ("대표이사라") loses its label-like start; rare on real slips.
_REP_SUFFIX = r"(?:이\s*사|자\s*(?:성\s*명|명)?|성\s*명|명)"
_REPRESENTATIVE_LABEL_RE = re.compile(
    rf"(?:대\s*표(?:{_REP_SUFFIX}|\s+{_REP_SUFFIX}(?=[\s:：\]\)】>]|$))?|마\s*트\s*점\s*장)\s*[\]\)】>]?\s*[:：]?\s*"
)
_REPRESENTATIVE_NAME_RE = re.compile(r"[가-힣]{2,12}|[A-Za-z][A-Za-z.]*(?:\s[A-Za-z][A-Za-z.]*){0,3}")
# Words that follow "대표" but are not a person's name (대표전화, 대표메뉴, …), or trail a name without spacing
_REPRESENTATIVE_STOP = ("전화", "번호", "메뉴", "상품", "사업자", "주소", "tel", "TEL", "Tel", "팩스")

FORMAT_REJECT_MESSAGE = "올바르지 않은 영수증 형식입니다."
FORMAT_REVIEW_MESSAGE = "영수증 형식 검수가 필요합니다."


_APPROVAL_SEPARATORS = " \t:：.=#-[]()【】>"


_APPROVAL_MASK_CHARS = "*＊#Xx"
_VAN_PREFIXES = frozenset(
    {"KIS", "NICE", "KOCES", "KSNET", "KICC", "JTNET", "KCP", "SMARTRO", "DAOU", "KOVAN", "FDIK", "VAN"}
)
_PHONE_RE = re.compile(r"0\d{1,2}-\d{3,4}-\d{4}")


_UNIT_WORD_RE = re.compile(r"(?:개월|원|개|회)")


def _approval_digits(
    text: str, *, skip_spill: bool = False, allow_van_prefix: bool = False
) -> str:
    """Approval number at the start of a field, normalised to digits ("" when there is none or when
    it cannot be told apart from a neighbouring value: a missing number is safer than a wrong one).

    An approval number is a run of digits (hyphens allowed inside) that ends at whitespace, Hangul
    text or the end. A run continuing into , : 원 개 is an amount / time / quantity; one continuing
    into a mask (*, #, X) is a masked card number; a 0x-xxxx-xxxx run is a phone number. OCR-split
    groups (1234 5678, 1234 - 5678) are joined up to 6 digits. If another bare digit group then
    follows (300123 45, 100000 30012345), where the number ends is unknown and nothing is returned,
    unless that group carries a unit (00 개월). skip_spill lets a table cell skip values that spilled
    in from the neighbouring column (a long 2026/12/03 14:22:01 under 승인일시)."""
    # Same line: a date or time ends the field. Table cell: the approval column never holds one, so a
    # date/time there is spill from the left column and is dropped instead.
    field = _APPROVAL_STOP_RE.sub(" ", text) if skip_spill else _APPROVAL_STOP_RE.split(text)[0]
    words = field.lstrip(_APPROVAL_SEPARATORS).split()
    groups: list[str] = []
    rest = ""
    i = 0
    while i < len(words):
        word = words[i]
        if groups and not word.strip("-–—~"):
            i += 1  # a lone separator between OCR-split groups
            continue
        run_m = re.match(r"\d[\d-]*", word)
        run = run_m.group(0).rstrip("-") if run_m else ""
        rest = word[run_m.end():] if run_m else word
        digits = re.sub(r"\D", "", run)
        if rest.lstrip("([")[:1] and rest.lstrip("([")[0] in _APPROVAL_MASK_CHARS:
            return ""  # 540912****** / 540912(******): a masked card number
        if run and _PHONE_RE.fullmatch(run):
            return ""
        number_like = bool(run) and (
            not rest
            or re.match(r"[가-힣]", rest) is not None and rest[0] not in "원개"
            or rest[0] in "/.()]" and len(digits) >= 6  # 56781234(0): a bracketed suffix ends it
        )
        if not number_like:
            if groups:
                break
            # Some VAN slips print a short VAN code between the label and number ("[승인번호] [KICC] 89014567")
            if (
                allow_van_prefix
                and word.strip("[]()【】>").upper() in _VAN_PREFIXES
                and i + 1 < len(words)
                and re.match(r"\d", words[i + 1])
            ):
                i += 1
                continue
            if skip_spill and "승인" not in word:
                i += 1
                continue
            return ""
        if groups and rest:
            break  # only bare digit groups continue an OCR-split number
        groups.append(digits)
        i += 1
        if rest or len("".join(groups)) >= 6:
            break
    joined = "".join(groups)
    if not 6 <= len(joined) <= 12:
        return ""
    if not rest:  # the number ended at whitespace: check what follows it
        following = [w for w in words[i:] if w.strip("-–—~")]
        nxt = following[0].lstrip("-–—~") if following else ""
        if nxt[:1] and nxt[0] in _APPROVAL_MASK_CHARS:
            return ""  # 540912 ****** 3456 / 540912 -******: the visible prefix of a card number
        if re.fullmatch(r"\d[\d-]*", nxt):
            after = following[1] if len(following) > 1 else ""
            # 00 개월 / 14 : 22 / 12 . 03 are separate values; another bare number is not telling
            if not (_UNIT_WORD_RE.match(after) or after[:1] in tuple(":./")):
                return ""  # where the approval number ends is unknown
    return joined


def _token_spans(line: OcrLine) -> list[tuple[int, int, float, float]]:
    """(start, end, x1, x2) of each token inside line.text; empty when there are no coordinates."""
    spans: list[tuple[int, int, float, float]] = []
    pos = 0
    for tok in getattr(line, "tokens", None) or []:
        if not tok.text:
            continue
        spans.append((pos, pos + len(tok.text), tok.bbox.x1, tok.bbox.x2))
        pos += len(tok.text) + 1  # OcrLine.text joins tokens with one space
    return spans


def _x_extent(spans: list[tuple[int, int, float, float]], start: int, end: int) -> tuple[float, float] | None:
    """Horizontal extent of line.text[start:end], interpolated by character inside each token."""
    xs: list[float] = []
    for s, e, x1, x2 in spans:
        lo, hi = max(start, s), min(end, e)
        if lo < hi:
            per_char = (x2 - x1) / (e - s)
            xs += [x1 + (lo - s) * per_char, x1 + (hi - s) * per_char]
    return (min(xs), max(xs)) if xs else None


def _approval_cell_below(
    label_line: OcrLine, label_start: int, label_end: int, value_line: OcrLine
) -> tuple[str, bool]:
    """Text of value_line that sits in the 승인번호 column, for a label with no number after it.

    Header words are whitespace-separated runs; the label's word(s) form the column ("카드승인번호" is one
    word). Alone on its line, the column is the whole next line. Otherwise the column runs to the
    midpoints with the neighbouring header words, and only next-line words centred inside it count, so
    a value under 승인금액 / 승인일시 never becomes the approval number. Without coordinates a
    multi-column header yields nothing rather than a guess. Returns (cell text, is_table)."""
    header = [w for w in re.finditer(r"\S+", label_line.text) if w.group(0).strip(_APPROVAL_SEPARATORS)]
    label_words = [w for w in header if w.start() < label_end and w.end() > label_start]
    if not label_words:
        return "", False
    others_left = [w for w in header if w.end() <= label_words[0].start()]
    others_right = [w for w in header if w.start() >= label_words[-1].end()]
    if not others_left and not others_right:
        return value_line.text, False

    header_spans, value_spans = _token_spans(label_line), _token_spans(value_line)
    label_x = _x_extent(header_spans, label_words[0].start(), label_words[-1].end())
    if label_x is None or not value_spans:
        return "", True
    left, right = float("-inf"), float("inf")
    if others_left:
        prev_x = _x_extent(header_spans, others_left[-1].start(), others_left[-1].end())
        if prev_x is not None:
            left = (prev_x[1] + label_x[0]) / 2
    if others_right:
        next_x = _x_extent(header_spans, others_right[0].start(), others_right[0].end())
        if next_x is not None:
            right = (label_x[1] + next_x[0]) / 2

    cell: list[str] = []
    prev_in = False
    for w in re.finditer(r"\S+", value_line.text):
        wx = _x_extent(value_spans, w.start(), w.end())
        inside = wx is not None and left <= (wx[0] + wx[1]) / 2 < right
        # A mask continuing a number in the column ("540912 ******") belongs to it, so the
        # masked-card check still sees it even when the mask spills into the next column.
        if prev_in and not inside and not w.group(0).strip("-–—~"):
            cell.append(w.group(0))  # a lone separator inside a card number: keep following it
            continue
        if inside or (prev_in and w.group(0).lstrip("-–—~")[:1] in tuple(_APPROVAL_MASK_CHARS)):
            cell.append(w.group(0))
        prev_in = inside
    return " ".join(cell), True


def _is_next_row(label_line: OcrLine, value_line: OcrLine) -> bool:
    """value_line is the row printed right under label_line: same page and no more than about one
    line of gap. Lines without coordinates cannot be checked and are taken as adjacent."""
    if not getattr(label_line, "tokens", None) or not getattr(value_line, "tokens", None):
        return True
    if value_line.page != label_line.page:
        return False
    lb, vb = label_line.bbox, value_line.bbox
    height = max(1.0, lb.y2 - lb.y1)
    return vb.y1 > lb.y1 and vb.y1 - lb.y2 <= 1.5 * height


_VAN_APPROVAL_FALLBACK_RE = re.compile(
    r"(?:(?:[승숭증송즘]?\s*인|번\s*호|호)\s+[\[(【]?|[\[(【])"
    r"(?:KIS|NICE|KOCES|KSNET|KICC|JTNET|KCP|SMARTRO|DAOU|KOVAN|FDIK)"
    r"[\])】]?\s+(?P<field>.*)",
    re.IGNORECASE,
)
_DATETIME_APPROVAL_FALLBACK_RE = re.compile(
    r"(?:승\s*)?인\s*(?:일\s*)?시\s*[:：].*?\s+번\s*[호효]?\s*[:：]\s*(?P<field>.*)"
)
_INSTALLMENT_APPROVAL_FALLBACK_RE = re.compile(
    r"(?:할\s*부\s*)?개\s*월\s*[:：].*?\s+번\s*[호효]\s*[:：]?(?P<field>.*)"
)
_BARE_NUM_APPROVAL_FALLBACK_RE = re.compile(r"^\s*번\s*[호효]\s*[:：]\s*(?P<field>.*)")
_CARD_APPROVAL_CTX_KEYS = ("신용", "카드", "일시불", "할부", "승인", "결제")
_MASKED_CARD_TOKEN_RE = re.compile(r"\d{4,10}[- ]?[*＊#Xx]{3,}[\d*＊#Xx-]*")
_INSTALLMENT_HINT_RE = re.compile(r"일\s*시\s*[불를블]|할\s*부")
_STANDALONE_APPROVAL_NUM_RE = re.compile(r"(?<![\d\-:./,*＊#Xx])(\d{6,10})(?![\d\-:./,*＊#Xx])")
_EIGHT_DIGITS_RE = re.compile(r"(?<![\d\-:./,*＊#Xx])\d{8}(?![\d\-:./,*＊#Xx])")
_COMPACT_DATE_RE = re.compile(r"(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])")
_ENDS_WITH_VAN_RE = re.compile(rf"(?:{'|'.join(_VAN_PREFIXES)})[\])】]?\s*$", re.IGNORECASE)


def _unlabelled_approval(lines: list[OcrLine], idx: int) -> str:
    """Approval number in a card block whose label was lost: the only eight digits on the line, with an amount after
    them, that stand behind a VAN name, beside the label columns of 승인번호, or alone under the masked card number.

    Terminal and merchant numbers look the same but have no amount after them, so without one the answer is ""."""
    line = lines[idx]
    numbers = list(_EIGHT_DIGITS_RE.finditer(line.text))
    if len(numbers) != 1 or _COMPACT_DATE_RE.fullmatch(numbers[0].group(0)):
        return ""
    before, after = line.text[: numbers[0].start()], line.text[numbers[0].end() :]
    # "단말기번호: KIS 40012345" is labelled, as another number
    is_behind_van = _ENDS_WITH_VAN_RE.search(before) and not re.search(r"번\s*호|단말|가맹|ID", before)
    labels = "".join(t.text for t in getattr(line, "tokens", None) or [] if _is_label_column(t))
    is_under_card = (
        idx > 0
        and re.search(r"\d[*＊#Xx]{2,}", lines[idx - 1].text) is not None
        and _is_next_row(lines[idx - 1], line)
        and not re.search(r"\w", before + after)
        and any("승인" in _compact(prev.text) for prev in lines[max(0, idx - 4) : idx])
    )
    if not (is_under_card or is_behind_van or ("번" in labels and re.search("[승인]", labels))):
        return ""
    if idx + 1 < len(lines) and _is_next_row(line, lines[idx + 1]):
        after += " " + lines[idx + 1].text
    return numbers[0].group(0) if re.search(r"\d,\s?\d", after) else ""


def _extract_approval_number(lines: list[OcrLine]) -> str:
    """Card / cash-receipt approval number (승인번호), label on the same line or value on the next."""
    for idx, line in enumerate(lines):
        # Every label on the line: "승인금액 59,200 승인번호 30012345" must reach the second one
        for m in _APPROVAL_RE.finditer(line.text):
            field = m.group("field")
            # "[승인번호 11 40012345": the closing bracket was read as one or two digits before a complete number
            if line.text[: m.start()].endswith("[") and "]" not in line.text[m.start() : m.start("field")]:
                field = re.sub(r"^\d{1,2}\s+(?=\d{8}(?!\d))", "", field)
            has_num_label = bool(m.group("num") or m.group("num_misread") or m.group("num_dropped"))
            digits = _approval_digits(field, allow_van_prefix=has_num_label)
            # No number after the label: it is on the next line. A bare "승인" qualifies only when
            # nothing but separators follows it, so 승인일시 / 승인금액 never borrow the next line.
            if (
                not re.search(r"\d", field)
                and (has_num_label or not field.strip(_APPROVAL_SEPARATORS))
                and idx + 1 < len(lines)
                and _is_next_row(line, lines[idx + 1])
            ):
                cell, is_table = _approval_cell_below(line, m.start(), m.start("field"), lines[idx + 1])
                digits = _approval_digits(cell, skip_spill=is_table, allow_van_prefix=has_num_label)
            if 6 <= len(digits) <= 12:
                return digits

    # Fallback for severely thermal-clipped approval lines (only when no standard label matched):
    # 1) VAN-prefixed approval ("인 [kicc] 00892345", "호 KOVAN 65671234 235,000")
    # 2) Same-line clipped timestamp + number ("인시:2026-11-04 00:23:45 번:08151230")
    # 3) Clipped installment + number header with value on next row ("개월: 번호: [일시불]" / "[356789012")
    # 4) Vertically merged mobile-card + approval row ("모바일카드 123456789 95000000****1234 일시불")
    # 5) Left-clipped standalone "번호: 12345678" inside a card/approval footer section
    # 6) No label at all, but eight digits placed like an approval number (see _unlabelled_approval)
    seen_card_ctx = False
    for idx, line in enumerate(lines):
        comp = _compact(line.text)
        for pat in (_VAN_APPROVAL_FALLBACK_RE, _DATETIME_APPROVAL_FALLBACK_RE):
            m = pat.search(line.text)
            if m:
                digits = _approval_digits(m.group("field"))
                if 6 <= len(digits) <= 12:
                    return digits
        m_inst = _INSTALLMENT_APPROVAL_FALLBACK_RE.search(line.text)
        if m_inst:
            field = m_inst.group("field")
            digits = _approval_digits(field)
            if (
                not digits
                and not re.search(r"\d", field)
                and idx + 1 < len(lines)
                and _is_next_row(line, lines[idx + 1])
            ):
                digits = _approval_digits(lines[idx + 1].text)
            if 6 <= len(digits) <= 12:
                return digits
        if "카드" in comp and _MASKED_CARD_TOKEN_RE.search(line.text) and _INSTALLMENT_HINT_RE.search(line.text):
            stripped = _MASKED_CARD_TOKEN_RE.sub(" ", line.text)
            cands = _STANDALONE_APPROVAL_NUM_RE.findall(stripped)
            if len(cands) == 1:
                return cands[0]
        if digits := _unlabelled_approval(lines, idx):
            return digits
        next_has_ctx = idx + 1 < len(lines) and any(k in _compact(lines[idx + 1].text) for k in ("승인", "일시불", "할부"))
        if seen_card_ctx or next_has_ctx:
            m_bare = _BARE_NUM_APPROVAL_FALLBACK_RE.match(line.text)
            if m_bare:
                digits = _approval_digits(m_bare.group("field"))
                if 6 <= len(digits) <= 12:
                    return digits
        if any(k in comp for k in _CARD_APPROVAL_CTX_KEYS):
            seen_card_ctx = True
    return ""


def _extract_representative(lines: list[OcrLine]) -> str:
    """Representative name (대표 / 대표자 / 대표자명 / 대표이사 / 마트점장)."""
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
    # Compact slash/pipe header fallback: "샘플식당 중앙점 / 220-81-62517 / 홍길동"
    for line in lines[:4]:
        bm = _BIZ_NO_RE.search(line.text)
        if not bm:
            continue
        after = line.text[bm.end() :].strip()
        m_rep = re.match(r"[/|]\s*([가-힣]{2,4})(?:\s*$|\s+)", after)
        if m_rep:
            cand = m_rep.group(1)
            if not any(stop in cand for stop in _REPRESENTATIVE_STOP):
                return cand
    return ""


def classify_receipt_format(receipt: ReceiptData, *, image_quality_poor: bool = False) -> None:
    """Accept only card/cash-receipt slips: approval number, store name and business number must
    all be present. Fills validation.format_* in place. The representative name is extracted but
    not required: large chains (e.g. supermarkets) often print it small or not at all.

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
    parts = [piece for piece in joined.split() if piece]
    # Retail receipts (e.g. clothing stores) append a standalone 'T' taxable marker after the item amount
    if len(parts) >= 2 and parts[-1] == "T" and _parse_int_token(parts[-2]) is not None:
        parts.pop()
    return parts


def _detach_tax_flag(line: OcrLine, below: str) -> OcrLine:
    """'5,900T' -> '5,900 T' at the end of a line: _split_line_parts then drops the flag. An amount without a comma
    keeps it when the line below is a row of numbers: then "영양제 120T" is the name of that row."""
    if not line.tokens:
        return line
    amount = r"\d{1,3}(?:,\d{3})+" + ("" if re.fullmatch(r"\d[\d,]*(?:\s+\d[\d,]*)+T?", below) else r"|\d{3}")
    last = line.tokens[-1]
    text = re.sub(rf"(?<!\S)({amount})T$", r"\1 T", last.text)
    return OcrLine([*line.tokens[:-1], replace(last, text=text)], line.page)


def _extract_amount_after_label(text: str, labels: tuple[str, ...]) -> int | None:
    """Extract the first amount immediately following any of the given Korean/English labels."""
    normalized = _normalize_number_spacing(text)
    for label in labels:
        m = _label_amount_re(label).search(normalized)
        if m:
            val = _parse_int_token(m.group(1))
            if val is not None:
                return val
    return None


def _extract_discount_summary(text: str, comp: str) -> tuple[int, int] | None:
    """Extract (priority, abs_amount) from a receipt discount summary line, else None."""
    if "할인내역" in comp:
        return None
    if any(k in comp for k in _DISCOUNT_TOTAL_KEYS) or _FUZZY_DISCOUNT_RE.search(text):
        amt = _extract_amount_after_label(text, _DISCOUNT_TOTAL_KEYS)
        if amt is None:
            m = _FUZZY_DISCOUNT_AMOUNT_RE.search(_normalize_number_spacing(text))
            if m:
                amt = _parse_int_token(m.group(1))
        if amt is not None and abs(amt) < 100_000_000:
            return 2, abs(amt)
    if any(k in comp for k in _DISCOUNT_SECONDARY_KEYS):
        amt = _extract_amount_after_label(text, _DISCOUNT_SECONDARY_KEYS)
        if amt is not None and abs(amt) < 100_000_000:
            return 1, abs(amt)
    return None


def _add_discount_candidate(
    out: list[tuple[int, int, float]], text: str, comp: str, conf: float, in_detail: bool
) -> tuple[int, int] | None:
    """Record the line's discount summary in out (skipping named entries under 할인내역); return the hit."""
    disc_hit = _extract_discount_summary(text, comp)
    if disc_hit is not None and not (in_detail and disc_hit[0] == 1):
        out.append((disc_hit[0], disc_hit[1], conf))
    return disc_hit


def _discount_line_item(line: OcrLine, parts: list[str], amount: int, text: str) -> LineItem:
    return LineItem(
        name=_clean_item_name(" ".join(parts[:-1])) or "할인",
        quantity=1,
        unit_price=amount,
        amount=amount,
        confidence=line.avg_confidence,
        raw_line=text,
        bbox=line.bbox,
    )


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
        if n1 == n2:  # unit price and amount with the quantity left out: '500 500' is one item of 500, not 500 of 1 won
            return 1, n1, n2
        if 0 < n1 <= 999 and (abs(n2) >= n1 or (n1 != 0 and n2 % n1 == 0)):
            return n1, n2 // n1, n2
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


_UNIT_SUFFIX_CHARS = frozenset({"개", "병", "잔", "봉", "권", "장", "매", "입", "팩", "통", "건", "명", "인", "원", "회"})


def _parse_single_item_line(
    line: OcrLine,
    *,
    unit_first: bool,
    has_discount: bool = False,
) -> LineItem | None:
    parts = _split_line_parts(line)
    if len(parts) < 2:
        return None

    # Drop a lone stray Hangul character at the far right edge after 3 consistent numeric columns
    # (e.g. receipt fold noise: "10포켓 가상파일(B6) 3,000 1 3,000 운")
    # or after the same amount twice: the quantity between unit price and amount was not read
    if len(parts) >= 4 and re.fullmatch(r"[가-힣]", parts[-1]) and parts[-1] not in _UNIT_SUFFIX_CHARS:
        n_a, n_b, n_c = (_parse_int_token(p) for p in parts[-4:-1])
        if n_b is not None and n_c is not None and (n_b == n_c >= 100 or n_a is not None and n_a * n_b == n_c):
            parts = parts[:-1]

    max_cols = 4 if has_discount else 3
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

    return LineItem(
        name=name,
        quantity=qty,
        unit_price=unit_price,
        amount=amount,
        barcode=_extract_barcode(line.text),
        confidence=line.avg_confidence,
        raw_line=line.text.strip(),
        bbox=line.bbox,
    )


def _merge_bboxes(a: BoundingBox, b: BoundingBox) -> BoundingBox:
    return BoundingBox(
        x1=min(a.x1, b.x1),
        y1=min(a.y1, b.y1),
        x2=max(a.x2, b.x2),
        y2=max(a.y2, b.y2),
    )


def _vat_block(footer_amounts: list[int]) -> tuple[int, int] | None:
    """(supply, VAT) of the one amount that is printed twice and equals supply + 10% VAT, both printed as well: that
    is the total, whatever became of its label. None when nothing fits, or more than one amount does."""
    found = {
        (total - vat, vat)
        for total, times in Counter(footer_amounts).items()
        for vat in footer_amounts
        if times > 1 and total >= 1000 and total - vat in footer_amounts and abs(total - vat * 11) <= 10
    }
    return found.pop() if len(found) == 1 else None


def _select_total_and_apply_discounts(
    data: ReceiptData,
    primary_totals: list[tuple[int, float]],
    secondary_totals: list[tuple[int, float]],
    pending_discounts: list[LineItem],
    footer_amounts: list[int],
    field_confidences: list[float],
) -> tuple[int | None, bool]:
    """Pick total_amount, then apply deferred discount lines; returns (tax_sum, pending_applied)."""
    # 5. Select best total_amount using arithmetic agreement & OCR confidence
    items_sum = sum(item.amount for item in data.items)
    tax_sum = (
        (data.subtotal + data.tax)
        if (data.subtotal is not None and data.tax is not None)
        else None
    )
    if tax_sum is None and not primary_totals and not secondary_totals and (block := _vat_block(footer_amounts)):
        data.subtotal, data.tax = block
        tax_sum = sum(block)

    net_items_sum = items_sum + sum(d.amount for d in pending_discounts)

    def _pick_best_total(candidates: list[tuple[int, float]]) -> tuple[int, float] | None:
        if not candidates:
            return None
        # Ignore garbled 0 totals when positive candidates exist
        positive = [(a, c) for a, c in candidates if a != 0]
        pool = positive if positive else candidates
        # Items minus the deferred discount lines is the amount paid (상품합계 8,000 / 결제금액 7,500)
        if pending_discounts and net_items_sum > 0:
            matched = [(a, c) for a, c in pool if a == net_items_sum]
            if matched:
                return max(matched, key=lambda x: x[1])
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
    pending_applied = False
    if pending_discounts and data.total_amount is not None:
        disc_sum = sum(d.amount for d in pending_discounts)
        cur_sum = sum(it.amount for it in data.items)
        if abs(cur_sum + disc_sum - data.total_amount) < abs(cur_sum - data.total_amount):
            data.items.extend(pending_discounts)
            pending_applied = True
    return tax_sum, pending_applied


def _finalize_discount_amount(
    data: ReceiptData,
    discount_candidates: list[tuple[int, int, float]],
    deferred_discount_candidates: list[tuple[int, int, float]],
    field_confidences: list[float],
    *,
    pending_applied: bool,
) -> None:
    # 5b2. Select receipt-level discount_amount (summary line first, else sum of negative discount items;
    # returns are not discounts, 할긴/말인 are thermal misreads of 할인 e.g. "판족/밥말인 -420")
    best_disc: tuple[int, int, float] | None = None
    if discount_candidates:
        # Highest priority first: an explicit 총할인금액 0 is not overridden by a lower 제휴할인 500
        top = max(c[0] for c in discount_candidates)
        tier = [c for c in discount_candidates if c[0] == top]
        pool = [c for c in tier if c[1] > 0] or tier
        best_disc = max(pool, key=lambda c: (c[1], c[2]))
    elif deferred_discount_candidates and not pending_applied:
        # Negative lines under already-net items summarise a discount already taken ("[할인금액]-500원")
        best_disc = max(deferred_discount_candidates, key=lambda c: (c[0], c[1], c[2]))
    if best_disc is not None:
        data.discount_amount = best_disc[1]
        field_confidences.append(best_disc[2])
    elif data.total_amount is None or data.total_amount >= 0:
        neg_sum = sum(
            -it.amount
            for it in data.items
            if it.amount < 0 and any(k in _compact(it.name) for k in _DISCOUNT_NAME_WORDS)
        )
        if neg_sum > 0:
            data.discount_amount = neg_sum


def _repair_item_digits(
    data: ReceiptData,
    primary_totals: list[tuple[int, float]],
    secondary_totals: list[tuple[int, float]],
    tax_sum: int | None,
    *,
    has_discount: bool,
) -> list[str]:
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
    return repair_notes


def _recover_tax_and_subtotal(data: ReceiptData, footer_amounts: list[int]) -> None:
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
        if data.merchant_name:
            data.merchant_confidence = merchant_conf
        data.approval_number = _extract_approval_number(lines)
        data.representative = _extract_representative(lines)
        field_confidences: list[float] = []
        if data.merchant_name:
            field_confidences.append(merchant_conf)

        unit_first = True
        has_discount = False
        seen_table_header = False
        in_footer = False
        exempt_subtotal: int | None = None
        taxable_subtotal: int | None = None
        primary_totals: list[tuple[int, float]] = []
        secondary_totals: list[tuple[int, float]] = []
        discount_candidates: list[tuple[int, int, float]] = []
        # Negative discount lines before the footer: per-item deductions or a summary under net items
        deferred_discount_candidates: list[tuple[int, int, float]] = []
        in_discount_detail = False
        footer_amounts: list[int] = []
        pending_discounts: list[LineItem] = []
        pending_name_line: OcrLine | None = None
        pending_num_line: tuple[OcrLine, tuple[int, int | None, int]] | None = None

        lines = list(lines)  # merged rows are split here only: raw_lines stays as read
        # A comma amount with the flag shows that this shop prints it; without one, "120T" ends a product name
        if any(re.search(r"\d,\d{3}T$", line.text) for line in lines):
            texts = [line.text for line in lines] + [""]
            lines = [_detach_tax_flag(line, below) for line, below in zip(lines, texts[1:])]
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
            has_column_word = any(k in comp for k in ("상품", "품명", "품목", "메뉴", "단가", "수량"))
            # "할인 금액" alone is a header only as the 2nd line of a split header, else a discount summary
            if is_hdr and not has_column_word and (data.items or not seen_table_header):
                is_hdr = False
            if is_hdr:
                # A summary label alone ("할인금액") is not the item table: never clear items for it
                # Only on page 1: a later page's header must not wipe items already read on earlier pages
                if (
                    not seen_table_header
                    and line.page == 1
                    and has_column_word
                ):
                    # Drop any header/address lines misparsed before the real item table began
                    data.items.clear()
                    seen_table_header = True
                if detected_unit_first is not None:
                    unit_first = detected_unit_first
                if detected_discount:
                    has_discount = True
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
            is_point_line = any(k in comp for k in _POINT_SKIP_KEYS)
            if is_point_line and (data.items or primary_totals or in_footer):
                in_footer = True
                pending_name_line = None
                i += 1
                continue
            has_exempt_sub = _matches_exempt_subtotal(comp)
            # Strip exempt phrases before checking taxable keys so "면세물품가액" does not match "물품가액"
            comp_no_exempt = comp
            for ek in _EXEMPT_SUBTOTAL_KEYS:
                comp_no_exempt = comp_no_exempt.replace(ek, "")
            has_taxable_sub = any(k in comp_no_exempt for k in _TAXABLE_SUBTOTAL_KEYS) or bool(
                _FUZZY_TAXABLE_SUB_RE.search(comp_no_exempt)
            )
            has_generic_sub = any(k in comp_no_exempt for k in _GENERIC_SUBTOTAL_KEYS)
            has_sub = not is_point_line and (has_exempt_sub or has_taxable_sub or has_generic_sub)
            has_tax = not is_point_line and (any(k in comp for k in _TAX_KEYS) or bool(_FUZZY_TAX_RE.search(comp)))
            # 할인합계 / 할인총액 contain 합계 / 총액: strip discount labels before checking total keys
            # so "할인합계 1,000" is not a total, while "합계 4,500 할인금액" still extracts total 4,500
            comp_no_discount = comp
            for dk in _DISCOUNT_TOTAL_KEYS:
                comp_no_discount = comp_no_discount.replace(dk, "")
            is_discount_label = comp_no_discount != comp

            def _grab_total_amount(keys: tuple[str, ...]) -> tuple[int | None, float, int]:
                if not is_discount_label:
                    return _grab_summary_amount(i, text)
                _add_discount_candidate(discount_candidates, text, comp, line.avg_confidence, in_discount_detail)
                total_text = _DISCOUNT_TOTAL_STRIP_RE.sub(" ", text)
                return _extract_amount_after_label(total_text, keys), line.avg_confidence, i

            # Single line carrying both subtotal and tax (e.g. "공급가액 12,728 부가세 1,272")
            # or both taxable and tax-exempt subtotals ("과세금액 12,728 면세금액(*) 0")
            if not is_title_like and has_sub and (has_tax or (has_taxable_sub and has_exempt_sub)):
                pending_name_line = None
                matched_any = False
                if has_taxable_sub:
                    # Drop exempt labels first so 물품가액 is not found inside 면세물품가액
                    taxable_text = _EXEMPT_SUBTOTAL_STRIP_RE.sub(" ", text)
                    t_sub = _extract_amount_after_label(taxable_text, _TAXABLE_SUBTOTAL_KEYS)
                    if t_sub is not None:
                        taxable_subtotal = t_sub
                        footer_amounts.append(t_sub)
                        matched_any = True
                elif has_generic_sub and not has_exempt_sub:
                    g_sub = _extract_amount_after_label(text, _GENERIC_SUBTOTAL_KEYS)
                    if g_sub is not None:
                        data.subtotal = g_sub
                        footer_amounts.append(g_sub)
                        matched_any = True
                if has_exempt_sub:
                    e_sub = _extract_amount_after_label(text, _EXEMPT_SUBTOTAL_KEYS + ("면세",))
                    if e_sub is not None:
                        exempt_subtotal = e_sub
                        footer_amounts.append(e_sub)
                        matched_any = True
                if taxable_subtotal is not None and exempt_subtotal is not None:
                    data.subtotal = taxable_subtotal + exempt_subtotal
                elif taxable_subtotal is not None:
                    data.subtotal = taxable_subtotal
                elif exempt_subtotal is not None:
                    data.subtotal = exempt_subtotal
                if has_tax:
                    tx = _extract_amount_after_label(text, _TAX_KEYS)
                    if tx is not None:
                        data.tax = tx
                        footer_amounts.append(tx)
                        matched_any = True
                if matched_any:
                    field_confidences.append(line.avg_confidence)
                    in_footer = True
                    i += 1
                    continue

            if not is_title_like and has_sub:
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None:
                    # Do not let a post-policy VAT-inclusive summary overwrite an already VAT-consistent subtotal
                    keep_existing_taxable = (
                        has_taxable_sub
                        and taxable_subtotal is not None
                        and data.tax is not None
                        and data.tax > 0
                        and abs(taxable_subtotal - data.tax * 10) <= max(20, taxable_subtotal // 50)
                        and abs(amt - data.tax * 10) > max(20, amt // 50)
                    )
                    if not keep_existing_taxable:
                        if has_exempt_sub:
                            exempt_subtotal = amt
                        elif has_taxable_sub:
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

            if not is_title_like and has_tax:
                pending_name_line = None
                amt, conf, i = _grab_summary_amount(i, text)
                if amt is not None:
                    # Do not let a discounted card-slip partial VAT overwrite an already VAT-consistent receipt tax
                    keep_existing_tax = (
                        taxable_subtotal is not None
                        and data.tax is not None
                        and data.tax > 0
                        and abs(taxable_subtotal - data.tax * 10) <= max(20, taxable_subtotal // 50)
                        and abs(taxable_subtotal - amt * 10) > max(20, taxable_subtotal // 50)
                    )
                    if not keep_existing_tax:
                        data.tax = amt
                        field_confidences.append(conf)
                    footer_amounts.append(amt)
                    in_footer = True
                elif i >= 4 or data.items:
                    in_footer = True
                i += 1
                continue

            if not is_title_like and not is_point_line and any(k in comp_no_discount for k in _SECONDARY_TOTAL_KEYS):
                pending_name_line = None
                amt, conf, i = _grab_total_amount(_SECONDARY_TOTAL_KEYS)
                if amt is not None and abs(amt) >= 100:
                    secondary_totals.append((amt, conf))
                    footer_amounts.append(amt)
                    in_footer = True
                elif data.items or primary_totals:
                    in_footer = True
                i += 1
                continue

            is_primary_total = any(k in comp_no_discount for k in _PRIMARY_TOTAL_KEYS) or bool(
                re.fullmatch(r"총?계[:：]?[￦₩\\#]?[\d,]{3,}원?", comp)  # "계 2" counts the items
            )
            if not is_title_like and not is_point_line and is_primary_total:
                pending_name_line = None
                amt, conf, i = _grab_total_amount(_PRIMARY_TOTAL_KEYS)
                if amt is not None:
                    primary_totals.append((amt, conf))
                    footer_amounts.append(amt)
                    in_footer = True
                elif i >= 4 or data.items:
                    in_footer = True
                i += 1
                continue

            # A negative discount line ("할인액 -500", "할인금액 -500") before the footer may be either
            # an interleaved deduction or a summary for already-net items: record the discount candidate,
            # defer the negative item via pending_discounts (applied only if total arithmetic needs it),
            # and keep in_footer=False so subsequent items are never dropped.
            is_inline_neg_discount = (
                not in_footer
                and (is_discount_label or bool(_FUZZY_DISCOUNT_RE.search(text)))
                and not comp.startswith("총")
                and (_extract_last_amount(text) or 0) < 0
            )
            if not is_title_like and is_inline_neg_discount and (data.items or primary_totals):
                pending_name_line = None
                _add_discount_candidate(
                    deferred_discount_candidates, text, comp, line.avg_confidence, in_discount_detail
                )
                neg_amt = _extract_last_amount(text)
                if neg_amt is not None and neg_amt < 0:
                    pending_discounts.append(_discount_line_item(line, _split_line_parts(line), neg_amt, text))
                i += 1
                continue
            if (
                not is_title_like
                and (
                    _is_footer_line(text)
                    or _is_misread_summary_label(text)
                    or _is_stacked_summary(line)
                    or is_discount_label
                    or bool(re.fullmatch(r"수\s*량\s*[:：]?\s*\d+", text.strip()))
                )
                and (data.items or primary_totals)
            ):
                in_footer = True
                pending_name_line = None
                if "할인내역" in comp:
                    in_discount_detail = True
                disc_hit = _add_discount_candidate(
                    discount_candidates, text, comp, line.avg_confidence, in_discount_detail
                )
                if disc_hit is not None:
                    amt = _extract_last_amount(text)
                    if amt is not None:
                        footer_amounts.append(amt)
                elif (
                    (any(k in comp for k in _DISCOUNT_TOTAL_KEYS) or _FUZZY_DISCOUNT_RE.search(text))
                    and not re.search(r"\d", text)
                    and i + 1 < len(lines)
                ):
                    nxt_val = _parse_int_token(lines[i + 1].text.strip())
                    if nxt_val is not None and abs(nxt_val) < 100_000_000:
                        avg_c = (line.avg_confidence + lines[i + 1].avg_confidence) / 2.0
                        discount_candidates.append((2, abs(nxt_val), avg_c))
                        footer_amounts.append(nxt_val)
                        i += 2
                        continue
                else:
                    amt = _extract_last_amount(text)
                    if amt is not None:
                        footer_amounts.append(amt)
                i += 1
                continue

            if in_footer:
                if not is_title_like:
                    if "할인내역" in comp:
                        in_discount_detail = True
                    # Named entries under 할인내역 (제휴할인 1,200 / 쿠폰할인 800) are details, not the summary
                    _add_discount_candidate(
                        discount_candidates, text, comp, line.avg_confidence, in_discount_detail
                    )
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
                        pending_discounts.append(_discount_line_item(line, parts_f, disc, text))
                        i += 1
                        continue
                amt = _extract_last_amount(text)
                if amt is not None:
                    footer_amounts.append(amt)
                i += 1
                continue

            # 4. Line-item parsing (only before footer starts)
            if not _is_meta_line(text):
                if rows := _split_merged_rows(line):
                    lines[i : i + 1] = rows
                    continue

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
                        if _is_item_name_candidate(cleaned_cand, comp, data.merchant_name):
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

                # 4d. A row whose name was not read: only if unit price x quantity = amount, and the name stays empty.
                # The row before it must print its own columns, or this is that item's detail line ("가상음료 6,000")
                row_parts = _split_line_parts(line)
                nums = [v for part in row_parts if (v := _parse_int_token(part)) is not None]
                if (
                    data.items
                    and _columns_agree(data.items[-1])
                    and len(nums) == len(row_parts) == 3
                    and nums[0] * nums[1] == nums[2] >= 100
                    and (num_cols := _parse_numeric_columns(nums, unit_first=unit_first)) is not None
                ):
                    qty, unit_price, amount = num_cols
                    data.items.append(
                        LineItem(
                            name="",
                            quantity=qty,
                            unit_price=unit_price,
                            amount=amount,
                            confidence=line.avg_confidence,
                            raw_line=text,
                            bbox=line.bbox,
                        )
                    )
                    i += 1
                    continue

                # 4e. Standard single-line item
                item = _parse_single_item_line(
                    line,
                    unit_first=unit_first,
                    has_discount=has_discount,
                )
                if item is not None:
                    # Inline discount + resulting net price (e.g. "할인30% -40,500 94,500" right under
                    # a 135,000 item): record the negative discount (-40,500), not the net price again
                    if (
                        item.unit_price is not None
                        and item.unit_price < 0 < item.amount
                        and data.items
                        and data.items[-1].amount + item.unit_price == item.amount
                        and any(k in _compact(item.name) for k in _DISCOUNT_NAME_WORDS)
                    ):
                        item.amount = item.unit_price
                        item.quantity = 1
                    data.items.append(item)
                    pending_name_line = None
                    i += 1
                    continue

                # Bracketed POS product codes like [2345678] belong to the item right above
                m_code = re.fullmatch(r"\[(\d{4,14})\]", text)
                if m_code:
                    if data.items and not data.items[-1].barcode:
                        data.items[-1].barcode = m_code.group(1)
                    pending_name_line = None
                    i += 1
                    continue

                cleaned_cand = _clean_item_name(text)
                if _is_item_name_candidate(cleaned_cand, comp, data.merchant_name):
                    pending_name_line = line
                else:
                    pending_name_line = None

            i += 1

        # 4f. Unlabeled business number: checksum-valid 10-digit number in header (phones start with 0)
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

        tax_sum, pending_applied = _select_total_and_apply_discounts(
            data, primary_totals, secondary_totals, pending_discounts, footer_amounts, field_confidences
        )
        _finalize_discount_amount(
            data, discount_candidates, deferred_discount_candidates, field_confidences,
            pending_applied=pending_applied,
        )
        repair_notes = _repair_item_digits(
            data, primary_totals, secondary_totals, tax_sum, has_discount=has_discount
        )
        _recover_tax_and_subtotal(data, footer_amounts)

        data.validation = self._validate(data, data.raw_lines, field_confidences)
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
        items_sum, expected_total, diff, is_balanced, tax_consistent = compute_balance(data)
        warnings: list[str] = []

        # 1. Business registration number NTS checksum check
        biz_valid: bool | None = None
        if data.business_number:
            biz_valid = is_valid_korean_biz_number(data.business_number)
            if not biz_valid:
                warnings.append(
                    f"Business number ({data.business_number}) failed NTS checksum verification."
                )

        # 2. Evaluate OCR confidence on extracted accounting fields & items first;
        # only include decorative/unparsed raw lines when arithmetic is unbalanced.
        checked_confs = list(field_confidences or []) + [item.confidence for item in data.items]
        if not is_balanced or not checked_confs:
            checked_confs.extend(line.avg_confidence for line in lines)

        has_low_conf = any(conf < self.low_confidence_threshold for conf in checked_confs)
        if has_low_conf:
            warnings.append("Low OCR confidence detected on one or more extracted fields.")

        warnings.extend(balance_warnings(data))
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
