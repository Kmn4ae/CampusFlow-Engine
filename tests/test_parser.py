import unittest

from engine.ocr_paddle import group_tokens_into_lines
from engine.parser import (
    ReceiptParser,
    _normalize_number_spacing,
    _parse_numeric_columns,
    _repair_confused_digits,
    _split_merged_rows,
    is_valid_korean_biz_number,
)
from engine.schemas import BoundingBox, LineItem, OcrLine, OcrToken, ReceiptData, compute_balance, refresh_balance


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
            _tok("2026–11-05 12 :34 (목) POS:01", 40, 62, 340, 82),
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
        self.assertEqual(receipt.transaction_date, "2026-11-05 12:34")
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

    def test_bracketed_merchant_label_and_confidence_ranked_totals(self) -> None:
        tokens = [
            _tok("영수증", 120, 10, 220, 30, conf=0.72),
            _tok("[매장명] 샘플스토어 가나다점", 20, 40, 300, 62, conf=0.97),
            _tok("[사업자] 220-81-62517", 20, 68, 240, 88, conf=0.97),
            _tok("2026-11-02 00:12:34", 20, 96, 240, 116, conf=0.98),
            _tok("상품명 단 가 수량 금 액", 20, 126, 340, 146, conf=0.99),
            _tok("(ice)아메리카노 6,000 1 6,000", 20, 156, 340, 176, conf=0.98),
            _tok("합 계 금 액 6,000", 20, 190, 340, 210, conf=0.95),
            _tok("부가세 과세물품가액 5,455", 20, 218, 340, 238, conf=0.99),
            _tok("부 가 세 545", 20, 246, 340, 266, conf=0.90),
            # Garbled low-confidence double-height total line must not override high-conf total
            _tok("받을금액 5 000", 20, 274, 340, 294, conf=0.65),
            _tok("** 신용승인정보(고객용) ***", 20, 304, 340, 324, conf=0.70),
        ]
        lines = group_tokens_into_lines(tokens)
        receipt = ReceiptParser().parse(lines)

        self.assertEqual(receipt.merchant_name, "샘플스토어 가나다점")
        self.assertEqual(receipt.business_number, "220-81-62517")
        self.assertEqual(receipt.transaction_date, "2026-11-02 00:12:34")
        self.assertEqual(receipt.subtotal, 5455)
        self.assertEqual(receipt.tax, 545)
        self.assertEqual(receipt.total_amount, 6000)
        self.assertEqual(len(receipt.items), 1)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertFalse(receipt.validation.has_low_confidence)
        self.assertEqual(receipt.validation.warnings, [])

    def test_trailing_barcode_two_line_item_and_missing_merchant_guard(self) -> None:
        # Case 1: trailing 13-digit barcode on item name line + spaced merchant label
        tokens = [
            _tok("매 장 명 : 샘플마트 중앙점", 20, 10, 260, 30),
            _tok("123-45-67890", 20, 36, 180, 56),
            _tok("2026-02-10 12:34(화)", 20, 62, 220, 82),
            _tok("상품명 수량 할인 금액", 20, 90, 340, 110),
            _tok("샘플라면(순한맛 8801000000001", 20, 120, 340, 140),
            _tok("800 2개 0 1,600", 20, 146, 340, 166),
            _tok("부가세 과세 물품가액: 1,455", 20, 180, 340, 200),
            _tok("부 가 세: 145", 20, 206, 340, 226),
            _tok("합 계: 1,600", 20, 232, 340, 252),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))
        self.assertEqual(receipt.merchant_name, "샘플마트 중앙점")
        self.assertEqual(len(receipt.items), 1)
        self.assertEqual(receipt.items[0].name, "샘플라면(순한맛")
        self.assertEqual(receipt.items[0].barcode, "8801000000001")
        self.assertEqual(receipt.items[0].quantity, 2)
        self.assertEqual(receipt.items[0].unit_price, 800)
        self.assertEqual(receipt.items[0].amount, 1600)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)

        # Case 2: receipt with no store name + OCR misread qty ('1' -> '7') repaired by amount/unit
        no_merchant_tokens = [
            _tok("[영수증]", 120, 10, 220, 30),
            _tok("서울 견본시구 샘플로 12", 20, 40, 260, 60),
            _tok("2026-02-12 12:34:56", 20, 68, 220, 88),
            _tok("상 품 명 단가 수량 금액", 20, 98, 340, 118),
            _tok("에스프레소 2,500 7 2,500", 20, 128, 340, 148),
            _tok("합계금액 2,500", 20, 160, 340, 180),
        ]
        receipt2 = ReceiptParser().parse(group_tokens_into_lines(no_merchant_tokens))
        self.assertEqual(receipt2.merchant_name, "")
        self.assertEqual(len(receipt2.items), 1)
        self.assertEqual(receipt2.items[0].quantity, 1)
        self.assertEqual(receipt2.items[0].unit_price, 2500)
        self.assertEqual(receipt2.total_amount, 2500)

    def test_compact_bizno_compact_date_and_mixed_tax_exempt_mart_receipt(self) -> None:
        tokens = [
            _tok("샘플마트 본점", 20, 10, 180, 30),
            _tok("사업자번호: 2020003452", 20, 36, 240, 56),
            _tok("교환/환불 구매점에서 가능(결제카드지참)", 20, 62, 340, 82),
            _tok("판매시간: 2025012312:34:56 (POS100)", 20, 88, 340, 108),
            _tok("상품명 단가 수량 금액", 20, 116, 340, 136),
            _tok("* * 유기농 채소 3,000 1 3,000", 20, 146, 340, 166),
            _tok("생필품A 7,000 1 7,000", 20, 174, 340, 194),
            _tok("총품목수량 2", 20, 206, 340, 226),
            _tok("(*)면세물품 3,000", 20, 232, 340, 252),
            _tok("과세물품 6,364", 20, 258, 340, 278),
            _tok("부 가 세 636", 20, 284, 340, 304),
            _tok("결제대상금액 10,000", 20, 310, 340, 330),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))

        self.assertEqual(receipt.merchant_name, "샘플마트 본점")
        self.assertEqual(receipt.business_number, "202-00-03452")
        self.assertEqual(receipt.transaction_date, "2025-01-23 12:34:56")
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].name, "유기농 채소")
        self.assertEqual(receipt.subtotal, 9364)
        self.assertEqual(receipt.tax, 636)
        self.assertEqual(receipt.total_amount, 10000)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)

    def test_reverse_two_line_barcode_items_and_korean_ampm_date(self) -> None:
        tokens = [
            _tok("샘플할인마트", 20, 10, 180, 30),
            _tok("사업자: 123-45-67890", 20, 36, 220, 56),
            _tok("포스 판 매", 20, 62, 160, 82),
            _tok("일시: 2026-12-23 오전 10:12:34", 20, 88, 320, 108),
            _tok("상품명 단가 수량 금액", 20, 116, 340, 136),
            # Reverse 2-line: barcode + numbers first, name on next line
            _tok("2019876543210 3,200 1 3,200", 20, 146, 340, 166),
            _tok("*버섯", 20, 170, 120, 190),
            # Reverse 2-line where curved paper merges prev name with next barcode+numbers
            _tok("8809876543210 10,200 1 10,200", 20, 196, 340, 216),
            _tok("2018765432109 소시지 1,500 1 1,500", 20, 220, 340, 240),
            _tok("*마늘", 20, 244, 120, 264),
            _tok("물품가액 4,700", 20, 276, 340, 296),
            _tok("과세물품가액 9,273", 20, 302, 340, 322),
            _tok("부가세 927", 20, 328, 340, 348),
            _tok("상품 합계: 14,900", 20, 354, 340, 374),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))

        self.assertEqual(receipt.merchant_name, "샘플할인마트")
        self.assertEqual(receipt.transaction_date, "2026-12-23 오전 10:12:34")
        self.assertEqual(len(receipt.items), 3)
        self.assertEqual((receipt.items[0].name, receipt.items[0].amount), ("버섯", 3200))
        self.assertEqual(receipt.items[0].barcode, "2019876543210")
        self.assertEqual((receipt.items[1].name, receipt.items[1].amount), ("소시지", 10200))
        self.assertEqual(receipt.items[1].barcode, "8809876543210")
        self.assertEqual((receipt.items[2].name, receipt.items[2].amount), ("마늘", 1500))
        self.assertEqual(receipt.subtotal, 13973)
        self.assertEqual(receipt.tax, 927)
        self.assertEqual(receipt.total_amount, 14900)
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertTrue(receipt.validation.tax_consistent)

    def test_biz_checksum_five_digit_year_repair_and_tax_consistency(self) -> None:
        # 220-81-62517 is a valid NTS checksum pattern; 123-45-67890 is invalid
        self.assertTrue(is_valid_korean_biz_number("220-81-62517"))
        self.assertFalse(is_valid_korean_biz_number("123-45-67890"))

        tokens = [
            _tok("샘플스토어", 20, 10, 160, 30),
            _tok("사업자번호: 220-81-62517", 20, 36, 260, 56),
            _tok("20326-10-15 12:34(목)", 20, 62, 260, 82),
            _tok("메뉴 단가 수량 금액", 20, 90, 340, 110),
            _tok("음료A 2,500 2 5,000", 20, 120, 340, 140),
            _tok("공급가액 4,545", 20, 155, 340, 175),
            _tok("부가세 455", 20, 182, 340, 202),
            _tok("합계 5,000", 20, 210, 340, 230),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))

        self.assertEqual(receipt.business_number, "220-81-62517")
        self.assertEqual(receipt.transaction_date, "2026-10-15 12:34")
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.business_number_valid)
        self.assertTrue(receipt.validation.tax_consistent)
        self.assertTrue(receipt.validation.is_balanced)
        self.assertEqual(receipt.validation.warnings, [])

    def test_statement_header_skip_and_bracketed_pos_code_preservation(self) -> None:
        tokens = [
            _tok("[ 중간계산서 ]", 20, 10, 220, 30),
            _tok("샘플식당", 20, 38, 160, 58),
            _tok("101-81-00016 TEL: 02)111-2222", 20, 66, 300, 86),
            _tok("메뉴 단가 수량 금액", 20, 96, 340, 116),
            _tok("샘플상품A 5,000 1 5,000", 20, 124, 340, 144),
            _tok("[2345678]", 20, 150, 140, 170),
            _tok("샘플상품B 2,000 2 4,000", 20, 178, 340, 198),
            _tok("[3456789]", 20, 204, 140, 224),
            _tok("합 계: 9,000", 20, 236, 340, 256),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))

        self.assertEqual(receipt.merchant_name, "샘플식당")
        self.assertEqual(receipt.business_number, "101-81-00016")
        self.assertEqual(len(receipt.items), 2)
        self.assertEqual(receipt.items[0].barcode, "2345678")
        self.assertEqual(receipt.items[1].barcode, "3456789")
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertTrue(receipt.validation.business_number_valid)

    def test_unlabeled_biz_phone_strip_footer_discount_digit_repair_and_timestamp_upgrade(self) -> None:
        tokens = [
            _tok("샘플편의점 강남점 0212345678", 20, 10, 320, 30),
            _tok("홍길동 1018100016", 20, 38, 280, 58),
            _tok("2025/12/31 직원", 20, 66, 260, 86),
            # Simulate thermal 0->9 and 0->8 OCR digit confusions (2,100->2,109, 3,300->3,380)
            _tok("스낵A 1 2,109", 20, 110, 340, 130),
            _tok("음료B 1 3,380", 20, 138, 340, 158),
            _tok("음료C 1 2,100", 20, 166, 340, 186),
            _tok("합계수량/금액 3 7,509", 20, 194, 340, 214),
            _tok("행사할인 -420", 20, 222, 340, 242),
            _tok("과세 매출 6,436", 20, 254, 340, 274),
            _tok("부가세 644", 20, 282, 340, 302),
            _tok("합 계 7,080", 20, 310, 340, 330),
            _tok("신용 카드 7,080", 20, 338, 340, 358),
            _tok("25/12/3112:34:56", 20, 366, 260, 386),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))

        self.assertEqual(receipt.merchant_name, "샘플편의점 강남점")
        self.assertEqual(receipt.business_number, "101-81-00016")
        self.assertEqual(receipt.transaction_date, "2025/12/31 12:34:56")
        self.assertEqual(receipt.total_amount, 7080)
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [
            ("스낵A", 2100),
            ("음료B", 3300),
            ("음료C", 2100),
            ("행사할인", -420),
        ])
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
        self.assertTrue(receipt.validation.tax_consistent)
        self.assertTrue(receipt.validation.business_number_valid)
        self.assertTrue(any("Auto-repaired OCR digit confusion" in w for w in receipt.validation.warnings))


    def test_digit_repair_uses_line_arithmetic_to_break_ties(self) -> None:
        # 3,600 misread as 3,000; "생수 1,000->1,600" would also fix the sum, but only
        # the 김밥 line has unit x qty != amount, so that one should be repaired.
        tokens = [
            _tok("테스트마트", 20, 10, 200, 30),
            _tok("상품명 단가 수량 금액", 20, 40, 330, 60),
            _tok("생수 1,000 1 1,000", 20, 70, 330, 90),
            _tok("참치김밥 1,800 2 3,000", 20, 100, 330, 120),
            _tok("합계 4,600", 20, 150, 330, 170),
            _tok("카드결제 4,600", 20, 180, 330, 200),
        ]
        receipt = ReceiptParser().parse(group_tokens_into_lines(tokens))
        self.assertEqual([it.amount for it in receipt.items], [1000, 3600])
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)
    def test_digit_repair_tie_break_skipped_on_discount_tables(self) -> None:
        # 김밥 1,800 x 2 = 3,600 but 3,000 may be the net-of-discount amount; with a discount
        # column the line arithmetic can't pick a side, so the ambiguous repair must be refused.
        items = [
            LineItem(name="생수", quantity=1, unit_price=1000, amount=1000),
            LineItem(name="참치김밥", quantity=2, unit_price=1800, amount=3000),
        ]
        self.assertIsNotNone(_repair_confused_digits(items, 4600))
        self.assertIsNone(_repair_confused_digits(items, 4600, has_discount=True))


