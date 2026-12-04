import unittest

from engine.ocr_paddle import group_tokens_into_lines
from engine.parser import ReceiptParser, _looks_like_merchant_name
from engine.schemas import BoundingBox, OcrToken


def _lines(*texts):
    toks = [
        OcrToken(text=t, confidence=0.95, bbox=BoundingBox(x1=20, y1=10 + i * 30, x2=340, y2=30 + i * 30))
        for i, t in enumerate(texts)
    ]
    return group_tokens_into_lines(toks)


class TestCardSlip(unittest.TestCase):
    def test_hospital_card_slip_uses_labelled_merchant_and_summary_item(self):
        r = ReceiptParser().parse(_lines(
            '신용매출 11:08"57(L)',
            "카드종류 신한카드",
            "카드번호 1234-56**-****-7890",
            "거래일시 2024/03/05 11:08:57",
            "할부 일시불",
            "승인번호 12345678",
            "금 액 9,091",
            "부가세 909",
            "합 계 10,000",
            "가맹점명 서울여성산부인과의원",
            "가맹점번호 87654321",
            "사업자번호 101-81-00016",
            "대표자 홍길동",
        ))
        self.assertEqual(r.document_type, "card_slip")
        self.assertEqual(r.merchant_name, "서울여성산부인과의원")
        self.assertEqual(r.total_amount, 10000)
        self.assertEqual([(it.name, it.amount) for it in r.items], [("카드결제", 10000)])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)
        self.assertTrue(any("요약 항목" in w for w in r.validation.warnings))

    def test_label_and_value_on_separate_lines(self):
        r = ReceiptParser().parse(_lines(
            "신용승인",
            "카드번호 9410-****-****-1234",
            "승인번호 00112233",
            "할부 일시불",
            "합계 33,000",
            "가맹점명",
            "행복한치과의원",
        ))
        self.assertEqual(r.merchant_name, "행복한치과의원")
        self.assertEqual([(it.name, it.amount) for it in r.items], [("카드결제", 33000)])

    def test_unlabelled_slip_never_returns_time_noise_as_merchant(self):
        r = ReceiptParser().parse(_lines(
            '신용매출 11:08"57(L)',
            "카드번호 1234-56**-****-7890",
            "승인번호 12345678",
            "할부 일시불",
            "합계 10,000",
        ))
        self.assertNotIn("11:08", r.merchant_name)
        self.assertNotIn("신용매출", r.merchant_name)


class TestMedicalBill(unittest.TestCase):
    def test_medical_bill_summary_and_institution_name(self):
        r = ReceiptParser().parse(_lines(
            "진료비 계산서·영수증",
            "환자성명 홍길동",
            "진료기간 2024-03-05 ~ 2024-03-05",
            "요양기관명 OO여성산부인과의원",
            "진찰료 12,000 8,400 3,600",
            "검사료 20,000 14,000 6,000",
            "본인부담총액 15,300",
            "납부할 금액 15,300",
        ))
        self.assertEqual(r.document_type, "medical")
        self.assertEqual(r.merchant_name, "OO여성산부인과의원")
        self.assertEqual(r.total_amount, 15300)
        self.assertEqual([(it.name, it.amount) for it in r.items], [("진료비", 15300)])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)


class TestRegularReceiptsUnaffected(unittest.TestCase):
    def test_itemized_receipt_with_card_section_keeps_items(self):
        r = ReceiptParser().parse(_lines(
            "테스트마트 강남점",
            "상품명 단가 수량 금액",
            "생수 1,000 1 1,000",
            "김밥 1,800 2 3,600",
            "합계 4,600",
            "카드번호 1234-****-****-5678",
            "승인번호 12345678",
            "할부 일시불",
        ))
        self.assertEqual(r.document_type, "itemized")
        self.assertEqual(r.merchant_name, "테스트마트 강남점")
        self.assertEqual([it.amount for it in r.items], [1000, 3600])

    def test_merchant_number_label_is_not_a_name(self):
        r = ReceiptParser().parse(_lines(
            "가맹점번호 87654321",
            "테스트카페",
            "아메리카노 1 4,500",
            "합계 4,500",
        ))
        self.assertEqual(r.merchant_name, "테스트카페")


class TestNameFilter(unittest.TestCase):
    def test_filter(self):
        for bad in ('신용매출 11:08"57(L)', "번호 87654321", "11:08:57", "12345 (L)", "승인 00112233"):
            self.assertFalse(_looks_like_merchant_name(bad), bad)
        for good in ("서울여성산부인과의원", "샘플편의점 강남점 0212345678", "CU 강남역점", "(주)테스트"):
            self.assertTrue(_looks_like_merchant_name(good), good)


if __name__ == "__main__":
    unittest.main()
