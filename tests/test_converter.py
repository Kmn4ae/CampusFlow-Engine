from io import BytesIO
import unittest

from PIL import Image

from engine.converter import load_images


class TestConverter(unittest.TestCase):
    def test_load_pdf_bytes_without_poppler(self) -> None:
        buf = BytesIO()
        img = Image.new("RGB", (400, 600), color="white")
        img.save(buf, format="PDF")

        pages = load_images(buf.getvalue(), max_side=500, pdf_dpi=150)
        self.assertEqual(len(pages), 1)
        self.assertEqual(pages[0].ndim, 3)
        self.assertEqual(pages[0].shape[2], 3)
        self.assertLessEqual(max(pages[0].shape[0], pages[0].shape[1]), 500)

    def test_pdf_pixels_survive_closing_the_pdfium_bitmap(self) -> None:
        # the page image is built from the bitmap's buffer: closing the bitmap must come after the copy
        buf = BytesIO()
        Image.new("RGB", (200, 200), color=(250, 0, 0)).save(buf, format="PDF")
        page = load_images(buf.getvalue(), max_side=500, pdf_dpi=72, normalize_lighting=False)[0]
        b, g, r = (int(v) for v in page[page.shape[0] // 2, page.shape[1] // 2])  # BGR
        self.assertGreater(r, 200)
        self.assertLess(g, 60)
        self.assertLess(b, 60)


if __name__ == "__main__":
    unittest.main()