class TestDigitRepairOrMissedLine(unittest.TestCase):
    """A line that was not read leaves the sum below the total, just as a digit read too low does."""

    COLUMNS = {"unit qty amount": "상품{n} {p:,} 1 {p:,}", "unit amount": "상품{n} {p:,} {p:,}",
               "qty amount": "상품{n} 1 {p:,}", "amount only": "상품{n} {p:,}"}

    def _parse(self, rows: list[str], total: int):
        texts = ["샘플마트 본점", "상품명 단가 수량 금액", *rows, f"합계 {total:,}", f"카드결제 {total:,}"]
        tokens = [_tok(t, 20, 10 + i * 30, 330, 34 + i * 30) for i, t in enumerate(texts)]
        return ReceiptParser().parse(group_tokens_into_lines(tokens))

    def _rows(self, columns: str, prices: list[int]) -> list[str]:
        return [columns.format(n=n, p=p) for n, p in zip("가나다라마바사아자차", prices)]

    def _assert_left_alone(self, receipt, amounts: list[int]) -> None:
        self.assertEqual([it.amount for it in receipt.items], amounts)
        assert receipt.validation is not None
        self.assertFalse(receipt.validation.is_balanced)
        self.assertTrue(any(w.startswith("Items sum (") for w in receipt.validation.warnings))
        self.assertFalse(any("Auto-repaired" in w for w in receipt.validation.warnings))

    def test_a_missed_line_is_not_made_up_from_two_other_lines(self) -> None:
        # was: 1,000 -> 1,900 and 1,100 -> 1,700 make up the 1,500 that was not read
        read = [p for p in range(1000, 2000, 100) if p != 1500]
        for name, columns in self.COLUMNS.items():
            with self.subTest(name):
                self._assert_left_alone(self._parse(self._rows(columns, read), 14500), read)

    def test_a_missed_line_is_not_made_up_from_one_other_line(self) -> None:
        # 1,000 + 2,500 of 4,400: a line of 900 was not read, or 1,900 was read as 1,000. Nothing on the lines tells
        for name, columns in self.COLUMNS.items():
            with self.subTest(name):
                self._assert_left_alone(self._parse(self._rows(columns, [1000, 2500]), 4400), [1000, 2500])

    def test_a_digit_read_too_low_is_repaired_when_the_line_proves_it(self) -> None:
        receipt = self._parse(["상품가 1,900 1 1,000", "상품나 2,500 1 2,500"], 4400)
        self.assertEqual([(it.unit_price, it.amount) for it in receipt.items], [(1900, 1900), (2500, 2500)])
        assert receipt.validation is not None
        self.assertTrue(receipt.validation.is_balanced)

    def test_a_line_that_disagrees_with_itself_is_not_edited_into_another_wrong_amount(self) -> None:
        # 1,000 -> 1,600 would fit the total, but the line says 1,900
        receipt = self._parse(["상품가 1,900 1 1,000", "상품나 2,500 1 2,500"], 4100)
        self._assert_left_alone(receipt, [1000, 2500])

    def test_a_digit_read_too_high_is_still_repaired(self) -> None:
        for name, row in {"unit qty amount": "상품가 1,000 1 1,900", "qty amount": "상품가 1 1,900",
                          "amount only": "상품가 1,900"}.items():
            with self.subTest(name):
                receipt = self._parse([row, "상품나 2,500"], 3500)
                self.assertEqual([it.amount for it in receipt.items], [1000, 2500])
                assert receipt.validation is not None
                self.assertTrue(receipt.validation.is_balanced)

    def test_a_line_whose_columns_agree_is_never_edited(self) -> None:
        # 1,900 + 2,500 of 3,500: a discount of 900 was not read. 1,900 -> 1,000 would fit the total
        for name in ("unit qty amount", "unit amount"):
            for comma in (",", ", "):  # OCR may split '1,900' into '1, 900'
                with self.subTest(name, comma=comma):
                    rows = [r.replace(",", comma) for r in self._rows(self.COLUMNS[name], [1900, 2500])]
                    self._assert_left_alone(self._parse(rows, 3500), [1900, 2500])
        with self.subTest("a number in the name"):
            self._assert_left_alone(self._parse(["건전지 4 1,900 1 1,900", "상품나 2,500 1 2,500"], 3500), [1900, 2500])


if __name__ == "__main__":
    unittest.main()


