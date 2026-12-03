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
            _tok("샘플카페 강남점", 20, 10, 220, 34),
            _tok("사업자: 123-45-67890", 20, 42, 240, 62),
            _tok("2026-12-03 14:22:10", 20, 70, 220, 90),
            _tok("상품명 수량 단가 금액", 20, 95, 330, 112),
            _tok("아메리카노(ICE)", 20, 120, 150, 142),
            _tok("2", 180, 121, 195, 141),
            _tok("4,500", 210, 120, 260, 142),
            _tok("9,000", 280, 121, 330, 142),
            _tok("치즈케이크 6,500원", 20, 155, 330, 177),
            _tok("공급가액 14,091", 20, 200, 330, 220),
            _tok("부가세 1,409", 20, 228, 330, 248),
            _tok("합계 15,500", 20, 260, 330, 285),
        ]

        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "샘플카페 강남점")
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
            _tok("매장명: 샘플베이커리 역삼점", 20, 42, 260, 64),
            _tok("사업자번호: 111-22-33333", 20, 72, 260, 94),
            _tok("거래일시: 26/12/03(목) 15:10", 20, 102, 260, 124),
            _tok("체크카드 취소시 최대 7일 소요", 20, 126, 280, 142),
            _tok("상품명", 20, 150, 80, 172),
            _tok("단가", 180, 150, 220, 172),
            _tok("수량", 250, 150, 290, 172),
            _tok("금액", 310, 150, 350, 172),
            _tok("01. 아이스 라떼", 20, 185, 160, 207),
            _tok("4,500", 180, 185, 230, 207),
            _tok("2", 260, 185, 275, 207),
            _tok("9,000", 310, 185, 360, 207),
            _tok("생크림 카스텔라", 20, 220, 240, 242),
            _tok("4,500", 180, 250, 230, 272),
            _tok("1", 260, 250, 275, 272),
            _tok("4,500", 310, 250, 360, 272),
            _tok("부가세 과세물품가액", 20, 295, 210, 317),
            _tok("12,273", 300, 295, 360, 317),
            _tok("부 가 세", 20, 325, 120, 347),
            _tok("1,227", 310, 325, 360, 347),
            _tok("합 계", 20, 360, 100, 382),
            _tok("13,500원", 295, 360, 365, 382),
        ]

        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "샘플베이커리 역삼점")
        self.assertEqual(receipt.business_number, "111-22-33333")
        self.assertEqual(receipt.transaction_date, "26/12/03(목) 15:10")
        self.assertEqual(receipt.subtotal, 12273)
        self.assertEqual(receipt.tax, 1227)
        self.assertEqual(receipt.total_amount, 13500)
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].name, "아이스 라떼")
        self.assertEqual(receipt.items[0].unit_price, 4500)
        self.assertEqual(receipt.items[0].quantity, 2)
        self.assertEqual(receipt.items[0].amount, 9000)
        self.assertEqual(receipt.items[1].name, "생크림 카스텔라")
        self.assertEqual(receipt.items[1].unit_price, 4500)
        self.assertEqual(receipt.items[1].quantity, 1)
        self.assertEqual(receipt.items[1].amount, 4500)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)

    def test_four_column_discount_spaced_numbers_and_unicode_date(self) -> None:
        tokens = [
            _tok("샘플식당 본점", 40, 10, 200, 30),
            _tok("000-00-00000 TEL: 02-1234-5678", 40, 36, 340, 56),
            _tok("2026–12-03 21 :34 (목) POS:01", 40, 62, 340, 82),
            _tok("상품명 수량 할인 금액", 40, 90, 340, 110),
            _tok("메뉴A", 40, 120, 200, 140),
            _tok("4,500 ↓개 0 4,500", 40, 146, 340, 166),
            _tok("메뉴B", 40, 174, 150, 194),
            _tok("5,000 2개 0 10,000", 40, 200, 340, 220),
            _tok("부가세 과세 물품가액: 13, 182", 40, 240, 340, 260),
            _tok("부 가 세: 1,318", 40, 268, 340, 288),
            _tok("합 계= 14,500", 40, 296, 340, 316),
        ]
        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "샘플식당 본점")
        self.assertEqual(receipt.business_number, "000-00-00000")
        self.assertEqual(receipt.transaction_date, "2026-12-03 21:34")
        self.assertEqual(receipt.subtotal, 13182)
        self.assertEqual(receipt.tax, 1318)
        self.assertEqual(receipt.total_amount, 14500)
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].name, "메뉴A")
        self.assertEqual(receipt.items[0].quantity, 1)
        self.assertEqual(receipt.items[0].unit_price, 4500)
        self.assertEqual(receipt.items[0].amount, 4500)
        self.assertEqual(receipt.items[1].name, "메뉴B")
        self.assertEqual(receipt.items[1].quantity, 2)
        self.assertEqual(receipt.items[1].unit_price, 5000)
        self.assertEqual(receipt.items[1].amount, 10000)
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


if __name__ == "__main__":
    unittest.main()
