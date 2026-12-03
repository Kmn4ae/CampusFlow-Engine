import unittest
from typing import Any

from engine.schemas import LineItem, ReceiptData, ReceiptValidation
from engine.supabase_store import SupabaseCatalogStore, SupabaseReceiptStore


class _FakeResponse:
    def __init__(self, payload: Any) -> None:
        self._payload = payload
        self.content = b"{}" if payload is not None else b""

    def raise_for_status(self) -> None:
        return None

    def json(self) -> Any:
        return self._payload


class _FakeHttpClient:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str, dict[str, Any]]] = []
        self.merchants: dict[str, dict[str, Any]] = {}
        self.items: list[dict[str, Any]] = []
        self.receipts: list[dict[str, Any]] = []
        self.receipt_items: list[dict[str, Any]] = []

    def get(self, path: str, params: dict[str, str] | None = None) -> _FakeResponse:
        params = params or {}
        self.calls.append(("GET", path, params))
        if path == "/catalog_merchants":
            biz = params.get("business_number", "").removeprefix("eq.")
            row = self.merchants.get(biz)
            return _FakeResponse([row] if row else [])
        if path == "/catalog_items":
            rows = list(self.items)
            if "barcode" in params:
                code = params["barcode"].removeprefix("eq.")
                rows = [r for r in rows if r["barcode"] == code]
            if "business_number" in params:
                biz = params["business_number"].removeprefix("eq.")
                rows = [r for r in rows if r["business_number"] == biz]
            if "canonical_name" in params:
                name = params["canonical_name"].removeprefix("eq.")
                rows = [r for r in rows if r["canonical_name"] == name]
            if "confirm_count" in params:
                min_c = int(params["confirm_count"].removeprefix("gte."))
                rows = [r for r in rows if r["confirm_count"] >= min_c]
            return _FakeResponse(rows)
        return _FakeResponse([])

    def post(
        self,
        path: str,
        json: Any = None,
        headers: dict[str, str] | None = None,
    ) -> _FakeResponse:
        self.calls.append(("POST", path, {"json": json}))
        if path == "/catalog_merchants":
            self.merchants[json["business_number"]] = dict(json)
            return _FakeResponse([json])
        if path == "/catalog_items":
            row = dict(json)
            row["id"] = len(self.items) + 1
            self.items.append(row)
            return _FakeResponse([row])
        if path == "/receipts":
            row = dict(json)
            row["id"] = len(self.receipts) + 1
            self.receipts.append(row)
            return _FakeResponse([row])
        if path == "/receipt_items":
            rows = json if isinstance(json, list) else [json]
            self.receipt_items.extend(rows)
            return _FakeResponse(rows)
        return _FakeResponse([])

    def patch(
        self,
        path: str,
        params: dict[str, str] | None = None,
        json: Any = None,
        headers: dict[str, str] | None = None,
    ) -> _FakeResponse:
        params = params or {}
        self.calls.append(("PATCH", path, {"params": params, "json": json}))
        if path == "/catalog_merchants":
            biz = params["business_number"].removeprefix("eq.")
            self.merchants[biz].update(json)
            return _FakeResponse([self.merchants[biz]])
        if path == "/catalog_items":
            item_id = int(params["id"].removeprefix("eq."))
            for r in self.items:
                if r["id"] == item_id:
                    r.update(json)
                    return _FakeResponse([r])
        return _FakeResponse([])


class TestSupabaseStore(unittest.TestCase):
    def test_catalog_store_crud_and_confirm_count(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake)

        self.assertIsNone(store.get_merchant("220-81-62517"))
        store.upsert_merchant("220-81-62517", "샘플스토어")
        store.upsert_merchant("220-81-62517", "샘플스토어")
        m = store.get_merchant("220-81-62517")
        self.assertIsNotNone(m)
        assert m is not None
        self.assertEqual(m.canonical_name, "샘플스토어")
        self.assertEqual(m.confirm_count, 2)

        store.upsert_item(
            business_number="220-81-62517",
            barcode="8801000000001",
            canonical_name="샘플스낵",
            unit_price=2500,
        )
        store.upsert_item(
            business_number="220-81-62517",
            barcode="8801000000001",
            canonical_name="샘플스낵",
            unit_price=2500,
        )
        hit = store.find_by_barcode("8801000000001")
        self.assertIsNotNone(hit)
        assert hit is not None
        self.assertEqual(hit.canonical_name, "샘플스낵")
        self.assertEqual(hit.confirm_count, 2)

        global_items = store.list_global_items(min_confirm_count=2)
        self.assertEqual(len(global_items), 1)
        self.assertEqual(global_items[0].canonical_name, "샘플스낵")

    def test_receipt_store_saves_header_and_items(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        receipt = ReceiptData(
            merchant_name="샘플카페",
            business_number="220-81-62517",
            transaction_date="2026-12-04 02:30:00",
            subtotal=4545,
            tax=455,
            total_amount=5000,
            items=[
                LineItem(name="아메리카노", quantity=1, unit_price=5000, amount=5000, confidence=0.98)
            ],
            validation=ReceiptValidation(
                items_sum=5000,
                expected_total=5000,
                diff_amount=0,
                is_balanced=True,
                has_low_confidence=False,
                business_number_valid=True,
                tax_consistent=True,
                blur_score=420.5,
            ),
        )
        rid = store.save_receipt(receipt, source_filename="sample.jpg")
        self.assertEqual(rid, 1)
        self.assertEqual(len(fake.receipts), 1)
        self.assertEqual(fake.receipts[0]["source_filename"], "sample.jpg")
        self.assertEqual(len(fake.receipt_items), 1)
        self.assertEqual(fake.receipt_items[0]["receipt_id"], 1)


if __name__ == "__main__":
    unittest.main()