class TestReceiptFormatGate(unittest.TestCase):
    """Accept only slips with approval number, store name and business number."""

    def _parse(self, texts: list[str]):
        tokens = [_tok(t, 20, 10 + i * 30, 300, 34 + i * 30) for i, t in enumerate(texts)]
        return ReceiptParser().parse(group_tokens_into_lines(tokens))

    BASE = [
        "샘플카페 강남점",
        "사업자: 220-81-62517 대표: 홍길동",
        "2026-12-03 14:22:10",
        "아메리카노 4,500",
        "합계 4,500",
    ]

    def test_pass_when_all_required_fields_present(self) -> None:
        r = self._parse(self.BASE + ["승인번호: 30012345"])
        self.assertEqual(r.approval_number, "30012345")
        self.assertEqual(r.representative, "홍길동")
        self.assertEqual(r.validation.format_status, "pass")
        self.assertEqual(r.validation.format_reasons, [])

    def test_order_bill_without_approval_number_is_rejected(self) -> None:
        r = self._parse(self.BASE)
        self.assertEqual(r.validation.format_status, "reject")
        self.assertEqual(r.validation.format_message, "올바르지 않은 영수증 형식입니다.")
        self.assertIn("승인번호 없음", r.validation.format_reasons)

    def test_missing_representative_still_passes(self) -> None:
        texts = [t.replace(" 대표: 홍길동", "") for t in self.BASE] + ["승인번호 30012345"]
        r = self._parse(texts)
        self.assertEqual(r.representative, "")
        self.assertEqual(r.validation.format_status, "pass")

    def test_simple_receipt_is_rejected(self) -> None:
        r = self._parse(["간이영수증"] + self.BASE + ["승인번호 30012345"])
        self.assertEqual(r.validation.format_status, "reject")
        self.assertIn("간이영수증은 처리 대상이 아닙니다", r.validation.format_reasons)

    def test_bad_checksum_needs_review(self) -> None:
        texts = [t.replace("220-81-62517", "123-45-67890") for t in self.BASE] + ["승인번호 30012345"]
        r = self._parse(texts)
        self.assertEqual(r.validation.format_status, "review")
        self.assertEqual(r.validation.format_reasons, ["사업자등록번호 체크섬 불일치"])

    def test_poor_image_turns_missing_field_into_review(self) -> None:
        from engine.parser import classify_receipt_format

        r = self._parse(self.BASE)
        classify_receipt_format(r, image_quality_poor=True)
        self.assertEqual(r.validation.format_status, "review")

    def test_field_variants(self) -> None:
        r = self._parse(
            [
                "샘플마트",
                "대표전화 1588-0000",
                "대표자명 : 김철수 TEL 02-123-4567",
                "사업자번호 220-81-62517",
                "합계 1,000",
                "승인번호",
                "1234 5678",
            ]
        )
        self.assertEqual(r.representative, "김철수")
        self.assertEqual(r.approval_number, "12345678")
        self.assertEqual(r.validation.format_status, "pass")

    def test_bracketed_approval_label(self) -> None:
        r = self._parse(self.BASE + ["[승인번호] 30012345"])
        self.assertEqual(r.approval_number, "30012345")
        self.assertEqual(r.validation.format_status, "pass")

    def test_label_without_name_is_not_a_representative(self) -> None:
        for label in ("대표자명", "대표이사", "대표자 :"):
            texts = [t.replace("대표: 홍길동", label) for t in self.BASE] + ["승인번호 30012345"]
            r = self._parse(texts)
            self.assertEqual(r.representative, "", label)

    def test_bracketed_representative_label(self) -> None:
        texts = [t.replace("대표: 홍길동", "[대표자] 홍길동") for t in self.BASE] + ["승인번호 30012345"]
        r = self._parse(texts)
        self.assertEqual(r.representative, "홍길동")
        self.assertEqual(r.validation.format_status, "pass")

    def test_approval_number_stops_before_date(self) -> None:
        for line in ("승인번호 30012345 2026-12-03", "승인번호 30012345 2026.12.03 14:22", "승인번호 1234 5678 14:22"):
            r = self._parse(self.BASE + [line])
            self.assertIn(r.approval_number, ("30012345", "12345678"), line)

    def test_one_character_merchant_passes(self) -> None:
        texts = ["봄"] + self.BASE[1:] + ["승인번호 30012345"]
        r = self._parse(texts)
        self.assertEqual(r.merchant_name, "봄")
        self.assertEqual(r.validation.format_status, "pass")

    def _parse_tilted_header(self, *header: OcrToken):
        """header rows as a tilted photo gives them, above an ordinary receipt body."""
        rows = ["220-81-62517", "2026-12-03 14:22:10", "상품명 수량 금액", "커피 1 5,000", "합계 5,000", "승인번호 30012345"]
        body = [_tok(t, 20, 100 + i * 30, 300, 124 + i * 30) for i, t in enumerate(rows)]
        return ReceiptParser().parse(group_tokens_into_lines([*header, *body]))

    def test_a_speck_of_background_is_not_the_store_name(self) -> None:
        # The small detector reads background texture above the paper, and on a tilted photo the company's line and the
        # "매장:" line under it land on one row, in either order
        speck = _tok("X", 400, 5, 412, 17, conf=0.11)
        for company, branch in (("(주)샘플유통", "매장:중앙점"), ("주식회사 샘플유통", "매장 : 중앙점")):
            for left, right, noise in ((company, branch, [speck]), (branch, company, [speck]), (company, branch, []), (branch, company, [])):
                with self.subTest(left=left, noise=bool(noise)):
                    r = self._parse_tilted_header(*noise, _tok(left, 20, 50, 160, 72), _tok(right, 180, 56, 320, 78))
                    self.assertEqual(len(r.raw_lines), 7 + len(noise))  # 6 body rows: the two header rows became one
                    self.assertEqual(r.merchant_name, company)
                    assert r.validation is not None
                    self.assertEqual(r.validation.format_status, "pass")

    def test_only_a_doubtful_single_character_is_dropped(self) -> None:
        for noise in ("X", "X-"):
            self.assertEqual(self._parse_tilted_header(_tok(noise, 20, 5, 32, 17, conf=0.11)).merchant_name, "", noise)
        self.assertEqual(self._parse_tilted_header(_tok("봄", 20, 5, 60, 29, conf=0.6)).merchant_name, "봄")
        self.assertEqual(self._parse_tilted_header(_tok("봄날", 20, 5, 90, 29, conf=0.3)).merchant_name, "봄날")

    def test_a_store_label_without_a_company_is_still_no_name(self) -> None:
        for text in ("매장:중앙점", "매장 : 중앙점 (주)샘플유통"):  # one box: where the branch ends is unknown
            self.assertEqual(self._parse_tilted_header(_tok(text, 20, 50, 300, 72)).merchant_name, "", text)
        both = self._parse_tilted_header(_tok("매장:중앙점", 20, 50, 160, 72), _tok("1층 2호", 180, 56, 320, 78))
        self.assertEqual(both.merchant_name, "")

    def test_gui_recheck_keeps_poor_image_review(self) -> None:
        from dataclasses import replace

        from engine.parser import classify_receipt_format

        r = self._parse(self.BASE)
        r.validation.image_quality_poor = True
        edited = replace(r, validation=replace(r.validation))
        classify_receipt_format(edited, image_quality_poor=edited.validation.image_quality_poor)
        self.assertEqual(edited.validation.format_status, "review")

    def test_representative_names_that_look_like_label_suffixes(self) -> None:
        from types import SimpleNamespace

        from engine.parser import _extract_representative

        cases = {
            "대표자 성민": "성민",
            "대표자 성민수": "성민수",
            "대표 이사라": "이사라",
            "대표 이사 홍길동": "홍길동",
            "대표자 성명: 김철수": "김철수",
            "대표이사:": "",
            "대표 이사": "",
        }
        for text, expected in cases.items():
            self.assertEqual(_extract_representative([SimpleNamespace(text=text)]), expected, text)

    def test_hyphenated_approval_number(self) -> None:
        r = self._parse(self.BASE + ["승인번호 1234-56-78"])
        self.assertEqual(r.approval_number, "12345678")

    def test_date_is_not_an_approval_number(self) -> None:
        cases = {
            "승인번호 2026-12-03 14:22": "",
            "승인번호 1234-56-78": "12345678",
            "승인번호 30012345 2026-12-03": "30012345",
            "승인번호 30012345 26.12.03": "30012345",
        }
        for line, expected in cases.items():
            self.assertEqual(self._parse(self.BASE + [line]).approval_number, expected, line)
        self.assertEqual(self._parse(self.BASE + ["승인번호", "2026-12-03"]).approval_number, "")

    def test_approval_label_variants(self) -> None:
        from types import SimpleNamespace

        from engine.parser import _extract_approval_number

        cases = {
            ("승인번호=30012345",): "30012345",
            ("승인번호 #30012345",): "30012345",
            ("승인번호 :: 30012345",): "30012345",
            ("승인:30012345",): "30012345",
            ("승인 : 30012345",): "30012345",
            ("승인No: 30012345",): "30012345",
            ("승인NO. 30012345",): "30012345",
            ("카드승인번호 30012345",): "30012345",
            ("숭인번호 30012345",): "30012345",  # OCR misreads
            ("승인번효 30012345",): "30012345",
            ("승인번호(카드) 30012345",): "30012345",
            ("승인번호", "30012345 일시불"): "30012345",
            ("승인", "30012345"): "30012345",
            ("승인금액 59,200 승인번호 30012345",): "30012345",
            ("승인:", "30012345"): "30012345",
            ("승인번호 1234 - 5678",): "12345678",  # OCR-split around a lone hyphen
            # Real card receipts: 승 misread as 증/즘 / dropped, VAN prefix, bracketed suffix
            ("증인번호56781234(0) 승인금액14,000",): "56781234",
            ("증인번호 67892345",): "67892345",
            ("[ 인 번호] 78903456일시불",): "78903456",
            ("인번호:00781234",): "00781234",
            ("[즘인번호] KIS 89014567",): "89014567",
            ("승인번호 NICE 30012345",): "30012345",
            ("송인번호 67892345",): "67892345",
            ("승인번호 56781234(0)",): "56781234",
            # A misread label after another 승인 label on the same line is not swallowed by it
            ("승인금액 59,200 증인번호 67892345",): "67892345",
            ("승인금액 14,000 [ 인 번호] 78903456",): "78903456",
            ("승인일시 2026-11-06 송인번호 67892345",): "67892345",
            ("승인번호 30012345 00 개월",): "30012345",  # a trailing value with a unit
            ("승인번호 30012345 일시불",): "30012345",
            ("승인번호 30012345 14 : 22",): "30012345",  # a time OCR split apart
            # Where the number ends is unknown: left empty rather than stored truncated
            ("승인번호 300123 45",): "",
            ("승인번호 30012345 100000",): "",
            # Not approval numbers
            ("[개인번호] 12345678",): "",
            ("개인번호: 12345678",): "",
            ("승인번호 TID 12345678",): "",  # terminal ID, not a VAN prefix
            ("승인번호 POS 100000",): "",
            ("승인번호 XXXX 12345678",): "",
            ("승인금액 59,200 [개인번호] 12345678",): "",
            ("승인금액 59,200 보증인 12345678",): "",
            ("[법인번호] 1234567890",): "",
            ("[회원번호] 12345678",): "",
            ("[할인번호] 12345678",): "",
            ("대표자: 송인 1234567",): "",  # a name, not a misread label: 번호 is required for 증/송
            ("보증인 12345678",): "",
            ("증인 12345678",): "",
            ("승인번호 540912(******)",): "",  # masked card number in brackets
            ("승인번호 540912 -****** 3456",): "",  # mask attached to a hyphen
            ("승인번호", "5409-12**-****-3456"): "",  # masked card number
            ("승인번호", "540912 ****** 3456"): "",
            ("승인번호", "승인일시 20261106"): "",  # another labelled row
            ("승인번호 5409 1234 **** 3456",): "",
            ("승인번호", "BILL:000008 2026-12-05"): "",
            ("승인금액 59,200",): "",
            ("승인일시 20261106",): "",
            ("승인일시", "20261106"): "",
            ("승인번호", "59,200"): "",
        }
        for lines, expected in cases.items():
            got = _extract_approval_number([SimpleNamespace(text=t) for t in lines])
            self.assertEqual(got, expected, lines)

    def test_approval_number_comes_only_from_its_column(self) -> None:
        from engine.parser import _extract_approval_number
        from engine.schemas import OcrLine

        def row(y: float, *cells: tuple[str, float]) -> OcrLine:
            # cells: (text, x1); each character ~20px wide
            return OcrLine(tokens=[_tok(t, x, y, x + 20 * len(t), y + 24) for t, x in cells])

        cases = [
            # 카드종류 | 할부 | 승인번호 over 신한카드 | 일시불 | 30012345
            ([row(0, ("카드종류", 0), ("할부", 140), ("승인번호", 260)),
              row(30, ("신한카드", 0), ("일시불", 140), ("30012345", 250))], "30012345"),
            # 승인금액 | 승인번호 over 100000 | 30012345: the amount column is not the approval number
            ([row(0, ("승인금액", 0), ("승인번호", 200)),
              row(30, ("100000", 0), ("30012345", 190))], "30012345"),
            # Label row with a value only under another column
            ([row(0, ("할부", 0), ("승인번호", 200)),
              row(30, ("100000", 0), ("일시불", 200))], ""),
            ([row(0, ("승인번호", 0), ("일시불", 200)),
              row(30, ("30012345", 0))], "30012345"),
            # Merged OCR token: position inside the token still decides the column
            ([row(0, ("카드종류 할부 승인번호", 0)),
              row(30, ("신한카드 일시불 30012345", 0))], "30012345"),
            # No coordinates under the label: nothing is guessed
            ([row(0, ("승인금액", 0), ("승인번호", 200)),
              row(30, ("100000", 0))], ""),
            # Another field elsewhere on the value row does not discard the aligned number
            ([row(0, ("카드종류", 0), ("할부", 140), ("승인번호", 260)),
              row(30, ("신한카드", 0), ("일시불", 140), ("30012345", 250), ("승인금액", 450), ("100000", 560))],
             "30012345"),
            # Grouped numbers inside the column are joined
            ([row(0, ("승인번호", 0), ("할부", 260)),
              row(30, ("1234", 0), ("5678", 100), ("일시불", 260))], "12345678"),
            ([row(0, ("승인번호", 0), ("할부", 260)),
              row(30, ("1234-56-78", 0), ("일시불", 260))], "12345678"),
            # A prefix glued to the label ("카드승인번호") is part of the label, not another column
            ([row(0, ("카드승인번호", 0)), row(30, ("1234", 0), ("5678", 100))], "12345678"),
            # A number wider than its label is still read whole
            ([row(0, ("승인번호", 0), ("일시불", 200)),
              row(30, ("300123456789", 0))], "300123456789"),
            # Masked card number and date stay excluded inside the column
            ([row(0, ("승인번호", 0), ("할부", 300)),
              row(30, ("540912", 0), ("******", 130), ("일시불", 300))], ""),
            ([row(0, ("할부", 0), ("승인번호", 200)),
              row(30, ("일시불", 0), ("2026-11-06", 200))], ""),
            # A long date/time under 승인일시 spills into the approval column (left-aligned thermal print)
            ([row(0, ("승인일시", 0), ("승인번호", 252)),
              row(30, ("2026/11/06", 0), ("14:22:01", 132), ("30012345", 252))], "30012345"),
            ([row(0, ("승인일시", 0), ("승인번호", 252)),
              row(30, ("2026/11/06 14:22:01", 0), ("30012345", 252))], "30012345"),
            # Trailing values on the same line are never glued onto the number
            ([row(0, ("승인번호", 0), ("30012345", 200), ("12/03", 400), ("14:22", 520))], "30012345"),
            ([row(0, ("승인번호", 0), ("30012345", 200), ("59,200원", 400))], "30012345"),
            ([row(0, ("승인번호", 0), ("30012345", 200), ("00", 400), ("개월", 460))], "30012345"),
            # Other mask characters and phone numbers
            ([row(0, ("승인", 0), ("5409-12##-####-3456", 100))], ""),
            ([row(0, ("승인번호", 0), ("5409-12XX-XXXX-3456", 200))], ""),
            ([row(0, ("승인:", 0)), row(30, ("02-1234-5678", 0))], ""),
            # A lone hyphen between the visible digits and the mask still marks a card number
            ([row(0, ("승인번호", 0), ("할부", 200)),
              row(30, ("540912", 0), ("-", 150), ("******", 170), ("3456", 320))], ""),
            # Only the row right below the header counts, not one far down the receipt
            ([row(0, ("승인번호", 0), ("할부", 200)), row(900, ("30012345", 0))], ""),
            ([row(0, ("승인번호", 0)), row(900, ("30012345", 0))], ""),
        ]
        for lines, expected in cases:
            self.assertEqual(_extract_approval_number(lines), expected, [ln.text for ln in lines])

        # A value row on the next page is not under this header
        header = row(0, ("승인번호", 0))
        other_page = OcrLine(tokens=[_tok("30012345", 0, 30, 160, 54)], page=2)
        self.assertEqual(_extract_approval_number([header, other_page]), "")

    def test_same_line_subtotal_tax_and_fuzzy_footer_stop(self) -> None:
        r = self._parse(
            [
                "상호:샘플카페25",
                "220-81-62517",
                "상품 단 가 수량 금 액",
                "01아메리카노",
                "6,000 2 10,990",
                "판매글액 12,000",
                "할긴금액 1,010",
                "받물금액 10,990",
                "과세금액 9,991 면세금액(*) 0",
                "공급가액 9,991 부 가 세 999",
                "받은금액 10,990",
                "승인번호: 90125678",
            ]
        )
        self.assertEqual(len(r.items), 1)
        self.assertEqual((r.items[0].name, r.items[0].amount), ("01아메리카노", 10990))
        self.assertEqual((r.subtotal, r.tax, r.total_amount), (9991, 999, 10990))
        self.assertEqual(r.discount_amount, 1010)
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)
        self.assertTrue(r.validation.tax_consistent)

    def test_exempt_marker_in_item_name_and_combined_subtotal(self) -> None:
        r = self._parse(
            [
                "샘플푸드마켓",
                "220-81-62517",
                "상품명 수량 금액",
                "*샘플꽃농원(면세) 1 100,000",
                "소 계 100,000",
                "면세물품가액 100,000",
                "합계 100,000",
                "승인번호 61237890",
            ]
        )
        self.assertEqual([(it.name, it.amount) for it in r.items], [("샘플꽃농원(면세)", 100000)])
        self.assertEqual((r.subtotal, r.total_amount), (100000, 100000))
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

    def test_inline_discount_net_price_and_trailing_tax_flag_and_address_guard(self) -> None:
        # 1. Inline discount + resulting net price (135,000 - 40,500 = 94,500)
        r1 = self._parse(
            [
                "샘플패션 강남점",
                "서울 샘플구 가나산로 345",
                "220-81-62517",
                "니트 135,000",
                "할인30% 30% -40,500 94,500",
                "쇼핑백 100",
                "합계 94,600",
                "승인번호 72348901",
            ]
        )
        self.assertEqual([(it.name, it.amount) for it in r1.items], [("니트", 135000), ("할인30% 30%", -40500), ("쇼핑백", 100)])
        assert r1.validation is not None
        self.assertTrue(r1.validation.is_balanced)

        # 2. Trailing standalone 'T' taxable marker + agricultural item name (not an address)
        r2 = self._parse(
            [
                "샘플리테일",
                "서울특별시 샘플구 견본로 123 456",
                "220-81-62517",
                "상품명 수량 금액",
                "가디건",
                "2009876543210 1 59,900 T",
                "* 강원산 밤꿀(중량 1,000 1 1,000",
                "Shopping bag 100 T",
                "합계 61,000",
                "승인번호 30012345",
            ]
        )
        self.assertEqual(len(r2.items), 3)
        self.assertEqual([it.amount for it in r2.items], [59900, 1000, 100])
        assert r2.validation is not None
        self.assertTrue(r2.validation.is_balanced)

    def test_merchant_extraction_skips_credit_sale_timestamp_and_strips_tid(self) -> None:
        r = self._parse(
            [
                "신고안내(포상금 10만원 지급)",
                "여신금융협회 02-1999-0500",
                "신용매출 12:34:56(L)",
                "샘플의원 TID:***7654321",
                "220-81-62517",
                "합계 17,300",
                "승인No: 83459012",
            ]
        )
        self.assertEqual(r.merchant_name, "샘플의원")
        assert r.validation is not None
        self.assertEqual(r.validation.format_status, "pass")

        # Empty item list with a garbled 0 total must never be marked balanced
        zero_empty = self._parse(
            [
                "샘플의원",
                "220-81-62517",
                "합계: 0원",
                "승인No: 83459012",
            ]
        )
        assert zero_empty.validation is not None
        self.assertFalse(zero_empty.validation.is_balanced)

    def test_round2_counterexamples_keep_items_and_subtotals(self) -> None:
        H = ["샘플마트", "220-81-62517"]
        tail = ["승인번호 30012345"]
        # Item names that only look like addresses must stay items
        for item, amount in (
            ("롯데 빼빼로 1,800 1 1,800", 1800),
            ("코카콜라제로 1 2,000", 2000),
            ("고구마라면 1 1,500", 1500),
            ("경기도 쌀 10kg 1 32,000", 32000),
        ):
            r = self._parse(H + [item, f"합계 {amount:,}"] + tail)
            self.assertEqual([it.amount for it in r.items], [amount], item)
            assert r.validation is not None
            self.assertTrue(r.validation.is_balanced, item)

        # A card-sale label carrying the total is a total, not an item
        r = self._parse(H + ["아메리카노 5,000", "카드매출 합계 5,000"] + tail)
        self.assertEqual(([it.name for it in r.items], r.total_amount), (["아메리카노"], 5000))

        # A lone summary label ("할인금액") is not the item table header and must not wipe items
        r = self._parse(H + ["사과 1,000", "할인금액", "0", "합계 1,000"] + tail)
        self.assertEqual([it.name for it in r.items], ["사과"])

        # 물품가액 inside 면세물품가액 is not the taxable subtotal
        r = self._parse(
            H + ["상품명 수량 금액", "과자 1 7,000", "면세물품가액 0 공급가액 6,364", "부가세 636", "합계 7,000"] + tail
        )
        self.assertEqual((r.subtotal, r.tax), (6364, 636))

        # A VAT rate after the label is not the VAT amount
        r = self._parse(H + ["상품명 수량 금액", "커피 1 11,000", "공급가액 10,000 부가세 10% 1,000", "합계 11,000"] + tail)
        self.assertEqual((r.subtotal, r.tax), (10000, 1000))

    def test_discount_amount_extraction_variants_and_guards(self) -> None:
        H = ["샘플카페", "220-81-62517"]
        tail = ["승인번호 30012345"]

        # 1. Bracketed summary discount after total (e.g. partnership discount)
        r1 = self._parse(H + ["상품명 수량 할인 금액", "음료 1 0 12,000", "합계 12,000", "01.제휴할인: 1,200", "[할인금액]1,200원"] + tail)
        self.assertEqual(r1.discount_amount, 1200)

        # 2. Explicit zero summary discount ("총할 인액: 0")
        r2 = self._parse(H + ["상품명 수량 금액", "과자 1 5,000", "합계 5,000", "총할 인액: 0"] + tail)
        self.assertEqual(r2.discount_amount, 0)

        # 3. Fallback sum of negative discount items when no summary discount line exists
        r3 = self._parse(H + ["니트 135,000", "할인30% 30% -40,500 94,500", "바지 105,000", "할인40% 40% -42,000 63,000", "합계 157,500"] + tail)
        self.assertEqual(r3.discount_amount, 82500)

        # 4. Next-line discount amount ("할인금액" / "1,000")
        r4 = self._parse(H + ["사과 2,000", "할인금액", "1,000", "합계 2,000"] + tail)
        self.assertEqual(r4.discount_amount, 1000)

        # 5. No discount / policy text only -> None (never grab numbers from policy lines or totals before label)
        r5 = self._parse(H + ["상품명 수량 할인 금액", "커피 1 0 4,500", "합계 4,500 할인금액", "할인가/쿠폰재적용불가 7일이내"] + tail)
        self.assertEqual(r5.total_amount, 4500)
        self.assertIsNone(r5.discount_amount)

    def test_later_page_header_and_tid_like_merchant_word(self) -> None:
        from engine.schemas import OcrLine

        def lines_on(page: int, texts: list[str]) -> list[OcrLine]:
            return [OcrLine(tokens=[_tok(t, 20, 10 + i * 30, 300, 34 + i * 30)], page=page) for i, t in enumerate(texts)]

        # A page-2 table header keeps the item already read on page 1
        lines = lines_on(1, ["샘플마트", "220-81-62517", "사과 1,000"]) + lines_on(
            2, ["상품명 수량 금액", "배 1 2,000", "합계 3,000", "승인번호 30012345"]
        )
        r = ReceiptParser().parse(lines)
        self.assertEqual([(it.name, it.amount) for it in r.items], [("사과", 1000), ("배", 2000)])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

        # "TID" only counts as a terminal-ID label when a separator follows it
        r = self._parse(["카페 TIDY", "220-81-62517", "아메리카노 4,500", "합계 4,500"])
        self.assertEqual(r.merchant_name, "카페 TIDY")
        r = self._parse(["샘플의원 TID 7654321", "220-81-62517", "아메리카노 4,500", "합계 4,500"])
        self.assertEqual(r.merchant_name, "샘플의원")

    def test_discount_amount_counterexamples(self) -> None:
        H = ["샘플마트", "220-81-62517", "상품명 수량 금액"]
        tail = ["승인번호 30012345"]

        def disc(lines: list[str]):
            r = self._parse(H + lines + tail)
            return r.total_amount, r.discount_amount

        # 할인합계 / 할인총액 contain 합계 / 총액 but are discounts, never the total
        self.assertEqual(disc(["사과 1 10,000", "할인합계 1,000", "합계 9,000"]), (9000, 1000))
        self.assertEqual(disc(["사과 1 10,000", "할인총액 1,000", "합계 9,000"]), (9000, 1000))
        # Same-priority summaries pick the larger one whatever the line order
        self.assertEqual(disc(["사과 1 10,000", "할인금액 500", "총할인금액 1,500", "합계 8,500"])[1], 1500)
        self.assertEqual(disc(["사과 1 10,000", "총할인금액 1,500", "할인금액 500", "합계 8,500"])[1], 1500)
        # Named entries under 할인내역 are details; the negative discount item gives the total
        self.assertEqual(
            disc(["상품 1 12,000", "할인 -2,000", "합계 10,000", "할인내역", "제휴할인 1,200", "쿠폰할인 800"])[1], 2000
        )
        # ...but a summary label under 할인내역 still counts
        self.assertEqual(disc(["상품 1 12,000", "합계 10,800", "할인내역", "제휴할인 1,200", "[할인금액]1,200원"])[1], 1200)
        # A return is not a discount; thermal misreads of 할인 (말인/할긴) still are
        self.assertIsNone(disc(["사과 1 10,000", "반품 배 1 -3,000", "합계 7,000"])[1])
        self.assertEqual(disc(["사과 1 10,000", "판족/밥말인 -420", "합계 9,580"])[1], 420)

        # A header split over two lines ("할인 금액" under "상품명 단가 수량") still sets the discount column
        r = self._parse(["샘플마트", "220-81-62517", "상품명 단가 수량", "할인 금액", "커피 5,000 1 500 4,500", "합계 4,500"] + tail)
        self.assertEqual([(it.name, it.amount) for it in r.items], [("커피", 4500)])

        # Same-line total + discount label extracts both without losing the total
        self.assertEqual(disc(["사과 1 5,000", "합계 4,500 할인금액 500"]), (4500, 500))

        # Interleaved negative discount line between items must not truncate later items
        r_mid = self._parse(H + ["사과 1 5,000", "할인액 -500", "배 1 3,000", "합계 7,500"] + tail)
        self.assertEqual([(it.name, it.amount) for it in r_mid.items], [("사과", 5000), ("배", 3000), ("할인액", -500)])
        self.assertEqual((r_mid.total_amount, r_mid.discount_amount), (7500, 500))
        assert r_mid.validation is not None
        self.assertTrue(r_mid.validation.is_balanced)

        # Negative discount summary after an already-net item must not double-deduct
        r_net = self._parse(
            ["샘플카페", "220-81-62517", "상품명 단가 수량 할인 금액", "커피 5,000 1 500 4,500", "할인금액 -500", "합계 4,500"] + tail
        )
        self.assertEqual([(it.name, it.amount) for it in r_net.items], [("커피", 4500)])
        self.assertEqual((r_net.total_amount, r_net.discount_amount), (4500, 500))
        assert r_net.validation is not None
        self.assertTrue(r_net.validation.is_balanced)

        # Attached/small negative discount lines still populate discount_amount without dropping items
        r_small = self._parse(H + ["커피 1 4,500", "[할인금액]-500원", "합계 4,500"] + tail)
        self.assertEqual((r_small.total_amount, r_small.discount_amount), (4500, 500))
        r_tiny = self._parse(H + ["커피 1 4,500", "할인액 -50", "합계 4,500"] + tail)
        self.assertEqual((r_tiny.total_amount, r_tiny.discount_amount), (4500, 50))

    def test_inline_discount_net_price_for_coupon_and_ocr_misread(self) -> None:
        H = ["샘플패션", "220-81-62517"]
        tail = ["승인번호 30012345"]
        # Same shape as "할인30% -40,500 94,500": the discount name list is the one used for the discount amount
        for label in ("할인30%", "쿠폰", "할긴30%"):
            r = self._parse(H + ["니트 135,000", f"{label} -40,500 94,500", "합계 94,500"] + tail)
            self.assertEqual([it.amount for it in r.items], [135000, -40500], label)
            self.assertEqual(r.discount_amount, 40500, label)
            assert r.validation is not None
            self.assertTrue(r.validation.is_balanced, label)

    def test_balance_check_is_one_rule(self) -> None:
        H = ["샘플카페", "220-81-62517", "2026-12-03 14:22:10"]
        tail = ["승인번호 30012345"]
        # Only a subtotal printed: it stands in for the total, in the parser and on a DB re-save alike
        r = self._parse(H + ["아메리카노 10,000", "소계 10,000"] + tail)
        assert r.validation is not None
        self.assertEqual((r.total_amount, r.validation.expected_total, r.validation.is_balanced), (None, 10000, True))
        self.assertEqual(compute_balance(r), (10000, 10000, 0, True, None))

        # An edit after OCR: the stored sums are refreshed, not kept from the OCR run
        r = self._parse(H + ["아메리카노 4,500", "합계 5,000"] + tail)
        assert r.validation is not None
        self.assertFalse(r.validation.is_balanced)
        r.items = [LineItem(name="아메리카노", quantity=1, unit_price=5000, amount=5000)]
        refresh_balance(r)
        self.assertEqual((r.validation.items_sum, r.validation.diff_amount, r.validation.is_balanced), (5000, 0, True))
        self.assertFalse(any(w.startswith("Items sum (") for w in r.validation.warnings))
        # ...and a new mismatch is reported again
        r.items[0].amount = 4000
        refresh_balance(r)
        self.assertEqual((r.validation.diff_amount, r.validation.is_balanced), (1000, False))
        self.assertEqual(sum(w.startswith("Items sum (") for w in r.validation.warnings), 1)

    def test_interleaved_negative_discounts_total_and_priority(self) -> None:
        H = ["샘플마트", "220-81-62517", "상품명 수량 금액"]
        tail = ["승인번호 30012345"]

        # Several negative discount lines between items add up (500 + 300), not just the largest one
        r = self._parse(H + ["사과 1 5,000", "할인액 -500", "배 1 3,000", "할인액 -300", "합계 7,200"] + tail)
        self.assertEqual((r.total_amount, r.discount_amount), (7200, 800))
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

        # The paid total equals items minus the deferred discount, whatever the line order
        for totals in (["상품합계 8,000", "결제금액 7,500"], ["결제금액 7,500", "상품합계 8,000"]):
            r = self._parse(H + ["사과 1 5,000", "할인액 -500", "배 1 3,000"] + totals + tail)
            self.assertEqual((r.total_amount, r.discount_amount), (7500, 500), totals)
            assert r.validation is not None
            self.assertTrue(r.validation.is_balanced, totals)

        # An explicit 총할인금액 0 is not overridden by a lower-priority 제휴할인 500
        r = self._parse(H + ["사과 1 5,000", "합계 5,000", "총할인금액 0", "제휴할인 500"] + tail)
        self.assertEqual(r.discount_amount, 0)

    def test_loyalty_point_lines_do_not_hijack_total(self) -> None:
        H = ["샘플서점", "220-81-62517", "2026-11-08 15:20:00", "상품명 수량 금액"]
        tail = ["승인번호 30012345"]

        # Point summary line containing "합계" must not override the real payment total;
        # "신용카드 28,000" must work as a secondary total, and footer "수 량 1" must stop item parsing
        r = self._parse(
            H
            + [
                "전공서적 1 28,000",
                "수 량 1",
                "총정할합결 계 액 28,000",
                "부가세 과세합계금액 28,000",
                "부 가 세 2,545",
                "신 용 카 드 28.000",
                "합계통합포인트 280",
                "마일리지합계 500",
            ]
            + tail
        )
        self.assertEqual(r.total_amount, 28000)
        self.assertEqual([it.amount for it in r.items], [28000])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

        # "적립대상결제금액" is a payment total (not points) and must still work
        r_elig = self._parse(H + ["전공서적 1 12,000", "적립대상결제금액 12,000", "포인트적립 120"] + tail)
        self.assertEqual(r_elig.total_amount, 12000)

    def test_misread_total_vat_protection_and_five_digit_year(self) -> None:
        # "총합제" (OCR misread of "총합계") still populates total_amount
        r_mis = self._parse(["샘플상점", "220-81-62517", "판매금액 143,273 원", "부가세 14,327 원", "총합제 157,600 원", "승인번호 72348901"])
        self.assertEqual(r_mis.total_amount, 157600)

        # Post-policy VAT-inclusive summary ("과세물품가먹 3,120") must not overwrite VAT-consistent subtotal (2,836)
        r_vat = self._parse(
            [
                "샘플잡화",
                "220-81-62517",
                "21025-11-02 12:34:56",
                "물티슈 3,900 1 3,900",
                "할인액 -780",
                "과세클품가액 2,836",
                "부가세 284",
                "교환/환불은 구매 후 7일 이내에 가능합니다.",
                "과세물품가먹 3,120",
                "승인번호 30012345",
            ]
        )
        self.assertEqual(r_vat.transaction_date, "2025-11-02 12:34:56")
        self.assertEqual((r_vat.subtotal, r_vat.tax, r_vat.total_amount), (2836, 284, 3120))
        assert r_vat.validation is not None
        self.assertTrue(r_vat.validation.is_balanced)

    def test_thermal_clipped_approval_numbers_and_guards(self) -> None:
        base = ["샘플상점", "220-81-62517", "2026-12-06 10:00:00", "커피 1 5,000", "합계 5,000"]
        cases = [
            (["승민 번호:0045 6789"], "00456789"),
            (["인번:94560123"], "94560123"),
            (["인 [kicc] 00892345"], "00892345"),
            (["0 드 호 KOVAN 65671234 235,000"], "65671234"),
            (["인시:2026-11-04 00:23:45 번:08151230"], "08151230"),
            (["개월: 번호: [일시불]", "[356789012"], "356789012"),
        ]
        for tail, expected in cases:
            with self.subTest(tail=tail):
                r = self._parse(base + tail)
                self.assertEqual(r.approval_number, expected)
                assert r.validation is not None
                self.assertEqual(r.validation.format_status, "pass")

        # Anti-false-positive guards: names, member/order/phone/masked-card numbers never become approval numbers
        negatives = [
            ["대표자 김승민 12345678"],
            ["개인번: 12345678"],
            ["회원번호: 12345678"],
            ["주문번호: 12345678"],
            ["인 [kicc] 02-1234-5678"],
            ["인 [kicc] 540912******"],
        ]
        for tail in negatives:
            with self.subTest(neg=tail):
                r = self._parse(base + tail)
                self.assertEqual(r.approval_number, "")

    def test_merchant_name_cleanup_and_fallbacks(self) -> None:
        tail = ["220-81-62517", "커피 1 5,000", "합계 5,000", "승인번호 30012345"]

        # Trailing T.phone stripped from store name
        self.assertEqual(
            self._parse(["(주)샘플유통 중앙점 T.02-1500-5678"] + tail).merchant_name,
            "(주)샘플유통 중앙점",
        )
        # Pickup / buzzer noise lines skipped
        self.assertEqual(
            self._parse(["픽업번호 :4", "[진동별 번호 :3] 상호", "샘플카페 역삼점"] + tail).merchant_name,
            "샘플카페 역삼점",
        )
        # Store name before trailing "사업자" label preserved
        self.assertEqual(
            self._parse(["샘플마트 사업자"] + tail).merchant_name,
            "샘플마트",
        )
        # Delivery receipt with "주문매장:" below the item table
        r_deliv = self._parse(
            ["1A23BC", "[수저포크X]", "메뉴 수량 금액", "분식세트 1 14,000", "결제금액 14,000", "주문매장:샘플분식강남점"]
        )
        self.assertEqual(r_deliv.merchant_name, "샘플분식강남점")
        # Single-line compact header combining brand, biz_no, CEO, store name, and phone
        r_single = self._parse(
            [
                "samplemart 220-81-62517 홍길동 샘플마트 중앙점 (043)123-4567",
                "충북 청주시 중앙대로 100",
                "교환/환불 불가",
                "상품명 수량 금액",
                "생수 1 1,000",
                "합계 1,000",
            ]
        )
        self.assertEqual(r_single.merchant_name, "샘플마트 중앙점")
        # Receipt with genuinely no merchant name stays empty
        r_none = self._parse(
            [
                "[영수증]",
                "서울특별시 중구 세종대로 100",
                "02-1234-5678",
                "2026-12-06 10:00:00",
                "상품명 수량 금액",
                "커피 1 5,000",
                "합계 5,000",
            ]
        )
        self.assertEqual(r_none.merchant_name, "")

    def test_mobile_card_and_clipped_approval_fallbacks(self) -> None:
        base = ["샘플상점", "220-81-62517", "2026-12-06 10:00:00", "커피 1 5,000", "합계 5,000"]
        cases = [
            (["링 모바일카드 123456789 95000000****11112222 일시를"], "123456789"),
            (["백 모바일카드95000000****333* 234567891 일시불"], "234567891"),
            (["000 이급 ↓ 인번호:00112233 119,900"], "00112233"),
            (["카드결제 5,000", "승인일자:2026-12-06", "번호:00445566"], "00445566"),
        ]
        for tail, expected in cases:
            with self.subTest(tail=tail):
                r = self._parse(base + tail)
                self.assertEqual(r.approval_number, expected)
                assert r.validation is not None
                self.assertEqual(r.validation.format_status, "pass")

        # Anti-false-positive guards
        negatives = [
            ["번호:00445566", "샘플상점", "220-81-62517", "커피 1 5,000", "합계 5,000"],  # header, no card ctx
            base + ["개인번호: 12345678"],
            base + ["모바일카드 123456789 95000000****11112222"],  # no installment marker
            base + ["모바일카드 123456789 99887766 95000000****11112222 일시불"],  # ambiguous two numbers
        ]
        for lines in negatives:
            with self.subTest(neg=lines):
                r = self._parse(lines)
                self.assertEqual(r.approval_number, "")

    def test_mart_slash_header_noise_and_tax_guards(self) -> None:
        # PX/mart labels ("마트코드" skipped, "마트명" and "마트점장" extracted)
        r_mart = self._parse(
            [
                "마트코드 :1100200",
                "사업자번호:220-81-62517",
                "마트명:샘플마트 1호점",
                "마트점장:홍길동",
                "상품 단가 수량 금액",
                "생수 1,000 2 2,000",
                "합계: 2,000원",
                "승인번호: 77889900",
            ]
        )
        self.assertEqual(r_mart.merchant_name, "샘플마트 1호점")
        self.assertEqual(r_mart.representative, "홍길동")

        # OCR-typo prefix "정 모명:" stripped
        r_typo = self._parse(
            ["영수증", "정 모명: 샘플식당 중앙점", "220-81-62517", "국수 1 8,000", "합계 8,000", "승인번호 12345678"]
        )
        self.assertEqual(r_typo.merchant_name, "샘플식당 중앙점")

        # Slash header "store / biz_no / rep" beats mangled address line
        r_slash = self._parse(
            [
                "[영수증]",
                "샘플식당 중앙점 / 220-81-62517 / 홍길동",
                "샘플시 중앙-100 시티 1층",
                "2026-11-23 01:12:34",
                "상품명 단가 수량 금액",
                "콜라 2,500 2 5,000",
                "합계금액 5,000",
                "승인번호: 00112233",
            ]
        )
        self.assertEqual(r_slash.merchant_name, "샘플식당 중앙점")
        self.assertEqual(r_slash.representative, "홍길동")

        # Order slip noise lines never become merchant, and truncated "30,60" never becomes 60 or 3
        r_order = self._parse(
            [
                "계산서",
                "주 , 문번호: :66",
                "번호 15",
                "유형:모장주문",
                "메뉴 수량 금액",
                "샌드위치 1 6,900",
                "합계 30,60",
            ]
        )
        self.assertEqual(r_order.merchant_name, "")
        self.assertIsNone(r_order.total_amount)

        # Card-slip discounted partial VAT does not overwrite an already VAT-consistent receipt tax
        r_tax = self._parse(
            [
                "샘플카페",
                "220-81-62517",
                "2026-11-02 12:34",
                "상품명 수량 금액",
                "음료 2 12,000",
                "과세물품가액: 10,910",
                "부가세: 1,090",
                "합계= 12,000",
                "[신용카드 매출전표]",
                "[금액]10,800원(일시불)[부가세]:981",
                "[승인번호]11223344",
            ]
        )
        self.assertEqual((r_tax.subtotal, r_tax.tax, r_tax.total_amount), (10910, 1090, 12000))
        assert r_tax.validation is not None
        self.assertTrue(r_tax.validation.tax_consistent)

    def test_inline_merchant_label_and_meta_trim(self) -> None:
        tail = ["220-81-62517", "커피 1 5,000", "합계 5,000", "승인번호 30012345"]
        cases = [
            (["배경텍스트", "잡음 상호:샘플카페 중앙점 220-81-62517 TEL) 02-1234-5678"], "샘플카페 중앙점"),
            (["상호:샘플카페 중앙점 220-81-62517 TEL) 02-1234-5678 션"], "샘플카페 중앙점"),
            (["상호:샘플카페 TEL) 02-1234-5678 션"], "샘플카페"),
        ]
        for head, expected in cases:
            with self.subTest(head=head):
                self.assertEqual(self._parse(head + tail).merchant_name, expected)
        # Without a colon, mid-line label words must not hijack the merchant name
        r_no_colon = self._parse(["샘플상점", "이용 안내 상호 협력"] + tail)
        self.assertEqual(r_no_colon.merchant_name, "샘플상점")

    def test_trailing_stray_hangul_noise_after_consistent_item_columns(self) -> None:
        r = self._parse(
            [
                "샘플문구",
                "220-81-62517",
                "파일(B6) 3,000 1 3,000 운",
                "용지 2,000 2,000",
                "합계 5,000",
                "승인번호 12345678",
            ]
        )
        self.assertEqual([(it.name, it.quantity, it.amount) for it in r.items], [("파일(B6)", 1, 3000), ("용지", 1, 2000)])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

        # Inconsistent 3 numbers or unit suffix char must not be stripped blindly
        r_bad = self._parse(["샘플문구", "220-81-62517", "파일(B6) 3,000 2 5,000 운", "합계 5,000"])
        self.assertEqual(r_bad.items, [])
        r_unit = self._parse(["샘플문구", "220-81-62517", "파일(B6) 3,000 1 3,000 개", "합계 3,000"])
        self.assertEqual(r_unit.items, [])


