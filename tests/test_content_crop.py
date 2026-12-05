import unittest

import cv2
import numpy as np

from engine.converter import _crop_to_text_content_bgr, _resize_bgr, load_images


def _receipt_photo(w, h, x0, y0, n_lines=25, line_gap=60, glyph=1.0):
    """White photo with a receipt-like text block whose top-left is (x0, y0)."""
    img = np.full((h, w, 3), 245, np.uint8)
    for i in range(n_lines):
        text = f"ITEM {i:02d}  1,{i:03d}  2  {i * 7:,}"
        cv2.putText(img, text, (x0, y0 + i * line_gap), cv2.FONT_HERSHEY_SIMPLEX, glyph, (20, 20, 20), 2)
    return img


def _ink_bbox(img):
    ys, xs = np.where(cv2.cvtColor(img, cv2.COLOR_BGR2GRAY) < 128)
    return xs.min(), ys.min(), xs.max(), ys.max()


class TestContentCrop(unittest.TestCase):
    def test_wide_margin_is_trimmed_and_all_text_kept(self):
        img = _receipt_photo(3000, 4000, 1100, 1200)
        out = _crop_to_text_content_bgr(img)
        self.assertLess(out.shape[0] * out.shape[1], 0.25 * img.shape[0] * img.shape[1])
        # every ink pixel of the original must still be inside the crop (nothing cut off)
        ink_before = int((cv2.cvtColor(img, cv2.COLOR_BGR2GRAY) < 128).sum())
        ink_after = int((cv2.cvtColor(out, cv2.COLOR_BGR2GRAY) < 128).sum())
        self.assertEqual(ink_before, ink_after)

    def test_no_margin_left_unchanged(self):
        (tw, _), _ = cv2.getTextSize("ITEM 00  1,000  2  0", cv2.FONT_HERSHEY_SIMPLEX, 1.0, 2)
        img = _receipt_photo(tw + 30, 1600, 10, 40, n_lines=26, line_gap=60)  # text fills the frame
        self.assertEqual(_crop_to_text_content_bgr(img).shape, img.shape)

    def test_blank_and_tiny_images_unchanged(self):
        blank = np.full((2000, 1500, 3), 240, np.uint8)
        self.assertEqual(_crop_to_text_content_bgr(blank).shape, blank.shape)
        tiny = np.full((150, 150, 3), 240, np.uint8)
        self.assertEqual(_crop_to_text_content_bgr(tiny).shape, tiny.shape)

    def test_dark_object_in_margin_is_not_treated_as_text(self):
        img = _receipt_photo(3000, 4000, 1100, 1200)
        cv2.rectangle(img, (100, 100), (600, 3800), (30, 30, 30), -1)  # phone/desk edge in margin
        out = _crop_to_text_content_bgr(img)
        self.assertLess(out.shape[1], 2000)  # object at x<600 excluded from the crop


class TestPixelBudgetResize(unittest.TestCase):
    def test_square_photo_behaves_like_old_long_side_cap(self):
        out = _resize_bgr(np.zeros((3000, 3000, 3), np.uint8), max_side=4000, max_pixels=1600 * 1600)
        self.assertEqual(out.shape[:2], (1600, 1600))

    def test_tall_receipt_keeps_more_width_than_long_side_cap(self):
        img = np.zeros((4000, 1000, 3), np.uint8)
        old = _resize_bgr(img, max_side=1600)
        new = _resize_bgr(img, max_side=4000, max_pixels=1600 * 1600)
        self.assertEqual(old.shape[:2], (1600, 400))
        self.assertEqual(new.shape[:2], (3200, 800))  # same pixel budget, 2x glyph size

    def test_long_side_ceiling_still_applies(self):
        out = _resize_bgr(np.zeros((9000, 300, 3), np.uint8), max_side=4000, max_pixels=1600 * 1600)
        self.assertEqual(out.shape[0], 4000)

    def test_never_upscales(self):
        img = np.zeros((500, 300, 3), np.uint8)
        self.assertEqual(_resize_bgr(img, max_side=4000, max_pixels=1600 * 1600).shape, img.shape)


class TestGlyphSizeEndToEnd(unittest.TestCase):
    def test_small_receipt_in_big_photo_gets_larger_glyphs(self):
        img = _receipt_photo(3000, 4000, 1100, 1200)
        ok, enc = cv2.imencode(".png", img)
        data = enc.tobytes()
        # previous pipeline: no text-margin crop (paper crop can't fire on a white background), long-side cap
        old = load_images(data, max_side=1600, auto_crop_receipt=False, normalize_lighting=False)[0]
        new = load_images(data, max_side=4000, max_pixels=1600 * 1600, normalize_lighting=False)[0]
        old_h = _ink_bbox(old)[3] - _ink_bbox(old)[1]
        new_h = _ink_bbox(new)[3] - _ink_bbox(new)[1]
        self.assertGreater(new_h, 2 * old_h)


if __name__ == "__main__":
    unittest.main()
