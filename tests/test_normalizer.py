import unittest

from engine.catalog import SQLiteCatalogStore
from engine.normalizer import ReceiptNormalizer, jamo_similarity
from engine.schemas import LineItem, ReceiptData


class TestReceiptNormalizer(unittest.TestCase):
    def setUp(self) -> None:
        self.store = SQLiteCatalogStore(":memory:")
        self.normalizer = ReceiptNormalizer(self.store)

    def tearDown(self) -> None:
        self.store.close()

    def test_jamo_similarity_rewards_thermal_ocr_confusion_pairs(self) -> None:
        self.assertGreater(jamo_similarity("모카짐", "포카칩"), 0.85)
        self.assertGreater(jamo_similarity("나죠", "나쵸"), 0.90)
        self.assertGreater(jamo_similarity("곤큰", "콘큰"), 0.90)
        self.assertGreater(jamo_similarity("쥬려스", "츄러스"), 0.85)
        self.assertLess(jamo_similarity("아메리카노", "포카칩"), 0.40)

    def test_tier1_barcode_and_merchant_auto_correction(self) -> None:
        verified = ReceiptData(
            merchant_name="샘플마트 본점",
            business_number="220-81-62517",
            items=[
                LineItem(
                    name="바베큐소시지",
                    quantity=1,
                    unit_price=10200,
                    amount=10200,
                    barcode="8801000000001",
                )
            ],
        )
        self.normalizer.learn(verified)

        noisy = ReceiptData(
            merchant_name="샘플마드 본점",
            business_number="220-81-62517",
            items=[
                LineItem(
                    name="바베구소시시",
                    quantity=1,
                    unit_price=10200,
                    amount=10200,
                    barcode="8801000000001",
                )
            ],
        )
        self.normalizer.normalize(noisy)

        self.assertEqual(noisy.merchant_name, "샘플마트 본점")
        self.assertEqual(noisy.items[0].name, "바베큐소시지")
        self.assertEqual(noisy.items[0].match_score, 1.0)
        self.assertEqual(noisy.items[0].suggested_name, "")

    def test_tier2_merchant_price_auto_apply_vs_short_word_suggestion(self) -> None:
        # Learn verified items twice so confirm_count >= 2
        verified = ReceiptData(
            merchant_name="샘플편의점",
            business_number="220-81-62517",
            items=[
                LineItem(name="포카칩", quantity=1, unit_price=2800, amount=2800),
                LineItem(name="나쵸", quantity=1, unit_price=2300, amount=2300),
            ],
        )
        self.normalizer.learn(verified)
        self.normalizer.learn(verified)

        noisy = ReceiptData(
            merchant_name="샘플편의점",
            business_number="220-81-62517",
            items=[
                # 3-char + exact price + high Jamo sim -> auto-apply
                LineItem(name="모카짐", quantity=1, unit_price=2800, amount=2800),
                # 2-char + exact price + strong Jamo sim + confirm>=2 -> auto-apply
                LineItem(name="나죠", quantity=1, unit_price=2300, amount=2300),
                # 2-char heavily garbled ("아조") + exact price -> suggest only (do not overwrite!)
                LineItem(name="아조", quantity=1, unit_price=2300, amount=2300),
                # Unrelated new product -> keep raw, no false match
                LineItem(name="신상품음료", quantity=1, unit_price=4200, amount=4200),
            ],
        )
        self.normalizer.normalize(noisy)

        self.assertEqual(noisy.items[0].name, "포카칩")
        self.assertEqual(noisy.items[1].name, "나쵸")
        self.assertEqual(noisy.items[2].name, "아조")
        self.assertEqual(noisy.items[2].suggested_name, "나쵸")
        self.assertEqual(noisy.items[3].name, "신상품음료")
        self.assertEqual(noisy.items[3].suggested_name, "")

    def test_tier3_global_catalog_suggests_on_new_merchant(self) -> None:
        verified = ReceiptData(
            merchant_name="매장A",
            business_number="220-81-62517",
            items=[LineItem(name="아이스아메리카노", quantity=1, unit_price=4500, amount=4500)],
        )
        self.normalizer.learn(verified)
        self.normalizer.learn(verified)

        # Completely new store without merchant history
        new_store = ReceiptData(
            merchant_name="매장B",
            business_number="213-81-52063",
            items=[LineItem(name="아이스아메리키노", quantity=1, unit_price=4500, amount=4500)],
        )
        self.normalizer.normalize(new_store)

        self.assertEqual(new_store.items[0].name, "아이스아메리카노")


if __name__ == "__main__":
    unittest.main()
