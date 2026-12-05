import unittest
from unittest import mock

from engine.normalizer import ReceiptNormalizer
from engine.ocr_paddle import group_tokens_into_lines
from engine.parser import ReceiptParser
from engine.schemas import BoundingBox, LineItem, OcrToken, ReceiptData

H = "상품명 단가 수량 금액"


def _parse(*texts):
    toks = [
        OcrToken(text=t, confidence=0.95, bbox=BoundingBox(x1=20, y1=10 + i * 30, x2=340, y2=30 + i * 30))
        for i, t in enumerate(texts)
    ]
    return ReceiptParser().parse(group_tokens_into_lines(toks))


def _rows(r):
    return [(it.name, it.quantity, it.unit_price, it.amount) for it in r.items]


class TestDiscountRows(unittest.TestCase):
    def _assert_discount_row(self, disc_text, name):
        r = _parse("테스트마트", H, "수세미 2,000 1 2,000", disc_text, "생수 1,000 1 1,000", "합계 2,500")
        self.assertEqual(_rows(r), [("수세미", 1, 2000, 2000), (name, 1, -500, -500), ("생수", 1, 1000, 1000)])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)
        return r

    def test_explicit_minus(self):
        self._assert_discount_row("할인 -500", "할인")

    def test_trailing_minus(self):
        r = self._assert_discount_row("행사할인 500-", "행사할인")
        self.assertEqual(r.items[1].raw_line, "행사할인 500-")  # original OCR text kept for audit

    def test_parenthesized(self):
        self._assert_discount_row("쿠폰할인 (500)", "쿠폰할인")

    def test_lost_minus_sign(self):
        self._assert_discount_row("행사할인 500", "행사할인")

    def test_positive_purchase_named_like_discount_stays_positive(self):
        # '할인쿠폰북' is a product; the total proves it was bought, so the inferred minus is undone.
        r = _parse("테스트마트", H, "수세미 2,000 1 2,000", "할인쿠폰북 3,000", "합계 5,000")
        self.assertEqual([it.amount for it in r.items], [2000, 3000])
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)


class TestReceiptLevelDiscount(unittest.TestCase):
    def test_gross_items_with_total_discount(self):
        r = _parse("테스트마트", H, "수세미 2,000 1 2,000", "생수 1,000 1 1,000", "총할인액 500", "합계 2,500")
        self.assertEqual(r.items[-1].name, "총할인")
        self.assertEqual(r.items[-1].amount, -500)
        assert r.validation is not None
        self.assertTrue(r.validation.is_balanced)

    def test_net_items_do_not_get_a_second_discount(self):
        r = _parse("테스트마트", H, "수세미 2,000 1 1,500", "생수 1,000 1 1,000", "총할인액 500", "합계 2,500")
        self.assertEqual([it.amount for it in r.items], [1500, 1000])


class TestFourColumnRows(unittest.TestCase):
    def test_discount_column_without_discount_header(self):
        r = _parse("테스트마트", "상품명 수량 단가 금액", "김밥 2 1,800 600 3,000", "생수 1 1,000 1,000", "합계 4,000")
        self.assertEqual(_rows(r), [("김밥", 2, 1800, 3000), ("생수", 1, 1000, 1000)])
        self.assertEqual(r.items[0].discount, 600)

    def test_number_in_product_name_is_not_a_discount_column(self):
        r = _parse("테스트마트", H, "콜라 500 1,000 2 2,000", "합계 2,000")
        self.assertEqual(r.items[0].name, "콜라 500")
        self.assertEqual((r.items[0].unit_price, r.items[0].quantity, r.items[0].amount), (1000, 2, 2000))
        self.assertEqual(r.items[0].discount, 0)

    def test_blank_discount_cell_with_header(self):
        r = _parse("테스트마트", "상품명 단가 수량 할인 금액", "생수 1,000 2 2,000", "김밥 1,800 2 600 3,000", "합계 5,000")
        self.assertEqual(_rows(r), [("생수", 2, 1000, 2000), ("김밥", 2, 1800, 3000)])
        self.assertEqual([it.discount for it in r.items], [0, 600])

    def test_promo_prefixed_item_not_treated_as_discount_row(self):
        r = _parse("테스트마트", H, "(행사) 콜라 1,500 1 1,500", "합계 1,500")
        self.assertEqual(r.items[0].amount, 1500)


class TestLearnSkipsNonProducts(unittest.TestCase):
    def test_discount_and_summary_rows_not_learned_as_catalog_items(self):
        store = mock.MagicMock()
        receipt = ReceiptData(
            merchant_name="테스트마트",
            items=[
                LineItem(name="수세미", amount=2000, unit_price=2000),
                LineItem(name="행사할인", amount=-500, unit_price=-500),
                LineItem(name="진료비", amount=15300, unit_price=15300, raw_line="[summary] 품목 없는 영수증"),
            ],
        )
        ReceiptNormalizer(store).learn(receipt)
        learned = [c.kwargs["canonical_name"] for c in store.upsert_item.call_args_list]
        self.assertEqual(learned, ["수세미"])


if __name__ == "__main__":
    unittest.main()
