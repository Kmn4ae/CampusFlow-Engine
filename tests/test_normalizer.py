import unittest
from unittest import mock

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
        self.assertGreater(jamo_similarity("무가짐", "푸가칩"), 0.85)
        self.assertGreater(jamo_similarity("누죠", "누쵸"), 0.90)
        self.assertGreater(jamo_similarity("곤빵", "콘빵"), 0.90)
        self.assertGreater(jamo_similarity("져트니", "처트니"), 0.85)
        self.assertLess(jamo_similarity("아메리카노", "푸가칩"), 0.40)

    def test_tier1_barcode_and_merchant_auto_correction(self) -> None:
        verified = ReceiptData(
            merchant_name="샘플마트 본점",
            business_number="220-81-62517",
            items=[
                LineItem(
                    name="모의큐브과자",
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
            merchant_confidence=0.72,  # a poorly read line: the typo is corrected
            business_number="220-81-62517",
            items=[
                LineItem(
                    name="모의구브과사",
                    quantity=1,
                    unit_price=10200,
                    amount=10200,
                    barcode="8801000000001",
                )
            ],
        )
        self.normalizer.normalize(noisy)

        self.assertEqual(noisy.merchant_name, "샘플마트 본점")
        self.assertEqual(noisy.items[0].name, "모의큐브과자")
        self.assertEqual(noisy.items[0].match_score, 1.0)
        self.assertEqual(noisy.items[0].suggested_name, "")

    def test_merchant_name_is_kept_as_read_and_catalog_names_are_suggestions(self) -> None:
        biz = "312-00-45671"  # one corporate business number covers many branches (e.g. a supermarket chain)
        self.store.upsert_merchant(biz, "가나다 중부점")

        def normalized(name: str, conf: float | None) -> tuple[str, str]:
            r = ReceiptData(merchant_name=name, merchant_confidence=conf, business_number=biz)
            self.normalizer.normalize(r)
            return r.merchant_name, r.suggested_merchant_name

        # Read confidently: always kept. A similar known store is only suggested, even one syllable apart
        self.assertEqual(normalized("가나다 정부점", 0.97), ("가나다 정부점", "가나다 중부점"))
        self.assertEqual(normalized("가나다 서포점", 0.95), ("가나다 서포점", "가나다 중부점"))
        self.assertEqual(normalized("가나다중부잠", 0.93), ("가나다중부잠", "가나다 중부점"))
        # Very different from every known store: no change and no suggestion
        self.assertEqual(normalized("가나다나누리가게 서포새평점", 0.98), ("가나다나누리가게 서포새평점", ""))
        self.assertEqual(normalized("가나다나누리가게 서포새평점", 0.6), ("가나다나누리가게 서포새평점", ""))
        # Poorly read and near-identical to a known store: an OCR typo, corrected
        self.assertEqual(normalized("가나다중부잠", 0.71), ("가나다 중부점", ""))
        # Poorly read but only loosely similar: suggestion only
        self.assertEqual(normalized("가나다 서포점", 0.71), ("가나다 서포점", "가나다 중부점"))
        # Unknown confidence (not read by OCR): never replaced
        self.assertEqual(normalized("가나다중부잠", None), ("가나다중부잠", "가나다 중부점"))
        # A missing name is not filled in
        self.assertEqual(normalized("", 0.5), ("", ""))

    def test_confirming_a_new_branch_adds_it_without_replacing_others(self) -> None:
        biz = "312-00-45671"
        self.normalizer.learn(ReceiptData(merchant_name="가나다 중부점", business_number=biz))
        self.normalizer.learn(ReceiptData(merchant_name="가나다나누리가게 서포새평점", business_number=biz))
        names = sorted(m.canonical_name for m in self.store.list_merchants(biz))
        self.assertEqual(names, ["가나다 중부점", "가나다나누리가게 서포새평점"])
        # Each branch read again stays itself
        for name in names:
            r = ReceiptData(merchant_name=name, merchant_confidence=0.95, business_number=biz)
            self.normalizer.normalize(r)
            self.assertEqual((r.merchant_name, r.suggested_merchant_name), (name, ""))

    def test_item_alias_is_not_used_as_a_store_name(self) -> None:
        biz = "220-81-62517"
        self.store.upsert_merchant(biz, "샘플식당")
        self.store.upsert_alias(biz, "샘플식딩", "샘플식딩볶음밥")  # an item correction, same raw text
        r = ReceiptData(merchant_name="샘플식딩", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertNotEqual(r.merchant_name, "샘플식딩볶음밥")

    def test_merchant_alias_is_learned_only_for_typos(self) -> None:
        # A name the old logic had swapped in must not become a replayed alias
        self.normalizer.learn(
            ReceiptData(
                merchant_name="가나다 중부점",
                raw_merchant_name="가나다나누리가게 서포새평점",
                business_number="312-00-45671",
            )
        )
        self.assertIsNone(self.store.find_alias("312-00-45671", "가나다나누리가게 서포새평점"))
        self.normalizer.learn(
            ReceiptData(
                merchant_name="샘플식당(강남점)",
                raw_merchant_name="샘플식딩(강남점)",
                business_number="220-81-62517",
            )
        )
        self.assertIsNotNone(self.store.find_alias("220-81-62517", "샘플식딩(강남점)"))

    def test_stale_merchant_alias_does_not_override_an_exact_match(self) -> None:
        biz = "312-00-45671"
        # A typo-sized correction learned earlier, then the real 정부점 confirmed
        self.normalizer.learn(
            ReceiptData(merchant_name="가나다 중부점", raw_merchant_name="가나다 정부점", business_number=biz)
        )
        self.normalizer.learn(ReceiptData(merchant_name="가나다 정부점", business_number=biz))
        r = ReceiptData(merchant_name="가나다 정부점", business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual(r.merchant_name, "가나다 정부점")

    def test_correcting_a_saved_misread_retires_it_as_a_store(self) -> None:
        biz = "220-81-62517"
        self.normalizer.learn(ReceiptData(merchant_name="샘플식딩", business_number=biz))  # typo saved
        self.normalizer.learn(
            ReceiptData(merchant_name="샘플식당", raw_merchant_name="샘플식딩", business_number=biz)
        )
        r = ReceiptData(merchant_name="샘플식딩", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual(r.merchant_name, "샘플식당")  # the newer correction outranks the saved typo
        # Nothing was deleted: confirming 샘플식딩 again makes it the latest decision
        self.normalizer.learn(ReceiptData(merchant_name="샘플식딩", business_number=biz))
        r = ReceiptData(merchant_name="샘플식딩", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual(r.merchant_name, "샘플식딩")

    def test_a_correction_outranks_a_closer_spelled_branch(self) -> None:
        biz = "220-81-62517"
        self.normalizer.learn(ReceiptData(merchant_name="Cafe12345678900", business_number=biz))
        self.normalizer.learn(
            ReceiptData(merchant_name="Cafe123456789X", raw_merchant_name="Cafe1234567890", business_number=biz)
        )
        r = ReceiptData(merchant_name="Cafe1234567890", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual(r.merchant_name, "Cafe123456789X")

    def test_an_overriding_correction_keeps_its_own_target(self) -> None:
        biz = "220-81-62517"
        self.normalizer.learn(ReceiptData(merchant_name="Cafe12345678900", business_number=biz))
        self.normalizer.learn(ReceiptData(merchant_name="Cafe1234567890", business_number=biz))
        self.normalizer.learn(
            ReceiptData(merchant_name="Cafe123456789X", raw_merchant_name="Cafe1234567890", business_number=biz)
        )
        r = ReceiptData(merchant_name="Cafe1234567890", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual(r.merchant_name, "Cafe123456789X")  # not the closer-spelled Cafe12345678900

    def test_one_correction_does_not_erase_a_branch_confirmed_more_often(self) -> None:
        biz = "312-00-45671"
        for _ in range(2):
            self.normalizer.learn(ReceiptData(merchant_name="가나다 정부점", business_number=biz))
        self.normalizer.learn(ReceiptData(merchant_name="가나다 중부점", business_number=biz))
        # A 중부점 receipt misread as 정부점, corrected once
        self.normalizer.learn(
            ReceiptData(merchant_name="가나다 중부점", raw_merchant_name="가나다 정부점", business_number=biz)
        )
        self.assertEqual(
            sorted(m.canonical_name for m in self.store.list_merchants(biz)), ["가나다 정부점", "가나다 중부점"]
        )
        r = ReceiptData(merchant_name="가나다 정부점", merchant_confidence=0.7, business_number=biz)
        self.normalizer.normalize(r)
        self.assertEqual((r.merchant_name, r.suggested_merchant_name), ("가나다 정부점", ""))

    def test_legacy_merchant_table_migration_is_all_or_nothing(self) -> None:
        import os
        import sqlite3
        import tempfile

        path = os.path.join(tempfile.mkdtemp(), "catalog.db")
        conn = sqlite3.connect(path)
        # A legacy table whose row cannot be copied (NULL name) makes the copy fail mid-migration
        conn.execute(
            "CREATE TABLE catalog_merchants (business_number TEXT PRIMARY KEY, canonical_name TEXT,"
            " confirm_count INTEGER NOT NULL DEFAULT 1, updated_at TEXT NOT NULL)"
        )
        conn.execute("INSERT INTO catalog_merchants VALUES ('312-00-45671', NULL, 1, 'x')")
        conn.commit()
        conn.close()
        with self.assertRaises(sqlite3.IntegrityError):
            SQLiteCatalogStore(path)
        conn = sqlite3.connect(path)
        tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
        pk = [r[1] for r in conn.execute("PRAGMA table_info(catalog_merchants)") if r[5]]
        rows = conn.execute("SELECT business_number FROM catalog_merchants").fetchall()
        conn.close()
        self.assertNotIn("catalog_merchants_v1", tables)  # rolled back, nothing stranded
        self.assertEqual(pk, ["business_number"])
        self.assertEqual(rows, [("312-00-45671",)])

    def test_tier2_merchant_price_auto_apply_vs_short_word_suggestion(self) -> None:
        # Learn verified items twice so confirm_count >= 2
        verified = ReceiptData(
            merchant_name="샘플편의점",
            business_number="220-81-62517",
            items=[
                LineItem(name="푸가칩", quantity=1, unit_price=2800, amount=2800),
                LineItem(name="누쵸", quantity=1, unit_price=2300, amount=2300),
            ],
        )
        self.normalizer.learn(verified)
        self.normalizer.learn(verified)

        noisy = ReceiptData(
            merchant_name="샘플편의점",
            business_number="220-81-62517",
            items=[
                # 3-char + exact price + high Jamo sim -> auto-apply
                LineItem(name="무가짐", quantity=1, unit_price=2800, amount=2800),
                # 2-char + exact price + strong Jamo sim + confirm>=2 -> auto-apply
                LineItem(name="누죠", quantity=1, unit_price=2300, amount=2300),
                # 2-char heavily garbled ("우조") + exact price -> suggest only (do not overwrite!)
                LineItem(name="우조", quantity=1, unit_price=2300, amount=2300),
                # Unrelated new product -> keep raw, no false match
                LineItem(name="신상품음료", quantity=1, unit_price=4200, amount=4200),
            ],
        )
        self.normalizer.normalize(noisy)

        self.assertEqual(noisy.items[0].name, "푸가칩")
        self.assertEqual(noisy.items[1].name, "누쵸")
        self.assertEqual(noisy.items[2].name, "우조")
        self.assertEqual(noisy.items[2].suggested_name, "누쵸")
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
            business_number="423-00-56783",
            items=[LineItem(name="아이스아메리키노", quantity=1, unit_price=4500, amount=4500)],
        )
        self.normalizer.normalize(new_store)

        self.assertEqual(new_store.items[0].name, "아이스아메리카노")

    def test_short_pos_code_is_merchant_scoped_while_ean_is_global(self) -> None:
        store_a = ReceiptData(
            merchant_name="스토어A",
            business_number="220-81-62517",
            items=[
                LineItem(name="가상장갑(핑크)", quantity=1, unit_price=2000, amount=2000, barcode="3456789"),
                LineItem(name="공통라면", quantity=1, unit_price=1200, amount=1200, barcode="8801000000099"),
            ],
        )
        self.normalizer.learn(store_a)

        # Same store A: 7-digit POS code fixes OCR typo with 100% precision
        same_store = ReceiptData(
            merchant_name="스토어A",
            business_number="220-81-62517",
            items=[
                LineItem(name="가상장갑(핑그", quantity=1, unit_price=2000, amount=2000, barcode="3456789"),
            ],
        )
        self.normalizer.normalize(same_store)
        self.assertEqual(same_store.items[0].name, "가상장갑(핑크)")
        self.assertEqual(same_store.items[0].match_score, 1.0)

        # Different store B: 7-digit POS code must NOT collide across stores, while 13-digit EAN still matches
        other_store = ReceiptData(
            merchant_name="스토어B",
            business_number="101-81-00016",
            items=[
                LineItem(name="전혀다른물품", quantity=1, unit_price=9000, amount=9000, barcode="3456789"),
                LineItem(name="공통라먼", quantity=1, unit_price=1200, amount=1200, barcode="8801000000099"),
            ],
        )
        self.normalizer.normalize(other_store)
        self.assertEqual(other_store.items[0].name, "전혀다른물품")
        self.assertEqual(other_store.items[1].name, "공통라면")

    def test_tier0_alias_and_stale_typo_cleanup_on_correction(self) -> None:
        # 1. Simulate an earlier unedited save where a typo accidentally entered catalog_items
        bad_initial = ReceiptData(
            merchant_name="샘플식당",
            business_number="220-81-62517",
            items=[LineItem(name="쪽가상만두", quantity=1, unit_price=12000, amount=12000)],
        )
        self.normalizer.learn(bad_initial)

        # 2. User edits raw_name ("쪽가상만두") -> canonical ("쫄가상만두") and confirms
        corrected = ReceiptData(
            merchant_name="샘플식당",
            raw_merchant_name="샘플식딩",
            business_number="220-81-62517",
            items=[
                LineItem(
                    name="쫄가상만두",
                    raw_name="쪽가상만두",
                    quantity=1,
                    unit_price=12000,
                    amount=12000,
                )
            ],
        )
        self.normalizer.learn(corrected)

        # Old typo must be deleted from catalog_items so it can never beat the corrected name
        remaining = [e.canonical_name for e in self.store.list_merchant_items("220-81-62517")]
        self.assertEqual(remaining, ["쫄가상만두"])

        # 3. Re-scanning the same noisy OCR output hits Tier 0 alias with 100% precision
        rescan = ReceiptData(
            merchant_name="샘플식딩",
            merchant_confidence=0.75,
            business_number="220-81-62517",
            items=[LineItem(name="쪽가상만두", quantity=1, unit_price=12000, amount=12000)],
        )
        self.normalizer.normalize(rescan)
        self.assertEqual(rescan.merchant_name, "샘플식당")
        self.assertEqual(rescan.raw_merchant_name, "샘플식딩")
        self.assertEqual(rescan.items[0].name, "쫄가상만두")
        self.assertEqual(rescan.items[0].raw_name, "쪽가상만두")
        self.assertEqual(rescan.items[0].match_score, 1.0)


if __name__ == "__main__":
    unittest.main()


class TestMerchantOnly(unittest.TestCase):
    def test_the_store_name_is_corrected_in_two_lookups_and_the_items_stay_as_read(self) -> None:
        store = SQLiteCatalogStore(":memory:")
        self.addCleanup(store.close)
        biz, barcode = "220-81-62517", "8801000000001"
        known = LineItem(name="모의큐브과자", unit_price=10200, amount=10200, barcode=barcode)
        ReceiptNormalizer(store).learn(ReceiptData(merchant_name="샘플마트 본점", business_number=biz, items=[known]))
        misread = LineItem(name="모의구브과사", unit_price=10200, amount=10200, barcode=barcode)
        receipt = ReceiptData(
            merchant_name="샘플마드 본점", merchant_confidence=0.72, business_number=biz, items=[misread, LineItem(name="새 품목")]
        )
        lookups = mock.Mock(wraps=store)
        ReceiptNormalizer(lookups, merchant_only=True).normalize(receipt)
        self.assertEqual((receipt.merchant_name, receipt.raw_merchant_name), ("샘플마트 본점", "샘플마드 본점"))
        self.assertEqual([i.name for i in receipt.items], ["모의구브과사", "새 품목"])
        self.assertEqual([i.raw_name for i in receipt.items], ["모의구브과사", "새 품목"])
        self.assertCountEqual([call[0] for call in lookups.method_calls], ["find_alias", "list_merchants"])


class TestLazyGlobalCatalog(unittest.TestCase):
    """The global catalog is a network call in production: fetched once, and only when an item reaches Tier 3."""

    def setUp(self) -> None:
        self.store = SQLiteCatalogStore(":memory:")
        self.normalizer = ReceiptNormalizer(self.store)
        self.biz = "220-81-62517"
        self.addCleanup(self.store.close)

    def global_calls(self, receipt: ReceiptData) -> int:
        with mock.patch.object(self.store, "list_global_items", wraps=self.store.list_global_items) as spy:
            self.normalizer.normalize(receipt)
        return spy.call_count

    def test_not_loaded_without_items(self) -> None:
        self.assertEqual(self.global_calls(ReceiptData(merchant_name="Cafe", business_number=self.biz)), 0)

    def test_not_loaded_when_alias_or_barcode_resolves_every_item(self) -> None:
        self.normalizer.learn(ReceiptData(business_number=self.biz, items=[
            LineItem(name="모의큐브과자", quantity=1, unit_price=10200, amount=10200, barcode="8801000000001")]))
        noisy = ReceiptData(business_number=self.biz, items=[
            LineItem(name="모의구브과사", quantity=1, unit_price=10200, amount=10200, barcode="8801000000001")])
        self.assertEqual(self.global_calls(noisy), 0)
        self.assertEqual(noisy.items[0].name, "모의큐브과자")

    def test_loaded_once_for_many_items_that_reach_tier_three(self) -> None:
        receipt = ReceiptData(business_number=self.biz, items=[
            LineItem(name=name, quantity=1, unit_price=1000, amount=1000) for name in ("가나다라", "마바사아", "자차카타")])
        self.assertEqual(self.global_calls(receipt), 1)

    def test_tier_three_still_suggests_from_the_global_catalog(self) -> None:
        for biz in ("111-11-11111", "222-22-22222"):  # confirmed at two stores: popular enough to be global
            self.normalizer.learn(ReceiptData(business_number=biz, items=[
                LineItem(name="푸가칩오리지널", quantity=1, unit_price=1700, amount=1700)]))
        r = ReceiptData(business_number=self.biz, items=[
            LineItem(name="푸가칩오리지날", quantity=1, unit_price=1700, amount=1700)])
        self.normalizer.normalize(r)
        self.assertIn("푸가칩오리지널", (r.items[0].name, r.items[0].suggested_name))

    def test_first_merchant_entry_wins_for_a_shared_barcode(self) -> None:
        entries = [mock.Mock(barcode="12345", canonical_name="처음", confirm_count=1),
                   mock.Mock(barcode="12345", canonical_name="나중", confirm_count=9),
                   mock.Mock(barcode="", canonical_name="바코드없음", confirm_count=1)]
        with mock.patch.object(self.store, "list_merchant_items", return_value=entries):
            r = ReceiptData(business_number=self.biz, items=[
                LineItem(name="아무거나", quantity=1, unit_price=500, amount=500, barcode="12345")])
            self.normalizer.normalize(r)
        self.assertEqual(r.items[0].name, "처음")
