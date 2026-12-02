import unittest

from engine.ocr_paddle import group_tokens_into_lines
from engine.parser import ReceiptParser
from engine.schemas import BoundingBox, OcrToken


def _tok(text: str, x1: float, y1: float, x2: float, y2: float, conf: float = 0.96) -> OcrToken:
    return OcrToken(
        text=text,
        confidence=conf,
        bbox=BoundingBox(x1=x1, y1=y1, x2=x2, y2=y2),
    )


class TestReceiptParser(unittest.TestCase):
    def test_group_tokens_and_parse_balanced_receipt(self) -> None:
        tokens = [
            _tok("스타벅스 강남점", 20, 10, 220, 34),
            _tok("사업자: 123-45-67890", 20, 42, 240, 62),
            _tok("2026-12-03 14:22:10", 20, 70, 220, 90),
            # Item 1 split across tokens on same Y band
            _tok("아메리카노(ICE)", 20, 120, 150, 142),
            _tok("2", 180, 121, 195, 141),
            _tok("4,500", 210, 120, 260, 142),
            _tok("9,000", 280, 121, 330, 142),
            # Item 2 single-line amount
            _tok("치즈케이크 6,500", 20, 155, 330, 177),
            _tok("공급가액 14,091", 20, 200, 330, 220),
            _tok("부가세 1,409", 20, 228, 330, 248),
            _tok("합계 15,500", 20, 260, 330, 285),
        ]

        lines = group_tokens_into_lines(tokens)
        self.assertEqual(len(lines), 8)

        receipt = ReceiptParser().parse(lines)
        self.assertEqual(receipt.merchant_name, "스타벅스 강남점")
        self.assertEqual(receipt.business_number, "123-45-67890")
        self.assertEqual(receipt.transaction_date, "2026-12-03 14:22:10")
        self.assertEqual(receipt.subtotal, 14091)
        self.assertEqual(receipt.tax, 1409)
        self.assertEqual(receipt.total_amount, 15500)
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].name, "아메리카노(ICE)")
        self.assertEqual(receipt.items[0].quantity, 2)
        self.assertEqual(receipt.items[0].unit_price, 4500)
        self.assertEqual(receipt.items[0].amount, 9000)
        self.assertEqual(receipt.items[1].amount, 6500)
        self.assertIsNotNone(receipt.validation)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertEqual(receipt.validation.diff_amount, 0)

    def test_detects_unbalanced_total_and_low_confidence(self) -> None:
        tokens = [
            _tok("동네마트", 20, 10, 120, 32),
            _tok("우유 2,800", 20, 60, 250, 82, conf=0.65),
            _tok("총액 3,800", 20, 100, 250, 122),
        ]
        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser(low_confidence_threshold=0.80).parse(lines)

        assert receipt.validation is not None
        self.assertFalse(receipt.validation.is_balanced)
        self.assertEqual(receipt.validation.diff_amount, 1000)
        self.assertTrue(receipt.validation.has_low_confidence)
        self.assertGreaterEqual(len(receipt.validation.warnings), 2)


if __name__ == "__main__":
    unittest.main()