class TestTwoNumberColumns(unittest.TestCase):
    def test_equal_pair_is_one_unit_not_n_units_of_one_won(self) -> None:
        for n in (2, 3, 500, 999, 1000, 4500):
            self.assertEqual(_parse_numeric_columns([n, n], unit_first=True), (1, n, n))

    def test_other_pairs_keep_their_reading(self) -> None:
        self.assertEqual(_parse_numeric_columns([2, 4000], unit_first=True), (2, 2000, 4000))
        self.assertEqual(_parse_numeric_columns([4500, 3], unit_first=True), (3, 4500, 13500))
        self.assertEqual(_parse_numeric_columns([1500, 4500], unit_first=True), (1, 1500, 4500))


class TestGeneralLayoutRules(unittest.TestCase):
    """Rules for layouts and misreads seen on many kinds of slips. Every receipt here is made up."""

    HEADER = ("테스트상점", "사업자번호: 123-45-67890", "2026-12-03 14:22:10", "상품명 단가 수량 금액")

    def _parse(self, *rows: "str | list[OcrToken]") -> ReceiptData:
        """HEADER, then one printed row per argument: its text, or its tokens with y counted from the row's top."""
        lines: list[OcrLine] = []
        for n, row in enumerate((*self.HEADER, *rows)):
            top = n * 60
            tokens = [_tok(row, 20, 0, 330, 24)] if isinstance(row, str) else row
            lines.append(
                OcrLine([_tok(t.text, t.bbox.x1, top + t.bbox.y1, t.bbox.x2, top + t.bbox.y2) for t in tokens])
            )
        return ReceiptParser().parse(lines)

    def _amounts(self, receipt: ReceiptData) -> list[int]:
        return [item.amount for item in receipt.items]

    def _balanced(self, receipt: ReceiptData) -> bool:
        assert receipt.validation is not None
        return receipt.validation.is_balanced

    def test_thousands_dot_followed_by_a_space(self) -> None:
        receipt = self._parse("가상음료 7,000 5 35,000", "합 계 35. 000")
        self.assertEqual(receipt.total_amount, 35000)
        self.assertTrue(self._balanced(receipt))
        self.assertEqual(_normalize_number_spacing("합계 35. 000원"), "합계 35,000원")

    def test_a_list_number_is_not_a_thousands_dot(self) -> None:
        for text in ("1. 500", "1. 500ml 가상생수 700 1 700", "가상생수 1. 500ml", "2026. 12. 03"):
            self.assertEqual(_normalize_number_spacing(text), text)
        receipt = self._parse("1. 500ml 가상생수 700 1 700", "합계 700")
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [("500ml 가상생수", 700)])

    def test_a_misread_summary_label_ends_the_items(self) -> None:
        for label in ("함 계", "공금가액", "부거세:"):
            with self.subTest(label):
                receipt = self._parse("가상음료 5,000 1 5,000", f"{label} 5,000", "신용카드 5,000")
                self.assertEqual(self._amounts(receipt), [5000])
                self.assertTrue(self._balanced(receipt))

    def test_the_amount_of_a_misread_total_label_is_not_taken_for_the_total(self) -> None:
        # "5,000" read as "5 000" under a doubtful label: the card line is the only total
        receipt = self._parse("가상음료 5,000 1 5,000", "가상간식 700", "함계 5 900", "신용카드 5,900")
        self.assertEqual(receipt.total_amount, 5900)
        self.assertEqual(self._amounts(receipt), [5000, 700])
        self.assertFalse(self._balanced(receipt))

    def test_total_without_a_readable_label_comes_from_the_vat_block(self) -> None:
        rows = ("가상음료 8,000 1 8,000", "함계 11,000", "ㅋㄷ 11,000", "ㄱㄱ 10,000", "ㅂㄱ 1,000")
        receipt = self._parse(*rows)
        self.assertEqual((receipt.subtotal, receipt.tax, receipt.total_amount), (10000, 1000, 11000))
        self.assertFalse(self._balanced(receipt))  # an item was missed: the total is not bent to the items

        for name, case in (
            ("printed once", rows[:2] + rows[3:]),
            ("no 10% VAT", (*rows[:3], "ㄱㄱ 9,000", "ㅂㄱ 2,000")),
            ("two totals fit", (*rows, "ㅋㄷ 22,000", "ㅋㄷ 22,000", "ㄱㄱ 20,000", "ㅂㄱ 2,000")),
        ):
            with self.subTest(name):
                self.assertIsNone(self._parse(*case).total_amount)

    def test_labelled_amounts_win_over_an_unlabelled_vat_block(self) -> None:
        block = ("ㅋㄷ 22,000", "ㅋㄷ 22,000", "ㄱㄱ 20,000", "ㅂㄱ 2,000")
        receipt = self._parse("가상음료 8,000 1 8,000", "합계 8,000", *block)
        self.assertEqual((receipt.subtotal, receipt.tax, receipt.total_amount), (None, None, 8000))
        receipt = self._parse("가상음료 8,000 1 8,000", "공급가액 7,273", "부가세 727", *block)
        self.assertEqual((receipt.subtotal, receipt.tax, receipt.total_amount), (7273, 727, 8000))

    def test_label_columns_of_several_rows_end_the_items(self) -> None:
        stacked = [
            _tok("합부신", 20, 0, 44, 110),  # 합계 / 부가세 / 신용카드, read from top to bottom
            _tok("계가용", 60, 0, 84, 110),
            _tok("8,800", 260, 4, 330, 28),
            _tok("800", 290, 40, 330, 64),
        ]
        receipt = self._parse("가상음료 5,000 1 5,000", "가상간식 3,800 1 3,800", stacked, "승인금액 8,800")
        self.assertEqual(self._amounts(receipt), [5000, 3800])
        self.assertTrue(self._balanced(receipt))
        # The rule only drops the block: a missed item still shows as a difference
        self.assertFalse(self._balanced(self._parse("가상음료 5,000 1 5,000", stacked, "승인금액 8,800")))

    def test_what_is_not_a_block_of_label_columns(self) -> None:
        columns = [_tok("가나", 20, 0, 40, 60), _tok("다라", 60, 0, 80, 60)]
        digits = [_tok("11", 210, 0, 225, 50), _tok("00", 235, 0, 250, 50)]
        name_and_amount = [_tok("가상간식", 90, 0, 200, 24), _tok("2,000", 270, 0, 330, 24)]
        for name, row in (
            ("no amount beside the columns", [*columns, _tok("12", 300, 0, 330, 24)]),
            ("one tall word", [columns[0], *name_and_amount]),
            ("tall digits", [*digits, *name_and_amount]),
        ):
            with self.subTest(name):
                receipt = self._parse("가상음료 5,000 1 5,000", row, "가상과일 3,000 1 3,000")
                self.assertEqual((receipt.items[0].amount, receipt.items[-1].amount), (5000, 3000))

    def test_a_number_label_is_not_an_item(self) -> None:
        receipt = self._parse("알림벨번호:: 482", "번호키 5,000 1 5,000", "합계 5,000")
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [("번호키", 5000)])
        self.assertTrue(self._balanced(receipt))

    def test_total_labelled_with_one_syllable(self) -> None:
        for label in ("계", "총 계:"):
            with self.subTest(label):
                receipt = self._parse("가상음료 5,000 1 5,000", "가상간식 700", f"{label} 5,700")
                self.assertEqual((receipt.total_amount, self._amounts(receipt)), (5700, [5000, 700]))
                self.assertTrue(self._balanced(receipt))
        # A number of items is no total: the card line below gives it
        receipt = self._parse("가상음료 5,000 1 5,000", "가상간식 700", "계 2", "신용카드 5,700")
        self.assertEqual((receipt.total_amount, self._amounts(receipt)), (5700, [5000, 700]))
        # Only the label alone: a word that starts or ends with it is a product
        receipt = self._parse("계피 5,000 1 5,000", "가상저울계 700 1 700", "합계 9,900")
        self.assertEqual((receipt.total_amount, self._amounts(receipt)), (9900, [5000, 700]))

    # Two rows 24 px apart on a slightly tilted photo; the quantities "1" over "1" were read as one tall "11"
    MERGED = (
        _tok("가상음료", 20, 0, 120, 26),
        _tok("가상간식", 22, 24, 118, 48),
        _tok("11", 200, 2, 212, 50),
        _tok("4,700", 270, 2, 330, 26),
        _tok("1,900", 272, 26, 330, 50),
    )

    def test_two_rows_read_as_one_line_are_split(self) -> None:
        receipt = self._parse("가상과일 1,200 1 1,200", list(self.MERGED), "합계 7,800")
        self.assertEqual(
            [(it.name, it.amount) for it in receipt.items],
            [("가상과일", 1200), ("가상음료", 4700), ("가상간식", 1900)],
        )
        self.assertTrue(self._balanced(receipt))
        self.assertEqual(len(receipt.raw_lines), len(self.HEADER) + 3)  # the lines are kept as read
        # A row that was not read at all still shows as a difference
        self.assertFalse(self._balanced(self._parse(list(self.MERGED), "합계 7,800")))

    def test_a_lower_row_without_a_name_keeps_only_its_amount(self) -> None:
        # The name of the upper row was printed on the line above it
        receipt = self._parse("가상과일", list(self.MERGED[1:]), "합계 6,600")
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [("가상과일", 4700), ("가상간식", 1900)])

    def test_rows_that_cannot_be_told_apart_are_not_split(self) -> None:
        name, name2, qty, amount, amount2 = self.MERGED
        for case, row in (
            ("side by side", [name, _tok("4,700", 200, 0, 250, 24), amount]),
            ("a name level with neither row", [_tok("가상음료", 20, 18, 120, 34), amount, amount2]),
            ("a name over both rows", [_tok("가상음료간식", 20, 0, 160, 50), _tok("얼음", 165, 0, 195, 24), amount, amount2]),
            ("three amounts", [name, name2, amount, amount2, _tok("1,000", 271, 50, 330, 74)]),
            ("only numbers", [qty, amount, amount2]),
            (
                "one amount read twice",
                [_tok("가상음료", 20, 0, 120, 17), _tok("4,700", 270, 6, 330, 30), _tok("4,700", 275, 10, 330, 34)],
            ),
        ):
            with self.subTest(case):
                self.assertEqual(_split_merged_rows(OcrLine(row)), [])

    def test_stray_character_after_two_equal_amounts(self) -> None:
        receipt = self._parse("가상 컵 4,200 4,200 곰", "합계 4,200")
        self.assertEqual([(it.name, it.quantity, it.amount) for it in receipt.items], [("가상 컵", 1, 4200)])
        self.assertTrue(self._balanced(receipt))
        # Two different numbers, or a unit instead of a stray character, prove nothing: the row is left out as before
        for row in ("가상 컵 4,200 2,600 곰", "가상 컵 4 4 곰", "가상 컵 4,200 4,200 개"):
            with self.subTest(row):
                self.assertEqual(self._parse(row, "합계 4,200").items, [])

    def test_table_row_without_a_readable_name(self) -> None:
        receipt = self._parse("가상음료 5,000 1 5,000", "3,000 2 6,000", "합계 11,000")
        self.assertEqual(
            [(it.name, it.quantity, it.unit_price, it.amount) for it in receipt.items],
            [("가상음료", 1, 5000, 5000), ("", 2, 3000, 6000)],
        )
        self.assertTrue(self._balanced(receipt))
        self.assertFalse(self._balanced(self._parse("가상음료 5,000 1 5,000", "3,000 2 6,000", "합계 11,100")))

    def test_numbers_that_are_not_a_nameless_table_row(self) -> None:
        for name, rows in (
            ("the columns do not agree", ("가상음료 5,000 1 5,000", "3,000 2 7,000")),
            ("no unit price", ("가상음료 5,000 1 5,000", "2 6,000")),
            ("nothing was sold", ("가상음료 5,000 1 5,000", "0 1 0")),
            ("a row of counts", ("가상음료 5,000 1 5,000", "1 2 2")),
            ("no item before it", ("3,000 2 6,000", "가상음료 5,000 1 5,000")),
            ("the detail line of the item above", ("가상음료 6,000", "3,000 2 6,000")),
        ):
            with self.subTest(name):
                self.assertEqual([it.name for it in self._parse(*rows, "합계 11,000").items], ["가상음료"])

    def test_tax_flag_glued_to_the_amounts(self) -> None:
        receipt = self._parse("가상 우산", "2000000000008 1 8,300T", "가상봉투 150T", "합계 8,450")
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [("가상 우산", 8300), ("가상봉투", 150)])
        self.assertTrue(self._balanced(receipt))
        self.assertFalse(self._balanced(self._parse("가상 우산 1 8,300T", "가상봉투 150T", "합계 9,000")))

    def test_a_product_name_that_ends_like_a_tax_flag(self) -> None:
        receipt = self._parse("가상영양제 120T", "5,000 1개 5,000", "합계 5,000")
        self.assertEqual([(it.name, it.amount) for it in receipt.items], [("가상영양제 120T", 5000)])
        # The same name on a receipt that prints the flag: its numbers are on the row below
        for numbers in ("5,000 1 5,000", "2000000000008 1 5,000T"):
            with self.subTest(numbers):
                receipt = self._parse("가상영양제 120T", numbers, "가상 우산 1 8,300T", "합계 13,300")
                self.assertEqual(
                    [(it.name, it.amount) for it in receipt.items], [("가상영양제 120T", 5000), ("가상 우산", 8300)]
                )

    def _approval(self, *rows: "str | list[OcrToken]") -> str:
        return self._parse("가상음료 5,000 1 5,000", "합계 5,000", *rows).approval_number

    # 카드번호 / 승인번호 / 승인금액, read from top to bottom
    CARD_LABELS = (_tok("카승승", 20, 0, 44, 110), _tok("드인인", 50, 0, 74, 110), _tok("번번금", 80, 0, 104, 110))

    def test_approval_number_whose_label_was_lost(self) -> None:
        number = _tok("40012345", 200, 40, 300, 64)
        two_rows = [_tok(text, 20 + n * 30, 0, 44 + n * 30, 80) for n, text in enumerate(("카승", "드인", "번번", "호호"))]
        for name, rows in (
            ("behind a VAN name", ("KIS 40012345", "5,000")),
            ("beside the label columns", ([*self.CARD_LABELS, number], "5,000")),
            ("beside the label columns of two rows", ([*two_rows, number], "5,000")),
            ("amount on the same line", ([*self.CARD_LABELS, number, _tok("5,000", 310, 40, 360, 64)],)),
            ("under the card number", ("[신용카드 승인]", "카드번호: 1234-56**-****-****", "- 40012345", "5,000원")),
        ):
            with self.subTest(name):
                self.assertEqual(self._approval(*rows), "40012345")

    def test_eight_digits_that_may_be_another_number(self) -> None:
        card = ("[신용카드 승인]", "카드번호: 1234-56**-****-****")
        other_labels = [_tok("카매", 20, 0, 44, 80), _tok("드입", 50, 0, 74, 80), _tok("40012345", 200, 40, 300, 64)]
        for name, rows in (
            ("a terminal number: no amount follows", ("KIS 40012345", "감사합니다")),
            ("no VAN name", ("가상전표 40012345", "5,000")),
            ("two numbers", ([*self.CARD_LABELS, _tok("40012345 50012345", 200, 40, 330, 64)], "5,000")),
            ("a date", (*card, "20261203", "5,000원")),
            ("not alone under the card number", (*card, "가상전표 40012345", "5,000원")),
            ("not under the card number", ("[신용카드 승인]", "가상카드", "40012345", "5,000원")),
            ("far below the card number", (*card, [_tok("40012345", 20, 30, 120, 54)], "5,000원")),
            ("another number's label", ("단말기번호: KIS 40012345", "승인금액 5,000")),
            ("a terminal id", ("TID KICC 40012345", "승인금액 5,000")),
            ("no approval block", ("카드번호: 1234-56**-****-****", "40012345", "5,000원")),
            ("label columns of other fields", (other_labels, "5,000")),
        ):
            with self.subTest(name):
                self.assertEqual(self._approval(*rows), "")

    def test_closing_bracket_of_the_approval_label_read_as_digits(self) -> None:
        self.assertEqual(self._approval("[승인번호 11 40012345"), "40012345")
        # Digits that belong to the number stay: a closed bracket, no bracket, or no complete number behind them
        self.assertEqual(self._approval("[승인번호]1 40012345"), "140012345")
        self.assertEqual(self._approval("승인번호 1 40012345"), "140012345")
        self.assertEqual(self._approval("[승인번호 40 012345"), "40012345")

    def test_store_name_is_not_a_notice_and_loses_a_clipped_label(self) -> None:
        def name(*header: str) -> str:
            lines = [OcrLine([_tok(text, 20, n * 40, 330, n * 40 + 24)]) for n, text in enumerate(header)]
            return ReceiptParser().parse(lines).merchant_name

        self.assertEqual(name("※행사상품은 매장점검일 제외", "테스트상점 본점", "123-45-67890"), "테스트상점 본점")
        self.assertEqual(name("영수증", "명:테스트상점 본점", "123-45-67890"), "테스트상점 본점")
        self.assertEqual(name("명가상점", "123-45-67890"), "명가상점")

    def test_a_row_that_agrees_with_its_discount_column_is_not_repaired(self) -> None:
        # The second amount was misread; 9,800 + 8,200 would hit the total but bend the first row, which is right
        for discount in ("0", "500"):
            with self.subTest(discount):
                first = 9000 - int(discount)
                total = f"{first + 9000:,}"
                receipt = self._parse(
                    f"가상음료 9,000 1 {discount} {first:,}",
                    "가상간식 9,000 1 0 9,200",
                    f"합계 {total}",
                    f"신용카드 {total}",
                )
                self.assertEqual(self._amounts(receipt), [first, 9200])
                self.assertFalse(self._balanced(receipt))

    def test_products_that_sound_like_summary_labels_stay_items(self) -> None:
        names = ("시계", "계란", "조개", "공기밥", "부각세트", "부추전", "합성세제", "총각김치", "공갈빵", "결명자차")
        receipt = self._parse(*(f"{name} 3,000 1 3,000" for name in names), "합계 30,000")
        self.assertEqual([it.name for it in receipt.items], list(names))
        self.assertTrue(self._balanced(receipt))
