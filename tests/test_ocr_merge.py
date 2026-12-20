import random
import unittest

from engine import EngineConfig
from engine.ocr_paddle import (
    PaddleOcrBackend,
    _compact_text,
    _is_numeric_text,
    _overlap_area,
    _shared_boundary_chars,
    group_tokens_into_lines,
    merge_overlapping_tokens,
)
from engine.parser import ReceiptParser
from engine.schemas import BoundingBox, OcrToken


# The previous implementation, kept as the reference: after every edit it started over from the first pair.
def _restarting_merge(
    tokens: list[OcrToken],
    polys: list[list[list[float]]],
) -> tuple[list[OcrToken], list[list[list[float]]]]:
    # ponytail: O(n^2) pair scan per page; fine for receipts (~hundreds of boxes).
    items = list(zip(tokens, polys))
    changed = True
    while changed:
        changed = False
        for i in range(len(items)):
            for j in range(i + 1, len(items)):
                (a, pa), (b, pb) = items[i], items[j]
                if a.page != b.page:
                    continue
                inter = _overlap_area(a.bbox, b.bbox)
                if inter <= 0:
                    continue
                at, bt = _compact_text(a.text), _compact_text(b.text)
                small_area = min(
                    a.bbox.width * a.bbox.height, b.bbox.width * b.bbox.height
                ) or 1.0
                if inter / small_area >= 0.8 and (at in bt or bt in at):
                    keep_a = (len(at), a.confidence) >= (len(bt), b.confidence)
                    del items[j if keep_a else i]
                    changed = True
                    break

                left, right = (items[i], items[j]) if a.bbox.x1 <= b.bbox.x1 else (items[j], items[i])
                (lt_tok, lp), (rt_tok, rp) = left, right
                v_overlap = min(a.bbox.y2, b.bbox.y2) - max(a.bbox.y1, b.bbox.y1)
                if (
                    v_overlap < 0.6 * min(a.bbox.height, b.bbox.height)
                    or _is_numeric_text(lt_tok.text)
                    or _is_numeric_text(rt_tok.text)
                ):
                    continue
                k = _shared_boundary_chars(lt_tok, rt_tok)
                if k == 0:
                    continue
                merged_poly = [lp[0], rp[1], rp[2], lp[3]] if len(lp) >= 4 and len(rp) >= 4 else lp
                merged = OcrToken(
                    text=_compact_text(lt_tok.text) + _compact_text(rt_tok.text)[k:],
                    confidence=min(lt_tok.confidence, rt_tok.confidence),
                    bbox=BoundingBox(
                        x1=min(a.bbox.x1, b.bbox.x1),
                        y1=min(a.bbox.y1, b.bbox.y1),
                        x2=max(a.bbox.x2, b.bbox.x2),
                        y2=max(a.bbox.y2, b.bbox.y2),
                    ),
                    page=a.page,
                )
                items[i] = (merged, merged_poly)
                del items[j]
                changed = True
                break
            if changed:
                break
    return [t for t, _ in items], [p for _, p in items]




def _random_page(rng: random.Random):
    tokens, polys = [], []
    for _ in range(rng.randint(0, 14)):
        text = "".join(rng.choice("가나다라마바사12") for _ in range(rng.randint(1, 5)))
        x1, y1 = rng.uniform(0, 60), rng.choice([0, 0, 3, 40]) + rng.uniform(0, 4)
        w, h = rng.uniform(8, 20) * len(text), rng.uniform(10, 18)
        tokens.append(OcrToken(text=text, confidence=round(rng.random(), 2), page=rng.choice([1, 1, 1, 2]),
                               bbox=BoundingBox(x1=x1, y1=y1, x2=x1 + w, y2=y1 + h)))
        polys.append([[x1, y1], [x1 + w, y1], [x1 + w, y1 + h], [x1, y1 + h]])
    return tokens, polys


def _tok(text, x1, y1, x2, y2, conf=0.95):
    return OcrToken(text=text, confidence=conf, bbox=BoundingBox(x1=x1, y1=y1, x2=x2, y2=y2))


def _merge(tokens):
    polys = [[[t.bbox.x1, t.bbox.y1], [t.bbox.x2, t.bbox.y1], [t.bbox.x2, t.bbox.y2], [t.bbox.x1, t.bbox.y2]] for t in tokens]
    out, out_polys = merge_overlapping_tokens(tokens, polys)
    assert len(out) == len(out_polys)
    return [t.text for t in out]


