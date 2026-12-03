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
            # Item 1 split across tokens on same Y band (qty, unit, amount)
            _tok("상품명 수량 단가 금액", 20, 95, 330, 112),
            _tok("아메리카노(ICE)", 20, 120, 150, 142),
            _tok("2", 180, 121, 195, 141),
            _tok("4,500", 210, 120, 260, 142),
            _tok("9,000", 280, 121, 330, 142),
            # Item 2 single-line amount
            _tok("치즈케이크 6,500원", 20, 155, 330, 177),
            _tok("공급가액 14,091", 20, 200, 330, 220),
            _tok("부가세 1,409", 20, 228, 330, 248),
            _tok("합계 15,500", 20, 260, 330, 285),
        ]

        lines = group_tokens_into_lines(tokens)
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
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertEqual(receipt.validation.diff_amount, 0)

    def test_korean_spaced_labels_unit_first_and_two_line_items(self) -> None:
        tokens = [
            _tok("[신용카드 매출전표]", 120, 10, 300, 32),
            _tok("매장명: 투썸플레이스 역삼점", 20, 42, 260, 64),
            _tok("사업자번호: 201-81-21515", 20, 72, 260, 94),
            _tok("거래일시: 26/12/03(목) 15:10", 20, 102, 260, 124),
            _tok("상품명", 20, 140, 80, 162),
            _tok("단가", 180, 140, 220, 162),
            _tok("수량", 250, 140, 290, 162),
            _tok("금액", 310, 140, 350, 162),
            # Single-line item in unit_price, qty, amount order
            _tok("01. 아이스 아메리카노", 20, 175, 160, 197),
            _tok("4,500", 180, 175, 230, 197),
            _tok("2", 260, 175, 275, 197),
            _tok("9,000", 310, 175, 360, 197),
            # 2-line item: product name above, numbers below
            _tok("부드러운 생크림 카스텔라", 20, 210, 240, 232),
            _tok("4,500", 180, 240, 230, 262),
            _tok("1", 260, 240, 275, 262),
            _tok("4,500", 310, 240, 360, 262),
            # Spaced labels + "부가세 과세물품가액"
            _tok("부가세 과세물품가액", 20, 285, 210, 307),
            _tok("12,273", 300, 285, 360, 307),
            _tok("부 가 세", 20, 315, 120, 337),
            _tok("1,227", 310, 315, 360, 337),
            _tok("합 계", 20, 350, 100, 372),
            _tok("13,500원", 295, 350, 365, 372),
        ]

        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "투썸플레이스 역삼점")
        self.assertEqual(receipt.business_number, "201-81-21515")
        self.assertEqual(receipt.transaction_date, "26/12/03(목) 15:10")
        self.assertEqual(receipt.subtotal, 12273)
        self.assertEqual(receipt.tax, 1227)
        self.assertEqual(receipt.total_amount, 13500)
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].name, "아이스 아메리카노")
        self.assertEqual(receipt.items[0].unit_price, 4500)
        self.assertEqual(receipt.items[0].quantity, 2)
        self.assertEqual(receipt.items[0].amount, 9000)
        self.assertEqual(receipt.items[1].name, "부드러운 생크림 카스텔라")
        self.assertEqual(receipt.items[1].unit_price, 4500)
        self.assertEqual(receipt.items[1].quantity, 1)
        self.assertEqual(receipt.items[1].amount, 4500)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)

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

    def test_daiso_watermarked_receipt_format(self) -> None:
        tokens = [
            _tok('"국민가게,다이소"', 100, 10, 260, 30),
            _tok("(주)아성다이소_인천송도1호점", 40, 38, 300, 58),
            _tok("매장:인천광역시연수구컨벤시아대로 55", 40, 66, 360, 86),
            _tok("대표:김기호213-81-52063", 40, 94, 260, 114),
            _tok("[P0S 1043534] 2026.11.2817:11:37", 40, 140, 340, 160),
            _tok("카렉스 하이브리드발수와이퍼 5,000 1 5,000", 40, 180, 360, 200),
            _tok("[1065598]", 40, 204, 140, 222),
            _tok("마일드 형광펜 4색 1,000 1 1,000", 40, 230, 360, 250),
            _tok("[1064297]", 40, 254, 140, 272),
            _tok("관세 .합계 12,726", 40, 290, 360, 310),
            _tok("북재가세 1,274", 40, 318, 360, 338),
            _tok("판매 합계 14,000", 40, 346, 360, 366),
            _tok("증인번호 41272214(0) 승인금액 414,000", 40, 376, 360, 396),
        ]
        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "(주)아성다이소_인천송도1호점")
        self.assertEqual(receipt.business_number, "213-81-52063")
        self.assertEqual(receipt.transaction_date, "2026.11.28 17:11:37")
        self.assertEqual(receipt.subtotal, 12726)
        self.assertEqual(receipt.tax, 1274)
        self.assertEqual(receipt.total_amount, 14000)
        self.assertEqual(len(receipt.items), 2)


if __name__ == "__main__":
    unittest.main()
