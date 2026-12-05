import re

from .catalog import CatalogItemEntry, CatalogStore
from .schemas import LineItem, ReceiptData

_CHOSEONG = (
    "ㄱ", "ㄲ", "ㄴ", "ㄷ", "ㄸ", "ㄹ", "ㅁ", "ㅂ", "ㅃ",
    "ㅅ", "ㅆ", "ㅇ", "ㅈ", "ㅉ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ",
)
_JUNGSEONG = (
    "ㅏ", "ㅐ", "ㅑ", "ㅒ", "ㅓ", "ㅔ", "ㅕ", "ㅖ", "ㅗ", "ㅘ",
    "ㅙ", "ㅚ", "ㅛ", "ㅜ", "ㅝ", "ㅞ", "ㅟ", "ㅠ", "ㅡ", "ㅢ", "ㅣ",
)
_JONGSEONG = (
    "", "ㄱ", "ㄲ", "ㄳ", "ㄴ", "ㄵ", "ㄶ", "ㄷ", "ㄹ", "ㄺ",
    "ㄻ", "ㄼ", "ㄽ", "ㄾ", "ㄿ", "ㅀ", "ㅁ", "ㅂ", "ㅄ", "ㅅ",
    "ㅆ", "ㅇ", "ㅈ", "ㅊ", "ㅋ", "ㅌ", "ㅍ", "ㅎ",
)

# Common thermal-receipt OCR confusion pairs and reduced substitution costs
_LOW_COST_PAIRS = (
    ("ㄱ", "ㅋ"), ("ㄱ", "ㄲ"), ("ㅋ", "ㄲ"),
    ("ㄷ", "ㅌ"), ("ㄷ", "ㄴ"), ("ㄷ", "ㄸ"), ("ㄴ", "ㄹ"),
    ("ㅂ", "ㅍ"), ("ㅂ", "ㅁ"), ("ㅍ", "ㅁ"), ("ㅂ", "ㅃ"),
    ("ㅈ", "ㅊ"), ("ㅈ", "ㅉ"), ("ㅊ", "ㅉ"),
    ("ㅅ", "ㅆ"), ("ㅅ", "ㅈ"), ("ㅅ", "ㅊ"),
    ("ㅇ", "ㅁ"), ("ㅇ", "ㅎ"),
    ("ㅗ", "ㅛ"), ("ㅜ", "ㅠ"), ("ㅓ", "ㅕ"), ("ㅏ", "ㅑ"),
    ("ㅓ", "ㅣ"), ("ㅔ", "ㅐ"), ("ㅔ", "ㅓ"), ("ㅐ", "ㅏ"), ("ㅡ", "ㅣ"),
)
_MED_COST_PAIRS = (
    ("ㅇ", "ㄴ"), ("ㄹ", "ㅌ"), ("ㅁ", "ㄹ"), ("ㅂ", "ㅎ"), ("ㄱ", "ㄷ"),
)


def _build_cost_map() -> dict[tuple[str, str], float]:
    table: dict[tuple[str, str], float] = {}
    for a, b in _MED_COST_PAIRS:
        table[(a, b)] = 0.45
        table[(b, a)] = 0.45
    for a, b in _LOW_COST_PAIRS:
        table[(a, b)] = 0.25
        table[(b, a)] = 0.25
    return table


_SUB_COST = _build_cost_map()


def _clean_for_match(text: str) -> str:
    return re.sub(r"\s+", "", text).lower()


def to_jamo_sequence(text: str) -> list[str]:
    """Decompose Korean Hangul syllables into compatibility Jamo characters."""
    out: list[str] = []
    for ch in _clean_for_match(text):
        code = ord(ch)
        if 0xAC00 <= code <= 0xD7A3:
            offset = code - 0xAC00
            cho = offset // 588
            jung = (offset % 588) // 28
            jong = offset % 28
            out.append(_CHOSEONG[cho])
            out.append(_JUNGSEONG[jung])
            if jong:
                out.append(_JONGSEONG[jong])
        else:
            out.append(ch)
    return out


