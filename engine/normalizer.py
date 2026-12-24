from collections.abc import Callable
from datetime import datetime, timezone
from functools import lru_cache
import re

from .catalog import AliasEntry, CatalogItemEntry, CatalogStore, MerchantEntry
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


@lru_cache(maxsize=2048)
def _to_jamo_tuple(text: str) -> tuple[str, ...]:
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
    return tuple(out)


def to_jamo_sequence(text: str) -> list[str]:
    """Decompose Korean Hangul syllables into compatibility Jamo characters."""
    return list(_to_jamo_tuple(text))


def jamo_similarity(a: str, b: str) -> float:
    """Weighted Jamo Levenshtein similarity in [0.0, 1.0] tuned for thermal OCR errors."""
    seq_a = _to_jamo_tuple(a)
    seq_b = _to_jamo_tuple(b)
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


def _iso_time(value: str) -> datetime:
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError:
        return datetime.min.replace(tzinfo=timezone.utc)
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def _correction_overrides(alias: AliasEntry | None, store: MerchantEntry, known: list[str]) -> bool:
    """Whether a reviewer correction (alias raw -> another known store) outranks a store of the same name.

    The latest decision wins, unless the store was confirmed more often than the correction was made:
    a typo saved once and later corrected gives way, while a branch confirmed again and again keeps
    its name when one of its receipts turns out to be another branch misread. Nothing is deleted;
    confirming the store again makes it newer and restores it."""
    if alias is None or alias.canonical_name == store.canonical_name or alias.canonical_name not in known:
        return False
    newer = _iso_time(alias.updated_at) > _iso_time(store.updated_at)
    return newer and alias.confirm_count >= store.confirm_count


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
        merchant_keep_confidence: float = 0.9,
        merchant_only: bool = False,
    ) -> None:
        self.store = store
        self.merchant_only = merchant_only
        self.merchant_typo_threshold = merchant_typo_threshold
        self.merchant_keep_confidence = merchant_keep_confidence
        self.auto_apply_threshold = auto_apply_threshold
        self.suggest_threshold = suggest_threshold
        self.global_auto_threshold = global_auto_threshold
        self.global_suggest_threshold = global_suggest_threshold

    def normalize(self, receipt: ReceiptData) -> ReceiptData:
        """Apply safe catalog normalization / suggestions to a parsed ReceiptData."""
        biz = receipt.business_number.strip()
        if not receipt.raw_merchant_name:
            receipt.raw_merchant_name = receipt.merchant_name

        alias_cache: dict[str, AliasEntry | None] = {}
        # 1. Merchant name
        self._normalize_merchant(receipt, biz, alias_cache)

        for item in receipt.items:
            if not item.raw_name:
                item.raw_name = item.name
        if self.merchant_only:
            return receipt

        merchant_items = self.store.list_merchant_items(biz) if biz else []
        by_barcode: dict[str, CatalogItemEntry] = {}
        for entry in merchant_items:
            if entry.barcode:
                by_barcode.setdefault(entry.barcode, entry)  # the first entry with a barcode wins

        # The global catalog is a Supabase call: fetch it once, and only when an item gets as far as Tier 3
        global_items: list[CatalogItemEntry] | None = None

        def load_global_items() -> list[CatalogItemEntry]:
            nonlocal global_items
            if global_items is None:
                global_items = self.store.list_global_items(min_confirm_count=2)
            return global_items

        for item in receipt.items:
            self._normalize_item(item, biz, merchant_items, by_barcode, load_global_items, alias_cache)

        return receipt

    def _find_alias_cached(
        self, business_number: str, raw_text: str, cache: dict[str, AliasEntry | None]
    ) -> AliasEntry | None:
        key = raw_text.strip()
        if not key:
            return None
        if key not in cache:
            cache[key] = self.store.find_alias(business_number, key)
        return cache[key]

    def _normalize_item(
        self,
        item: LineItem,
        business_number: str,
        merchant_items: list[CatalogItemEntry],
        by_barcode: dict[str, CatalogItemEntry],
        load_global_items: Callable[[], list[CatalogItemEntry]],
        alias_cache: dict[str, AliasEntry | None],
    ) -> None:
        # Tier 0: Exact human-confirmed typo alias (raw OCR text -> canonical name)
        alias = self._find_alias_cached(business_number, item.name, alias_cache)
        if alias is not None and alias.canonical_name:
            item.name = alias.canonical_name
            item.suggested_name = ""
            item.match_score = 1.0
            return

        # Tier 1: Exact barcode / POS product-code match (~100% precision)
        # Short POS codes (4-7 digits) are scoped to the same merchant to avoid cross-store collisions;
        # standard 8-14 digit EAN/JAN barcodes can match globally across stores.
        if item.barcode:
            hit = by_barcode.get(item.barcode)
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
        for entry in load_global_items():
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

    def _normalize_merchant(
        self, receipt: ReceiptData, biz: str, alias_cache: dict[str, AliasEntry | None]
    ) -> None:
        """Keep the store name as read; a catalog name is a suggestion, never a substitute.

        One business number covers many branches (e.g. a supermarket chain), so a confidently read name that is not
        in the catalog is a new branch, not a misread of a known one. Only a poorly read line
        (confidence < merchant_keep_confidence) whose spelling is near-identical to a known store
        (an OCR typo such as 가나다중부잠) is corrected. Otherwise a similar known name is offered in
        suggested_merchant_name, and a very different one is ignored. A missing name is never filled."""
        name = receipt.merchant_name
        if not name:
            return
        merchants = self.store.list_merchants(biz) if biz else []
        known = [m.canonical_name for m in merchants]
        m_alias = self._find_alias_cached(biz, name, alias_cache)
        exact = next((m for m in merchants if _clean_for_match(m.canonical_name) == _clean_for_match(name)), None)
        if exact is not None:
            if not _correction_overrides(m_alias, exact, known):
                return  # already a known store, exactly as read
            assert m_alias is not None
            # The reviewer's correction decides the target, not whichever branch spells closest
            candidates = [m_alias.canonical_name]
        # Merchant and item aliases share one table: with a business number, trust only an alias
        # that points at one of this business's known stores.
        elif m_alias is not None and (not biz or m_alias.canonical_name in known):
            candidates = [m_alias.canonical_name]  # a reviewer's correction outranks a closer spelling
        else:
            candidates = list(known)
        best, best_sim = "", 0.0
        for cand in candidates:
            sim = jamo_similarity(_clean_for_match(name), _clean_for_match(cand))
            if sim > best_sim:
                best, best_sim = cand, sim
        if not best:
            return
        conf = receipt.merchant_confidence
        if best_sim >= self.merchant_typo_threshold and conf is not None and conf < self.merchant_keep_confidence:
            receipt.merchant_name = best
        elif best_sim >= self.suggest_threshold:
            receipt.suggested_merchant_name = best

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
