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


if __name__ == "__main__":
    unittest.main()