def jamo_similarity(a: str, b: str) -> float:
    """Weighted Jamo Levenshtein similarity in [0.0, 1.0] tuned for thermal OCR errors."""
    seq_a = to_jamo_sequence(a)
    seq_b = to_jamo_sequence(b)
    if not seq_a and not seq_b:
        return 1.0
    if not seq_a or not seq_b:
        return 0.0
    if seq_a == seq_b:
        return 1.0

    len_a, len_b = len(seq_a), len(seq_b)
    prev = [float(j) for j in range(len_b + 1)]
    for i in range(1, len_a + 1):
        curr = [float(i)] + [0.0] * len_b
        ca = seq_a[i - 1]
        for j in range(1, len_b + 1):
            cb = seq_b[j - 1]
            sub = 0.0 if ca == cb else _SUB_COST.get((ca, cb), 1.0)
            curr[j] = min(
                prev[j] + 1.0,       # deletion
                curr[j - 1] + 1.0,   # insertion
                prev[j - 1] + sub,   # substitution
            )
        prev = curr

    dist = prev[len_b]
    max_len = float(max(len_a, len_b))
    return max(0.0, 1.0 - (dist / max_len))


def _price_relation(a: int | None, b: int | None) -> tuple[bool, float]:
    """Return (is_exact_match, bonus_score)."""
    if a is None or b is None or a <= 0 or b <= 0:
        return False, 0.0
    if a == b:
        return True, 0.15
    ratio = abs(a - b) / float(max(a, b))
    if ratio <= 0.15:
        return False, 0.08
    return False, 0.0


