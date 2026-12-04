import unittest

import numpy as np

from engine import EngineConfig
from engine.ocr_paddle import PaddleOcrBackend, _ink_segments, split_fused_columns
from engine.schemas import BoundingBox, OcrToken


def _page(blocks, width=400, height=60):
    """White page with black 'glyph' blocks [(x1, x2), ...] on one text row (y 20..40)."""
    img = np.full((height, width, 3), 255, dtype=np.uint8)
    for x1, x2 in blocks:
        img[20:40, x1:x2] = 0
    return img


def _tok(text, x1=10, x2=390, y1=15, y2=45):
    return OcrToken(text=text, confidence=0.9, bbox=BoundingBox(x1=x1, y1=y1, x2=x2, y2=y2))


def _poly(t):
    b = t.bbox
    return [[b.x1, b.y1], [b.x2, b.y1], [b.x2, b.y2], [b.x1, b.y2]]


# Ink columns: name | unit price | qty | amount, separated by 20px gaps (box height 30 -> min gap 9).
COLUMNS = [(20, 60), (80, 140), (160, 170), (190, 250)]


class TestInkSegments(unittest.TestCase):
    def test_finds_columns_separated_by_wide_gaps(self):
        self.assertEqual(_ink_segments(_page(COLUMNS)[15:45, 10:390], 9), [(s - 10, e - 10) for s, e in COLUMNS])

    def test_narrow_gaps_inside_a_word_do_not_split(self):
        # '1,000': glyphs 4px apart stay one segment.
        self.assertEqual(len(_ink_segments(_page([(20, 30), (34, 38), (42, 80)])[15:45], 9)), 1)

    def test_blank_or_low_contrast_crop_gives_nothing(self):
        self.assertEqual(_ink_segments(np.full((30, 100, 3), 200, dtype=np.uint8), 9), [])


class TestSplitFusedColumns(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.texts = iter(["생수", "1,000", "1", "1,000"])

    def _recognize(self, crop):
        self.calls.append(crop.shape[1])
        return next(self.texts), 0.8

    def test_fused_number_columns_are_split_and_re_recognized(self):
        tok = _tok("생수1,00011,000")
        out, polys = split_fused_columns(_page(COLUMNS), [tok], [_poly(tok)], self._recognize)
        self.assertEqual([t.text for t in out], ["생수", "1,000", "1", "1,000"])
        self.assertEqual(len(polys), 4)
        xs = [t.bbox.x1 for t in out]
        self.assertEqual(xs, sorted(xs))
        self.assertTrue(all(t.bbox.x2 <= u.bbox.x1 for t, u in zip(out, out[1:])), "pieces must not overlap")

    def test_line_whose_spaces_match_its_gaps_is_untouched(self):
        tok = _tok("생수 1,000 1 1,000")
        out, _ = split_fused_columns(_page(COLUMNS), [tok], [_poly(tok)], self._recognize)
        self.assertEqual(out, [tok])
        self.assertEqual(self.calls, [])

    def test_text_without_digits_is_untouched(self):
        tok = _tok("상품명단가수량금액")
        out, _ = split_fused_columns(_page(COLUMNS), [tok], [_poly(tok)], self._recognize)
        self.assertEqual(out, [tok])
        self.assertEqual(self.calls, [])

    def test_empty_piece_keeps_original_token(self):
        self.texts = iter(["생수", "", "1", "1,000"])
        tok = _tok("생수1,00011,000")
        out, polys = split_fused_columns(_page(COLUMNS), [tok], [_poly(tok)], self._recognize)
        self.assertEqual(out, [tok])
        self.assertEqual(polys, [_poly(tok)])


class _FakeClient:
    """Full page -> one fused line; any smaller crop -> next column text."""

    def __init__(self, page):
        self.page = page
        self.pieces = iter(["생수", "1,000", "1", "1,000"])

    def predict(self, image):
        if image.shape == self.page.shape:
            return [{"rec_texts": ["생수1,00011,000"], "rec_scores": [0.9], "rec_polys": [_poly(_tok(""))],
                     "doc_preprocessor_res": {"output_img": self.page}}]
        h, w = image.shape[:2]
        return [{"rec_texts": [next(self.pieces)], "rec_scores": [0.85], "rec_polys": [[[0, 0], [w, 0], [w, h], [0, h]]]}]


class TestBackendWiring(unittest.TestCase):
    def _run(self, flag):
        page = _page(COLUMNS)
        backend = PaddleOcrBackend(EngineConfig(split_fused_columns=flag))
        backend._ocr = _FakeClient(page)
        return [line.text for line in backend.recognize_pages([page])]

    def test_split_on_by_default_and_switchable(self):
        self.assertTrue(EngineConfig().split_fused_columns)
        self.assertEqual(self._run(True), ["생수 1,000 1 1,000"])
        self.assertEqual(self._run(False), ["생수1,00011,000"])


if __name__ == "__main__":
    unittest.main()