class TestMergeOverlappingTokens(unittest.TestCase):
    # --- duplicates of the same region (large glyphs detected twice) ---
    def test_same_region_detected_twice_is_deduped(self):
        self.assertEqual(_merge([_tok("합계", 20, 100, 120, 150), _tok("합계", 22, 102, 118, 149, 0.7)]), ["합계"])

    def test_fragment_inside_word_box_is_dropped(self):
        self.assertEqual(_merge([_tok("합계", 20, 100, 120, 150), _tok("계", 72, 101, 119, 149)]), ["합계"])

    def test_contained_digit_fragment_dropped_amount_kept(self):
        self.assertEqual(_merge([_tok("13,500", 200, 100, 330, 150), _tok("500", 270, 102, 330, 148)]), ["13,500"])

    # --- large glyph split across overlapping boxes ---
    def test_large_word_split_with_duplicated_boundary_char_is_stitched(self):
        # Big merchant name, ~50px per char; fragments overlap by one char width.
        self.assertEqual(_merge([_tok("상호", 20, 10, 120, 60), _tok("호명", 70, 10, 170, 60)]), ["상호명"])

    # --- guards: things that must NOT change ---
    def test_same_text_at_different_positions_is_kept(self):
        toks = [_tok("1,000", 200, 70, 260, 90), _tok("1,000", 200, 100, 260, 120)]
        self.assertEqual(_merge(toks), ["1,000", "1,000"])

    def test_adjacent_numeric_columns_never_fused(self):
        # qty "2" and amount "2,000" with touching/overlapping detector padding.
        toks = [_tok("2", 150, 70, 172, 90), _tok("2,000", 168, 70, 230, 90)]
        self.assertEqual(_merge(toks), ["2", "2,000"])

    def test_padding_overlap_does_not_collapse_repeated_letters(self):
        # Small dense text: "가가" + "가나" overlap by 2px only (detector padding), not a whole char.
        toks = [_tok("가가", 20, 70, 44, 82), _tok("가나", 42, 70, 66, 82)]
        self.assertEqual(_merge(toks), ["가가", "가나"])

    def test_overlapping_different_words_left_alone(self):
        toks = [_tok("아메리카노", 20, 70, 120, 90), _tok("라떼", 115, 70, 160, 90)]
        self.assertEqual(_merge(toks), ["아메리카노", "라떼"])

    def test_vertically_separate_lines_not_merged(self):
        # Tall merchant name above small text, boxes graze each other.
        toks = [_tok("상호", 20, 10, 120, 60), _tok("호명", 70, 58, 170, 72)]
        self.assertEqual(_merge(toks), ["상호", "호명"])

    def test_different_pages_never_merged(self):
        a, b = _tok("합계", 20, 100, 120, 150), _tok("합계", 20, 100, 120, 150)
        b.page = 2
        self.assertEqual(_merge([a, b]), ["합계", "합계"])

    # --- end to end: mixed large/small text receipt parses the same after merge ---
    def test_receipt_with_split_large_text_parses_cleanly(self):
        tokens = [
            _tok("테스", 20, 5, 120, 45), _tok("스트마트", 95, 5, 295, 45),  # big name, '스' duplicated
            _tok("2024-03-05 12:30", 20, 50, 200, 62),
            _tok("상품명 단가 수량 금액", 20, 70, 330, 82),
            _tok("생수", 20, 90, 60, 102), _tok("1,000", 150, 90, 190, 102), _tok("1", 210, 90, 218, 102), _tok("1,000", 280, 90, 330, 102),
            _tok("김밥", 20, 110, 60, 122), _tok("1,800", 150, 110, 190, 122), _tok("2", 210, 110, 218, 122), _tok("3,600", 280, 110, 330, 122),
            _tok("합계", 20, 140, 120, 180), _tok("계", 72, 141, 119, 179),  # big total label + duplicate fragment
            _tok("4,600", 200, 140, 330, 180),
        ]
        polys = [[[t.bbox.x1, t.bbox.y1], [t.bbox.x2, t.bbox.y1], [t.bbox.x2, t.bbox.y2], [t.bbox.x1, t.bbox.y2]] for t in tokens]
        merged, _ = merge_overlapping_tokens(tokens, polys)
        receipt = ReceiptParser().parse(group_tokens_into_lines(merged))
        self.assertEqual(receipt.merchant_name, "테스트마트")
        self.assertEqual(receipt.transaction_date[:10], "2024-03-05")
        self.assertEqual(receipt.total_amount, 4600)
        self.assertEqual([it.amount for it in receipt.items], [1000, 3600])
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)


class _FakeClient:
    def __init__(self, result):
        self.result = result

    def predict(self, image):
        return [self.result]


class TestBackendWiring(unittest.TestCase):
    def _run(self, flag):
        result = {"rec_texts": ["합계", "합계"], "rec_scores": [0.9, 0.8],
                  "rec_polys": [[[20, 100], [120, 100], [120, 150], [20, 150]], [[22, 102], [118, 102], [118, 149], [22, 149]]]}
        backend = PaddleOcrBackend(EngineConfig(merge_overlapping_boxes=flag))
        backend._ocr = _FakeClient(result)
        return [line.text for line in backend.recognize_pages([None])]

    def test_merge_on_by_default_and_switchable(self):
        self.assertEqual(self._run(True), ["합계"])
        self.assertEqual(self._run(False), ["합계 합계"])


if __name__ == "__main__":
    unittest.main()


class TestMergeMatchesRestartingReference(unittest.TestCase):
    def test_same_tokens_and_polygons_as_starting_over_after_every_edit(self):
        edited = 0
        for seed in range(3000):
            tokens, polys = _random_page(random.Random(seed))
            want = _restarting_merge(list(tokens), [list(p) for p in polys])
            got = merge_overlapping_tokens(list(tokens), [list(p) for p in polys])
            edited += len(want[0]) != len(tokens)
            self.assertEqual(got, want, f"seed {seed}")
        self.assertGreater(edited, 500)  # the pages really do get merged, so this compares something


class TestWordBoxDefault(unittest.TestCase):
    def test_word_boxes_are_off_by_default_but_still_a_field(self):
        # nothing reads them (tokens come from rec_texts / rec_polys), so computing them is wasted time
        self.assertIs(EngineConfig().return_word_box, False)
        self.assertIs(EngineConfig(return_word_box=True).return_word_box, True)