class ReceiptNormalizer:
    """3-tier catalog normalizer (barcode -> merchant+price+Jamo -> global Jamo)."""

    def __init__(
        self,
        store: CatalogStore,
        *,
        auto_apply_threshold: float = 0.85,
        suggest_threshold: float = 0.65,
        global_auto_threshold: float = 0.88,
        global_suggest_threshold: float = 0.75,
        merchant_typo_threshold: float = 0.9,
    ) -> None:
        self.store = store
        self.merchant_typo_threshold = merchant_typo_threshold
        self.auto_apply_threshold = auto_apply_threshold
        self.suggest_threshold = suggest_threshold
        self.global_auto_threshold = global_auto_threshold
        self.global_suggest_threshold = global_suggest_threshold

    def normalize(self, receipt: ReceiptData) -> ReceiptData:
        """Apply safe catalog normalization / suggestions to a parsed ReceiptData."""
        biz = receipt.business_number.strip()
        if not receipt.raw_merchant_name:
            receipt.raw_merchant_name = receipt.merchant_name

        # 1. Merchant name: fix OCR typos only, never fill or swap the name from the business number.
        #    One number can cover many branches (e.g. 이마트), so a learned name is applied only when
        #    it is a near-identical spelling of what was read; a missing name stays missing.
        merchant = self.store.get_merchant(biz) if biz and receipt.merchant_name else None
        exact = merchant is not None and _clean_for_match(merchant.canonical_name) == _clean_for_match(
            receipt.merchant_name
        )
        # A name that already matches the merchant record is correct as read; a stale alias
        # (e.g. 이마트 청주점 -> 이마트 충주점) must not override it.
        if receipt.merchant_name and not exact:
            candidates: list[str] = []
            m_alias = self.store.find_alias(biz, receipt.merchant_name)
            if m_alias is not None:
                candidates.append(m_alias.canonical_name)
            if merchant is not None:
                candidates.append(merchant.canonical_name)
            for cand in candidates:
                if cand and self._is_merchant_typo(receipt.merchant_name, cand):
                    receipt.merchant_name = cand
                    break

        merchant_items = self.store.list_merchant_items(biz) if biz else []
        global_items = self.store.list_global_items(min_confirm_count=2)

        for item in receipt.items:
            if not item.raw_name:
                item.raw_name = item.name
            self._normalize_item(item, biz, merchant_items, global_items)

        return receipt

    def _normalize_item(
        self,
        item: LineItem,
        business_number: str,
        merchant_items: list[CatalogItemEntry],
        global_items: list[CatalogItemEntry],
    ) -> None:
        # Tier 0: Exact human-confirmed typo alias (raw OCR text -> canonical name)
        alias = self.store.find_alias(business_number, item.name)
        if alias is not None and alias.canonical_name:
            item.name = alias.canonical_name
            item.suggested_name = ""
            item.match_score = 1.0
            return

        # Tier 1: Exact barcode / POS product-code match (~100% precision)
        # Short POS codes (4-7 digits) are scoped to the same merchant to avoid cross-store collisions;
        # standard 8-14 digit EAN/JAN barcodes can match globally across stores.
        if item.barcode:
            hit = next(
                (e for e in merchant_items if e.barcode and e.barcode == item.barcode),
                None,
            )
            if hit is None and len(item.barcode) >= 8:
                hit = self.store.find_by_barcode(item.barcode)
            if hit is not None and hit.canonical_name:
                item.name = hit.canonical_name
                item.suggested_name = ""
                item.match_score = 1.0
                return

        compact_name = _clean_for_match(item.name)
        is_short = len(compact_name) <= 2

        # Tier 2: Merchant-scoped + price + weighted Jamo similarity
        best_merchant: tuple[CatalogItemEntry, float, float, bool] | None = None
        for entry in merchant_items:
            sim = jamo_similarity(item.name, entry.canonical_name)
            exact_price, bonus = _price_relation(item.unit_price, entry.unit_price)
            combined = min(1.0, sim + bonus)
            if best_merchant is None or combined > best_merchant[1]:
                best_merchant = (entry, combined, sim, exact_price)

        if best_merchant is not None:
            entry, combined, sim, exact_price = best_merchant
            if _clean_for_match(entry.canonical_name) == compact_name:
                item.match_score = 1.0
                item.suggested_name = ""
                return

            if is_short:
                # Short 1-2 char words: auto-apply only with very strong Jamo match + exact price + repeated confirmation
                if exact_price and sim >= 0.85 and entry.confirm_count >= 2:
                    item.name = entry.canonical_name
                    item.suggested_name = ""
                    item.match_score = round(combined, 3)
                    return
                if combined >= self.suggest_threshold and (exact_price or sim >= 0.60):
                    item.suggested_name = entry.canonical_name
                    item.match_score = round(combined, 3)
                    return
            else:
                if (
                    combined >= self.auto_apply_threshold
                    and sim >= 0.72
                    and (entry.confirm_count >= 2 or exact_price)
                ):
                    item.name = entry.canonical_name
                    item.suggested_name = ""
                    item.match_score = round(combined, 3)
                    return
                if combined >= self.suggest_threshold and sim >= 0.50:
                    item.suggested_name = entry.canonical_name
                    item.match_score = round(combined, 3)
                    return

        # Tier 3: Global popular catalog (conservative thresholds)
        best_global: tuple[CatalogItemEntry, float] | None = None
        for entry in global_items:
            sim = jamo_similarity(item.name, entry.canonical_name)
            if best_global is None or sim > best_global[1]:
                best_global = (entry, sim)

        if best_global is not None:
            entry, sim = best_global
            if _clean_for_match(entry.canonical_name) == compact_name:
                item.match_score = 1.0
                item.suggested_name = ""
                return
            if not is_short and sim >= self.global_auto_threshold:
                item.name = entry.canonical_name
                item.suggested_name = ""
                item.match_score = round(sim, 3)
                return
            if sim >= self.global_suggest_threshold:
                item.suggested_name = entry.canonical_name
                item.match_score = round(sim, 3)

    def _is_merchant_typo(self, read: str, canonical: str) -> bool:
        """True when two store names differ only by an OCR-sized typo (not a different branch)."""
        return jamo_similarity(_clean_for_match(read), _clean_for_match(canonical)) >= self.merchant_typo_threshold

    def learn(self, receipt: ReceiptData) -> None:
        """Persist human-verified merchant/items, record typo->canonical aliases, and clean stale typos."""
        biz = receipt.business_number.strip()
        biz_ok = True
        if receipt.validation is not None and receipt.validation.business_number_valid is False:
            biz_ok = False
        biz_key = biz if biz_ok else ""

        merchant_clean = receipt.merchant_name.strip()
        if biz and biz_ok and merchant_clean:
            self.store.upsert_merchant(biz, merchant_clean)
        raw_merchant = receipt.raw_merchant_name.strip()
        # Only a typo-sized fix becomes an alias; a wholly different name (another branch, or a name the
        # catalog substituted) must not be replayed onto future receipts.
        if (
            raw_merchant
            and merchant_clean
            and _clean_for_match(raw_merchant) != _clean_for_match(merchant_clean)
            and self._is_merchant_typo(raw_merchant, merchant_clean)
        ):
            self.store.upsert_alias(biz_key, raw_merchant, merchant_clean)

        for item in receipt.items:
            name = item.name.strip()
            if not name:
                continue
            raw_name = item.raw_name.strip()
            if raw_name and _clean_for_match(raw_name) != _clean_for_match(name):
                self.store.upsert_alias(biz_key, raw_name, name)
                self.store.delete_item_by_name(biz_key, raw_name)
            unit_price = item.unit_price
            if unit_price is None and item.quantity > 0 and item.amount > 0:
                unit_price = item.amount // item.quantity
            self.store.upsert_item(
                business_number=biz_key,
                barcode=item.barcode.strip(),
                canonical_name=name,
                unit_price=unit_price,
            )
