from dataclasses import replace
from pathlib import Path
import re
import tempfile
import unittest
from typing import Any
from unittest import mock

from engine import EngineConfig, ReceiptOcrEngine, supabase_store
from engine.normalizer import ReceiptNormalizer
from engine.schemas import _BALANCE_WARNING_PREFIXES, LineItem, ReceiptData, ReceiptValidation
from engine.supabase_store import (
    SupabaseCatalogStore,
    SupabaseReceiptStore,
    SupabaseStorageStore,
    compute_file_hash,
    compute_receipt_fingerprint,
)

# The keys the SQL functions read: jsonb_populate_record silently drops a misspelled one
_RECEIPT_KEYS = {
    "user_id", "source_filename", "file_hash", "receipt_fingerprint", "image_path", "merchant_name",
    "business_number", "representative", "approval_number", "transaction_date", "subtotal", "tax",
    "discount_amount", "total_amount", "items_sum", "is_balanced", "business_number_valid", "tax_consistent",
    "blur_score", "warnings", "updated_at",
}
_PATCH_KEYS = _RECEIPT_KEYS - {"user_id", "file_hash", "blur_score"}
_ITEM_KEYS = {"line_order", "name", "barcode", "quantity", "unit_price", "amount", "confidence", "raw_line"}


class _FakeResponse:
    def __init__(self, payload: Any, status_code: int = 200) -> None:
        self._payload = payload
        self.status_code = status_code
        self.content = b"{}" if payload is not None else b""

    def raise_for_status(self) -> None:
        if self.status_code >= 400:
            err = RuntimeError(f"HTTP {self.status_code}")
            err.response = self  # type: ignore[attr-defined]
            raise err

    def json(self) -> Any:
        return self._payload


class _FakeHttpClient:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str, dict[str, Any]]] = []
        self.merchants: list[dict[str, Any]] = []
        self.items: list[dict[str, Any]] = []
        self.aliases: list[dict[str, Any]] = []
        self.receipts: list[dict[str, Any]] = []
        self.receipt_items: list[dict[str, Any]] = []
        self.objects: dict[str, tuple[bytes, dict[str, str]]] = {}
        self.fail_items_post = False
        self.next_item_id = 1  # identity column: never reuses an id, even after deletes
        self.max_rows: int | None = None  # PostgREST db-max-rows: caps every GET, limit or not

    def get(self, path: str, params: dict[str, str] | None = None) -> _FakeResponse:
        params = params or {}
        self.calls.append(("GET", path, params))
        if path.startswith("/catalog_"):
            # Every catalog read must say which org rows it wants: RLS alone would mix every org the caller belongs to
            assert "org_id" in params or "or" in params, (path, params)
            rows = [r for r in self._catalog(path) if self._receipt_matches(r, params)]
            for part in reversed(params.get("order", "").split(",") if "order" in params else []):
                col, direction, *nulls = part.split(".")
                if nulls:
                    assert (direction, nulls) == ("asc", ["nullslast"]), part
                    rows.sort(key=lambda r: (r.get(col) is None, r.get(col) or 0))
                else:
                    rows.sort(key=lambda r: r[col], reverse=direction == "desc")
            if "limit" in params:
                rows = rows[: int(params["limit"])]
            return _FakeResponse([dict(r) for r in rows])
        if path == "/receipts":
            rows = [r for r in self.receipts if self._receipt_matches(r, params)]
            if params.get("order") == "id.asc":
                rows.sort(key=lambda r: r["id"])
            if "limit" in params:
                rows = rows[: int(params["limit"])]
            if self.max_rows is not None:
                rows = rows[: self.max_rows]
            # Only the selected columns come back, so a column missing from select is caught
            cols = params["select"].split(",")
            return _FakeResponse([{k: r[k] for k in cols if k in r} for r in rows])
        return _FakeResponse([])

    def _catalog(self, path: str) -> list[dict[str, Any]]:
        return {"/catalog_merchants": self.merchants, "/catalog_items": self.items, "/catalog_aliases": self.aliases}[path]

    @staticmethod
    def _receipt_matches(row: dict[str, Any], params: dict[str, str]) -> bool:
        for col, cond in params.items():
            if col in ("select", "order", "limit"):
                continue
            if col == "or":  # (a.op.value,b.op.value)
                parts = [part.split(".", 1) for part in cond[1:-1].split(",")]
                if not any(_FakeHttpClient._receipt_matches(row, {c: rest}) for c, rest in parts):
                    return False
                continue
            op, _, val = cond.partition(".")
            stored = row.get(col)
            if op == "is" and val == "null":
                ok = stored is None
            elif op == "in":
                ok = stored is not None and str(stored) in {v.strip('"') for v in val[1:-1].split(",")}
            elif op == "gte":
                ok = stored is not None and int(stored) >= int(val)
            elif op == "gt":
                ok = stored is not None and int(stored) > int(val)
            elif op == "like":
                ok = stored is not None and str(stored).startswith(val.removesuffix("*"))
            else:
                assert op == "eq", cond
                # eq. with nothing after it matches '' (never NULL), as in PostgREST
                ok = stored is not None and str(stored) == val
            if not ok:
                return False
        return True

    def post(
        self,
        path: str,
        json: Any = None,
        content: bytes | None = None,
        headers: dict[str, str] | None = None,
    ) -> _FakeResponse:
        headers = headers or {}
        self.calls.append(("POST", path, {"json": json, "headers": headers}))
        if path.startswith("/object/sign/"):
            rel = path.removeprefix("/object/sign/")
            return _FakeResponse({"signedURL": f"/object/sign/{rel}?token=signed-demo"})
        if path.startswith("/object/"):
            self.objects[path] = (content or b"", dict(headers))
            return _FakeResponse({"Key": path.removeprefix("/object/")})
        if path.startswith("/catalog_"):
            assert json["org_id"] is not None, (path, json)  # a write without an org is a write to the seeds
            key = {
                "/catalog_merchants": ("business_number", "canonical_name"),
                "/catalog_items": ("business_number", "barcode", "canonical_name"),
                "/catalog_aliases": ("business_number", "raw_text"),
            }[path]
            rows = self._catalog(path)
            if any(all(r[c] == json[c] for c in ("org_id", *key)) for r in rows):
                return _FakeResponse({"code": "23505"}, status_code=409)
            row = dict(json, id=max((r.get("id", 0) for r in rows), default=0) + 1)
            rows.append(row)
            return _FakeResponse([row])
        # The RPCs below mimic the SQL functions: one transaction, so a failure changes nothing
        if path == "/rpc/save_receipt_with_items":
            assert set(json) == {"p_receipt", "p_items"}
            assert set(json["p_receipt"]) == _RECEIPT_KEYS, set(json["p_receipt"]) ^ _RECEIPT_KEYS
            if self.fail_items_post and json["p_items"]:
                return _FakeResponse({"code": "XX000"}, status_code=500)
            row = dict(json["p_receipt"], id=len(self.receipts) + 1)
            self.receipts.append(row)
            self._insert_items(row["id"], json["p_items"])
            return _FakeResponse(row["id"])
        if path == "/rpc/update_receipt_with_items":
            assert set(json) == {"p_receipt_id", "p_patch", "p_items", "p_arithmetic_warnings"}
            patch = json["p_patch"]
            assert set(patch) <= _PATCH_KEYS, set(patch) - _PATCH_KEYS
            rid = json["p_receipt_id"]
            stored = next((r for r in self.receipts if r["id"] == rid), None)
            if stored is None:
                return _FakeResponse({"code": "P0002"}, status_code=500)
            if self.fail_items_post and json["p_items"]:
                return _FakeResponse({"code": "XX000"}, status_code=500)
            old_appr = re.sub(r"[\s-]", "", stored.get("approval_number") or "")
            row = dict(stored, **patch)
            fp = row.get("receipt_fingerprint") or ""
            if "approval_number" not in patch and old_appr and fp and fp.count("|") == 2:
                row["receipt_fingerprint"] = f"{fp}|{old_appr}"
            if json["p_arithmetic_warnings"] is not None:
                kept = [w for w in stored.get("warnings") or [] if not w.startswith(_BALANCE_WARNING_PREFIXES)]
                row["warnings"] = kept + json["p_arithmetic_warnings"]
            stored.update(row)
            self.receipt_items = [r for r in self.receipt_items if r["receipt_id"] != rid]
            self._insert_items(rid, json["p_items"])
            return _FakeResponse(rid)
        return _FakeResponse([])

    def _insert_items(self, receipt_id: int, items: list[dict[str, Any]]) -> None:
        for r in items:
            assert set(r) == _ITEM_KEYS, set(r) ^ _ITEM_KEYS
            self.receipt_items.append(dict(r, receipt_id=receipt_id, id=self.next_item_id))
            self.next_item_id += 1

    def patch(
        self,
        path: str,
        params: dict[str, str] | None = None,
        json: Any = None,
        headers: dict[str, str] | None = None,
    ) -> _FakeResponse:
        params = params or {}
        self.calls.append(("PATCH", path, {"params": params, "json": json}))
        if path.startswith("/catalog_"):
            assert "org_id" in params or "id" in params, (path, params)
            hits = [r for r in self._catalog(path) if self._receipt_matches(r, params)]
            for r in hits:
                r.update(json)
            return _FakeResponse(hits)
        if path == "/receipts":
            # return=representation: only the rows this PATCH changed come back
            hits = [r for r in self.receipts if self._receipt_matches(r, params)]
            for r in hits:
                r.update(json)
            return _FakeResponse(hits)
        return _FakeResponse([])

    def delete(
        self,
        path: str,
        params: dict[str, str] | None = None,
        headers: dict[str, str] | None = None,
    ) -> _FakeResponse:
        params = params or {}
        self.calls.append(("DELETE", path, params))
        if path == "/catalog_items":
            assert "org_id" in params, params
            self.items = [r for r in self.items if not self._receipt_matches(r, params)]
        return _FakeResponse(None)


class TestStoragePaths(unittest.TestCase):
    def test_client_chosen_extensions_never_reach_the_object_path(self) -> None:
        h = "a" * 64
        for name in ("x.html", "x.jpg?v=1", "x.JPG#frag", "../../x.svg", "noext", ""):
            path = SupabaseStorageStore.build_object_path(file_hash=h, filename=name, user_id="u1")
            self.assertTrue(path.endswith(f"{h[:16]}.bin"), (name, path))
        self.assertTrue(SupabaseStorageStore.build_object_path(file_hash=h, filename="a.PDF", user_id="u1").endswith(".pdf"))

    def test_signed_url_refuses_paths_that_leave_the_receipt_folder(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", client=fake)
        for bad in ("../other/x.jpg", "u1/../../x.jpg", "u1/x.jpg?download=1", "u1/x.jpg#a", "u1\\x.jpg"):
            with self.assertRaises(ValueError, msg=bad):
                store.create_signed_url(bad)


def _row(org_id: int | None, confirm_count: int = 1, **cols: Any) -> dict[str, Any]:
    return {"id": 0, "org_id": org_id, "confirm_count": confirm_count, "updated_at": "2026-12-06T00:00:00+00:00", **cols}


class TestCatalogOrgScope(unittest.TestCase):
    """Global seeds (org_id None) under one org's own rows; org 2 is someone else."""

    BIZ = "220-81-62517"

    def _fake(self) -> _FakeHttpClient:
        fake = _FakeHttpClient()
        b = self.BIZ
        fake.merchants = [
            _row(None, 9, business_number=b, canonical_name="시드점"),
            _row(1, 1, business_number=b, canonical_name="우리점"),
            _row(2, 99, business_number=b, canonical_name="남의점"),
            _row(None, 5, business_number=b, canonical_name="함께점"),
            _row(1, 1, business_number=b, canonical_name="함께점"),
        ]
        item = dict(business_number=b, barcode="8801111111111")
        fake.items = [
            _row(None, 9, canonical_name="시드우유", unit_price=900, **item),
            _row(2, 99, canonical_name="남의우유", unit_price=1, **item),
            _row(1, 1, canonical_name="우리우유", unit_price=1100, **item),
            _row(None, 1, business_number=b, barcode="", canonical_name="빵", unit_price=2000),
            _row(1, 1, business_number=b, barcode="", canonical_name="빵", unit_price=None),
            _row(None, 1, business_number=b, barcode="", canonical_name="한번", unit_price=1),
        ]
        for i, r in enumerate(fake.items, 1):
            r["id"] = i
        fake.aliases = [
            _row(None, 4, business_number=b, raw_text="우유우", canonical_name="시드우유"),
            _row(1, 1, business_number="", raw_text="우유우", canonical_name="우리우유"),
            _row(2, 1, business_number=b, raw_text="우유우", canonical_name="남의우유"),
            _row(None, 3, business_number=b, raw_text="빵빵", canonical_name="빵"),
            _row(1, 1, business_number=b, raw_text="빵빵", canonical_name="빵"),
        ]
        for i, r in enumerate(fake.aliases, 1):
            r["id"] = i
        return fake

    def _store(self, fake: _FakeHttpClient, org_id: int | None) -> SupabaseCatalogStore:
        return SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=org_id)

    def test_org_rows_come_first_and_the_seed_confirmations_are_added(self) -> None:
        store = self._store(self._fake(), 1)
        self.assertEqual(
            [(m.canonical_name, m.confirm_count) for m in store.list_merchants(self.BIZ)],
            [("우리점", 1), ("함께점", 6), ("시드점", 9)],
        )
        first = store.get_merchant(self.BIZ)
        assert first is not None
        self.assertEqual(first.canonical_name, "우리점")
        hit = store.find_by_barcode("8801111111111")
        assert hit is not None
        self.assertEqual(hit.canonical_name, "우리우유")  # over a seed confirmed nine times
        items = store.list_merchant_items(self.BIZ)
        self.assertEqual(
            [(e.canonical_name, e.confirm_count, e.unit_price) for e in items],
            [("우리우유", 1, 1100), ("빵", 2, 2000), ("시드우유", 9, 900), ("한번", 1, 1)],  # no price of our own: the seed's
        )

    def test_global_items_add_the_org_and_the_seed_before_the_minimum(self) -> None:
        store = self._store(self._fake(), 1)
        # 빵 reaches 2 only together; 우리우유 and 한번 were confirmed once; 남의우유 is another org's
        self.assertEqual([(e.canonical_name, e.confirm_count) for e in store.list_global_items(2)], [("빵", 2), ("시드우유", 9)])
        self.assertEqual(
            [e.canonical_name for e in store.list_global_items(1)], ["빵", "우리우유", "시드우유", "한번"]
        )

    def test_a_barcode_hit_adds_up_the_org_and_the_seed_like_every_other_read(self) -> None:
        fake = self._fake()
        key = dict(business_number=self.BIZ, barcode="8802222222222", canonical_name="우유")
        fake.items = [_row(None, 9, id=1, unit_price=900, **key), _row(1, 1, id=2, unit_price=None, **key)]
        hit = self._store(fake, 1).find_by_barcode("8802222222222")
        assert hit is not None
        self.assertEqual((hit.confirm_count, hit.unit_price), (10, 900))
        self.assertIsNone(self._store(fake, 1).find_by_barcode("0000000000000"))

    def test_global_items_use_the_orgs_price(self) -> None:
        fake = self._fake()
        fake.items.append(_row(1, 2, id=50, business_number="999", barcode="", canonical_name="시드우유", unit_price=1500))
        # A second place where our row has no price: the seed's 100 fills that row but is not one of our prices
        fake.items.append(_row(None, 1, id=51, business_number="888", barcode="", canonical_name="시드우유", unit_price=100))
        fake.items.append(_row(1, 1, id=52, business_number="888", barcode="", canonical_name="시드우유", unit_price=None))
        entry = next(e for e in self._store(fake, 1).list_global_items(2) if e.canonical_name == "시드우유")
        self.assertEqual((entry.unit_price, entry.confirm_count), (1500, 13))

    def test_an_org_alias_wins_over_a_seeds_and_the_same_answer_adds_up(self) -> None:
        for biz in (self.BIZ, "22O-81-62517"):  # the second is not safe for in.(): the two-query path
            fake = self._fake()
            for r in fake.merchants + fake.items + fake.aliases:
                if r["business_number"] == self.BIZ:
                    r["business_number"] = biz
            store = self._store(fake, 1)
            own = store.find_alias(biz, "우유우")
            assert own is not None
            self.assertEqual((own.canonical_name, own.confirm_count), ("우리우유", 1), biz)  # our generic over the seed's exact
            both = store.find_alias(biz, "빵빵")
            assert both is not None
            self.assertEqual((both.canonical_name, both.confirm_count), ("빵", 4), biz)

    def test_the_orgs_alias_is_not_cut_off_behind_the_seeds(self) -> None:
        fake = self._fake()
        # Both seeds come back before our own row, as PostgREST may return them: the limit has to take in all of them
        fake.aliases = [
            _row(None, 9, business_number=self.BIZ, raw_text="사이", canonical_name="시드사이다"),
            _row(None, 9, business_number="", raw_text="사이", canonical_name="시드사이다"),
            _row(1, 1, business_number="", raw_text="사이", canonical_name="우리사이다"),
        ]
        alias = self._store(fake, 1).find_alias(self.BIZ, "사이")
        assert alias is not None
        self.assertEqual(alias.canonical_name, "우리사이다")

    def test_without_an_org_only_the_seeds_are_read_and_nothing_is_written(self) -> None:
        fake = self._fake()
        store = self._store(fake, None)
        self.assertEqual([m.canonical_name for m in store.list_merchants(self.BIZ)], ["시드점", "함께점"])
        hit = store.find_by_barcode("8801111111111")
        alias = store.find_alias(self.BIZ, "우유우")
        assert hit is not None and alias is not None
        self.assertEqual((hit.canonical_name, alias.canonical_name), ("시드우유", "시드우유"))
        self.assertEqual([e.canonical_name for e in store.list_merchant_items(self.BIZ)], ["시드우유", "빵", "한번"])
        self.assertEqual([(e.canonical_name, e.confirm_count) for e in store.list_global_items(2)], [("시드우유", 9)])
        fake.calls.clear()
        store.upsert_merchant(self.BIZ, "시드점")
        store.upsert_item(business_number=self.BIZ, barcode="", canonical_name="빵", unit_price=1)
        store.upsert_alias(self.BIZ, "빵빵", "빵")
        store.delete_item_by_name(self.BIZ, "한번")
        self.assertEqual(fake.calls, [])

    def test_writes_touch_only_the_orgs_rows(self) -> None:
        fake = self._fake()
        others = [dict(r) for r in fake.merchants + fake.items + fake.aliases if r["org_id"] != 1]
        store = self._store(fake, 1)
        for name in ("시드점", "남의점"):  # a seed's or another org's name becomes a row of our own
            store.upsert_merchant(self.BIZ, name)
        store.upsert_item(business_number=self.BIZ, barcode="", canonical_name="한번", unit_price=3)
        store.upsert_alias(self.BIZ, "우유우", "우리우유")
        store.delete_item_by_name(self.BIZ, "한번")  # ours, confirmed once
        store.delete_item_by_name(self.BIZ, "시드우유")  # a seed: stays
        self.assertEqual([r for r in fake.merchants + fake.items + fake.aliases if r["org_id"] != 1], others)
        self.assertEqual(
            sorted((r["canonical_name"], r["confirm_count"]) for r in fake.merchants if r["org_id"] == 1),
            [("남의점", 1), ("시드점", 1), ("우리점", 1), ("함께점", 1)],
        )
        self.assertEqual([r["canonical_name"] for r in fake.items if r["org_id"] == 1], ["우리우유", "빵"])
        self.assertEqual(len([r for r in fake.aliases if r["org_id"] == 1 and r["business_number"] == self.BIZ]), 2)


class TestSupabaseStore(unittest.TestCase):
    def test_branch_created_concurrently_is_confirmed_not_failed(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        real_get = fake.get
        first = {"done": False}

        def racing_get(path: str, params: dict[str, str] | None = None) -> _FakeResponse:
            # Another client inserts the same branch right after this client's existence check
            resp = real_get(path, params)
            if path == "/catalog_merchants" and not first["done"]:
                first["done"] = True
                fake.merchants.append({
                    "org_id": 1,
                    "business_number": "220-81-62517",
                    "canonical_name": "샘플스토어",
                    "confirm_count": 1,
                    "updated_at": "2026-12-06T00:00:00+00:00",
                })
            return resp

        fake.get = racing_get  # type: ignore[method-assign]
        store.upsert_merchant("220-81-62517", "샘플스토어")
        self.assertEqual([(r["canonical_name"], r["confirm_count"]) for r in fake.merchants], [("샘플스토어", 2)])

    def test_catalog_store_crud_and_confirm_count(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)

        self.assertIsNone(store.get_merchant("220-81-62517"))
        store.upsert_merchant("220-81-62517", "샘플스토어")
        store.upsert_merchant("220-81-62517", "샘플스토어")
        m = store.get_merchant("220-81-62517")
        self.assertIsNotNone(m)
        assert m is not None
        self.assertEqual(m.canonical_name, "샘플스토어")
        self.assertEqual(m.confirm_count, 2)
        # Another branch under the same business number is added, not written over the first
        store.upsert_merchant("220-81-62517", "샘플스토어 2호점")
        names = [(e.canonical_name, e.confirm_count) for e in store.list_merchants("220-81-62517")]
        self.assertEqual(names, [("샘플스토어", 2), ("샘플스토어 2호점", 1)])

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
            representative="홍길동",
            approval_number="00501694",
            transaction_date="2026-12-04 02:30:00",
            subtotal=4545,
            tax=455,
            discount_amount=500,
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
        self.assertEqual(fake.receipts[0]["representative"], "홍길동")
        self.assertEqual(fake.receipts[0]["approval_number"], "00501694")
        self.assertEqual(fake.receipts[0]["discount_amount"], 500)
        self.assertEqual(fake.receipts[0]["receipt_fingerprint"], "2208162517|202612040230|5000|00501694")

        # A rescan that missed the discount (None) keeps the stored one; 0 is a real value and updates
        fake.receipts[0]["discount_amount"] = 1200
        store.update_receipt(rid, ReceiptData(merchant_name="샘플카페", business_number="220-81-62517", total_amount=5000))
        self.assertEqual(fake.receipts[0]["discount_amount"], 1200)
        store.update_receipt(
            rid, ReceiptData(merchant_name="샘플카페", business_number="220-81-62517", total_amount=5000, discount_amount=0)
        )
        self.assertEqual(fake.receipts[0]["discount_amount"], 0)

        # Re-saving a rescan with no items and a garbled 0 total must not mark it balanced
        store.update_receipt(rid, ReceiptData(merchant_name="샘플카페", business_number="220-81-62517", total_amount=0))
        self.assertIs(fake.receipts[0]["is_balanced"], False)

    def test_file_hash_and_semantic_fingerprint(self) -> None:
        raw = b"synthetic-receipt-image-bytes"
        h_bytes = compute_file_hash(raw)
        self.assertEqual(len(h_bytes), 64)

        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "sample.jpg"
            p.write_bytes(raw)
            self.assertEqual(compute_file_hash(p), h_bytes)

        self.assertEqual(
            compute_receipt_fingerprint("220-81-62517", "2026-11-27 오후 02:15:30", 18100),
            "2208162517|202611271415|18100",
        )
        self.assertEqual(
            compute_receipt_fingerprint("220-81-62517", "2026.11.27 오전 12:05", 18100),
            "2208162517|202611270005|18100",
        )
        self.assertEqual(compute_receipt_fingerprint("", "2026-11-27 10:00", 5000), "")
        self.assertEqual(compute_receipt_fingerprint("220-81-62517", "", 5000), "")
        self.assertEqual(compute_receipt_fingerprint("220-81-62517", "2026-11-27", None), "")

    def test_duplicate_detection_and_storage_upload(self) -> None:
        fake = _FakeHttpClient()
        r_store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        s_store = SupabaseStorageStore(
            "https://example.supabase.co",
            "sb_secret_test",
            bucket="receipt-images",
            client=fake,
        )

        img_bytes = b"\xff\xd8\xffsynthetic-jpeg"
        fhash = compute_file_hash(img_bytes)
        obj_path = s_store.upload_receipt_file(
            img_bytes,
            filename="영수증 테스트.jpg",
            file_hash=fhash,
        )
        self.assertTrue(obj_path.startswith("local/"))
        self.assertTrue(obj_path.endswith(f"/{fhash[:16]}.jpg"))
        self.assertIn(f"/object/receipt-images/{obj_path}", fake.objects)
        stored_bytes, stored_headers = fake.objects[f"/object/receipt-images/{obj_path}"]
        self.assertEqual(stored_bytes, img_bytes)
        self.assertEqual(stored_headers["Content-Type"], "image/jpeg")
        self.assertEqual(stored_headers["x-upsert"], "true")

        signed = s_store.create_signed_url(obj_path, expires_in=600)
        self.assertIn("/storage/v1/object/sign/receipt-images/", signed)

        receipt = ReceiptData(
            merchant_name="샘플마트",
            business_number="220-81-62517",
            transaction_date="2026-12-04 10:20:00",
            total_amount=12000,
            file_hash=fhash,
            image_path=obj_path,
        )
        r_store.save_receipt(receipt, source_filename="sample.jpg")

        # 1. Exact file_hash match
        dup1 = r_store.find_duplicate(file_hash=fhash)
        self.assertIsNotNone(dup1)
        assert dup1 is not None
        self.assertEqual(dup1.match_type, "file_hash")
        self.assertEqual(dup1.image_path, obj_path)

        # 2. Different file hash, same transaction fingerprint
        fp = compute_receipt_fingerprint("220-81-62517", "2026-12-04 10:20", 12000)
        dup2 = r_store.find_duplicate(file_hash="different_hash", receipt_fingerprint=fp)
        self.assertIsNotNone(dup2)
        assert dup2 is not None
        self.assertEqual(dup2.match_type, "fingerprint")

        # 3. Different user_id is isolated
        self.assertIsNone(r_store.find_duplicate(file_hash=fhash, user_id="user-other-uuid"))

    def test_upload_refuses_file_changed_after_ocr(self) -> None:
        fake = _FakeHttpClient()
        s_store = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", client=fake)
        with self.assertRaises(ValueError):
            s_store.upload_receipt_file(
                b"edited-bytes", filename="r.png", file_hash=compute_file_hash(b"ocr-bytes")
            )
        self.assertEqual(fake.objects, {})

    def test_engine_learn_refuses_changed_file_before_catalog_write(self) -> None:
        fake = _FakeHttpClient()
        c_store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig()
        eng.catalog_store = c_store
        eng.receipt_store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        eng.storage_store = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", client=fake)
        eng.normalizer = ReceiptNormalizer(c_store)

        receipt = ReceiptData(
            merchant_name="샘플베이커리",
            business_number="220-81-62517",
            items=[LineItem(name="소금빵", quantity=1, unit_price=4000, amount=4000)],
            file_hash=compute_file_hash(b"ocr-bytes"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "r.png"
            path.write_bytes(b"replaced-after-ocr")
            with self.assertRaises(ValueError):
                eng.learn(receipt, source_file=path)
            self.assertIsNone(c_store.get_merchant("220-81-62517"))
            self.assertEqual((fake.receipts, fake.objects), ([], {}))

            # Catalog-only learning (rejected receipt) never uploads, so it is not refused
            self.assertIsNone(eng.learn(receipt, source_file=path, save_receipt=False))
            self.assertIsNotNone(c_store.get_merchant("220-81-62517"))

    def test_engine_learn_skips_duplicate_and_backfills_missing_image(self) -> None:
        fake = _FakeHttpClient()
        c_store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        r_store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        s_store = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", client=fake)

        # Build lightweight engine instance without loading PaddleOCR weights
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig()
        eng.catalog_store = c_store
        eng.receipt_store = r_store
        eng.storage_store = s_store
        eng.normalizer = ReceiptNormalizer(c_store)

        img_bytes = b"fake-png-bytes"
        receipt = ReceiptData(
            merchant_name="샘플베이커리",
            business_number="220-81-62517",
            transaction_date="2026-12-04 09:00",
            total_amount=8000,
            items=[LineItem(name="소금빵", quantity=2, unit_price=4000, amount=8000)],
            file_hash=compute_file_hash(img_bytes),
        )

        # First save without image (simulates SQL-seeded row)
        res1 = eng.learn(receipt, source_filename="bread.png", upload_image=False)
        self.assertIsNotNone(res1)
        assert res1 is not None
        self.assertFalse(res1.is_duplicate)
        self.assertEqual(res1.receipt_id, 1)
        self.assertEqual(res1.image_path, "")
        self.assertEqual(len(fake.receipts), 1)

        # Second save with original file: detected as duplicate, no new row, image backfilled!
        res2 = eng.learn(receipt, source_filename="bread.png", source_file=img_bytes)
        self.assertIsNotNone(res2)
        assert res2 is not None
        self.assertTrue(res2.is_duplicate)
        self.assertTrue(res2.image_backfilled)
        self.assertEqual(res2.receipt_id, 1)
        self.assertTrue(res2.image_path.endswith(".png"))
        self.assertEqual(len(fake.receipts), 1)
        self.assertEqual(fake.receipts[0]["image_path"], res2.image_path)

        # Third save: duplicate and image already exists -> clean skip
        res3 = eng.learn(receipt, source_filename="bread.png", source_file=img_bytes)
        self.assertIsNotNone(res3)
        assert res3 is not None
        self.assertTrue(res3.is_duplicate)
        self.assertFalse(res3.image_backfilled)
        self.assertEqual(len(fake.receipts), 1)

    def test_engine_learn_catalog_only_does_not_store_receipt(self) -> None:
        fake = _FakeHttpClient()
        c_store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig()
        eng.catalog_store = c_store
        eng.receipt_store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        eng.storage_store = None
        eng.normalizer = ReceiptNormalizer(c_store)

        receipt = ReceiptData(
            merchant_name="샘플베이커리",
            business_number="220-81-62517",
            items=[LineItem(name="소금빵", quantity=1, unit_price=4000, amount=4000)],
        )
        self.assertIsNone(eng.learn(receipt, source_filename="bill.png", save_receipt=False))
        self.assertEqual(fake.receipts, [])
        self.assertIsNotNone(c_store.get_merchant("220-81-62517"))

    def test_engine_learn_updates_existing_receipt_and_learns_alias(self) -> None:
        fake = _FakeHttpClient()
        c_store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        r_store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        s_store = SupabaseStorageStore("https://example.supabase.co", "sb_secret_test", client=fake)

        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig()
        eng.catalog_store = c_store
        eng.receipt_store = r_store
        eng.storage_store = s_store
        eng.normalizer = ReceiptNormalizer(c_store)

        img_bytes = b"fake-jpeg-bytes"
        fhash = compute_file_hash(img_bytes)

        # Initial noisy save
        noisy = ReceiptData(
            merchant_name="샘플식딩",
            business_number="220-81-62517",
            transaction_date="2026-12-04 12:00",
            total_amount=12000,
            items=[LineItem(name="쪽비빔만두", quantity=1, unit_price=12000, amount=12000)],
            file_hash=fhash,
        )
        r1 = eng.learn(noisy, source_filename="meal.jpg", upload_image=False)
        assert r1 is not None
        self.assertEqual(r1.receipt_id, 1)

        # Human fixes typos in GUI and clicks "수정 확정 (DB 반영)" -> update_if_duplicate=True
        edited = ReceiptData(
            merchant_name="샘플식당",
            raw_merchant_name="샘플식딩",
            business_number="220-81-62517",
            representative="김철수",
            approval_number="30012345",
            transaction_date="2026-12-04 12:00",
            discount_amount=1000,
            total_amount=12000,
            items=[
                LineItem(
                    name="쫄비빔만두",
                    raw_name="쪽비빔만두",
                    quantity=1,
                    unit_price=12000,
                    amount=12000,
                )
            ],
            file_hash=fhash,
        )
        r2 = eng.learn(
            edited,
            source_filename="meal.jpg",
            source_file=img_bytes,
            update_if_duplicate=True,
        )
        assert r2 is not None
        self.assertTrue(r2.is_duplicate)
        self.assertTrue(r2.updated_existing)
        self.assertTrue(r2.image_backfilled)
        self.assertEqual(len(fake.receipts), 1)
        self.assertEqual(fake.receipts[0]["merchant_name"], "샘플식당")
        self.assertEqual(fake.receipts[0]["representative"], "김철수")
        self.assertEqual(fake.receipts[0]["approval_number"], "30012345")
        self.assertEqual(fake.receipts[0]["discount_amount"], 1000)
        self.assertEqual(len(fake.receipt_items), 1)
        self.assertEqual(fake.receipt_items[0]["name"], "쫄비빔만두")

        # Alias recorded and stale typo removed from catalog_items
        alias = c_store.find_alias("220-81-62517", "쪽비빔만두")
        self.assertIsNotNone(alias)
        assert alias is not None
        self.assertEqual(alias.canonical_name, "쫄비빔만두")
        remaining_names = [e.canonical_name for e in c_store.list_merchant_items("220-81-62517")]
        self.assertEqual(remaining_names, ["쫄비빔만두"])

        # Re-scanned without a representative (OCR missed it) and saved again: the confirmed value stays
        rescan = ReceiptData(
            merchant_name="샘플식당",
            business_number="220-81-62517",
            transaction_date="2026-12-04 12:00",
            total_amount=12000,
            items=[LineItem(name="쫄비빔만두", quantity=1, unit_price=12000, amount=12000)],
            file_hash=fhash,
        )
        eng.learn(rescan, source_filename="meal.jpg", update_if_duplicate=True)
        self.assertEqual(fake.receipts[0]["representative"], "김철수")
        self.assertEqual(fake.receipts[0]["approval_number"], "30012345")

    def _store_with_receipt(self):
        fake = _FakeHttpClient()
        store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        base = ReceiptData(
            merchant_name="샘플카페", business_number="220-81-62517", transaction_date="2026-12-04 02:30:00",
            total_amount=5000, items=[LineItem(name="아메리카노", quantity=1, unit_price=5000, amount=5000)],
        )
        return fake, store, base

    def test_save_receipt_rolls_back_header_when_items_fail(self) -> None:
        fake, store, base = self._store_with_receipt()
        fake.fail_items_post = True
        with self.assertRaises(RuntimeError):
            store.save_receipt(base, source_filename="a.jpg")
        # No item-less header is left behind to be mistaken for a duplicate later
        self.assertEqual(fake.receipts, [])

    def test_update_receipt_keeps_old_items_until_new_ones_are_in(self) -> None:
        fake, store, base = self._store_with_receipt()
        rid = store.save_receipt(base, source_filename="a.jpg")
        other = store.save_receipt(
            ReceiptData(merchant_name="다른곳", business_number="220-81-62517", transaction_date="2026-12-05 10:00:00",
                        total_amount=900, items=[LineItem(name="껌", quantity=1, unit_price=900, amount=900)]),
            source_filename="b.jpg",
        )
        edited = replace(base, items=[LineItem(name="라떼", quantity=1, unit_price=5000, amount=5000)])

        fake.fail_items_post = True
        with self.assertRaises(RuntimeError):
            store.update_receipt(rid, edited)
        self.assertEqual([r["name"] for r in fake.receipt_items if r["receipt_id"] == rid], ["아메리카노"])

        fake.fail_items_post = False
        store.update_receipt(rid, edited)
        self.assertEqual([r["name"] for r in fake.receipt_items if r["receipt_id"] == rid], ["라떼"])
        self.assertEqual([r["name"] for r in fake.receipt_items if r["receipt_id"] == other], ["껌"])

        # Saving with no items removes the old ones
        store.update_receipt(rid, replace(base, items=[]))
        self.assertEqual([r for r in fake.receipt_items if r["receipt_id"] == rid], [])

    def test_update_receipt_balance_uses_subtotal_when_no_total_line(self) -> None:
        fake, store, base = self._store_with_receipt()
        rid = store.save_receipt(base, source_filename="a.jpg")
        sub_only = replace(base, total_amount=None, subtotal=5000)
        store.update_receipt(rid, sub_only)
        self.assertTrue(fake.receipts[0]["is_balanced"])

    def test_update_receipt_twice_replaces_items_each_time(self) -> None:
        fake, store, base = self._store_with_receipt()
        rid = store.save_receipt(base, source_filename="a.jpg")
        other = store.save_receipt(
            replace(base, merchant_name="다른곳", items=[LineItem(name="껌", quantity=1, unit_price=5000, amount=5000)]),
            source_filename="b.jpg",
        )
        for name in ("라떼", "모카"):
            store.update_receipt(rid, replace(base, items=[LineItem(name=name, quantity=1, unit_price=5000, amount=5000)]))
            self.assertEqual([r["name"] for r in fake.receipt_items if r["receipt_id"] == rid], [name])
            self.assertEqual([r["name"] for r in fake.receipt_items if r["receipt_id"] == other], ["껌"])

    def test_update_receipt_drops_stale_balance_warning(self) -> None:
        fake, store, base = self._store_with_receipt()
        unbalanced = replace(
            base,
            items=[LineItem(name="아메리카노", quantity=1, unit_price=4000, amount=4000)],
            validation=ReceiptValidation(
                items_sum=4000, expected_total=5000, diff_amount=1000, is_balanced=False, has_low_confidence=False,
                warnings=["Low blur", "Items sum (4,000) differs from total (5,000) by 1,000."],
            ),
        )
        rid = store.save_receipt(unbalanced, source_filename="a.jpg")
        self.assertFalse(fake.receipts[0]["is_balanced"])

        fixed = replace(unbalanced, items=base.items)  # validation is still the stale OCR-time one
        store.update_receipt(rid, fixed)
        row = fake.receipts[0]
        self.assertTrue(row["is_balanced"])
        self.assertEqual(row["warnings"], ["Low blur"])

    def test_save_receipt_without_validation_computes_balance(self) -> None:
        fake, store, base = self._store_with_receipt()
        store.save_receipt(base, source_filename="a.jpg")
        self.assertTrue(fake.receipts[0]["is_balanced"])
        self.assertEqual(fake.receipts[0]["items_sum"], 5000)

    def test_update_receipt_without_validation_refreshes_arithmetic_warnings_only(self) -> None:
        fake, store, base = self._store_with_receipt()
        rid = store.save_receipt(replace(base, items=[LineItem(name="아메리카노", quantity=1, unit_price=4000, amount=4000)]), source_filename="a.jpg")
        fake.receipts[0]["warnings"].append("Low blur")
        self.assertTrue(any(w.startswith("Items sum (") for w in fake.receipts[0]["warnings"]))
        store.update_receipt(rid, base)  # corrected to 5,000; no validation attached
        self.assertEqual(fake.receipts[0]["warnings"], ["Low blur"])
        self.assertTrue(fake.receipts[0]["is_balanced"])

    def test_save_receipt_drops_stale_balance_warning(self) -> None:
        fake, store, base = self._store_with_receipt()
        stale = ReceiptValidation(
            items_sum=4000, expected_total=5000, diff_amount=1000, is_balanced=False, has_low_confidence=False,
            warnings=["Items sum (4,000) differs from total (5,000) by 1,000.", "Low blur"],
        )
        store.save_receipt(replace(base, validation=stale), source_filename="a.jpg")
        self.assertEqual(fake.receipts[0]["warnings"], ["Low blur"])

    # --- approval-aware fingerprint and the transactional RPCs ---

    _FP3 = "2208162517|202612041200|12000"

    def _engine(self):
        fake = _FakeHttpClient()
        eng = object.__new__(ReceiptOcrEngine)
        eng.config = EngineConfig()
        eng.catalog_store = None
        eng.normalizer = None
        store = SupabaseReceiptStore("https://example.supabase.co", "sb_secret_test", client=fake)
        eng.receipt_store = store
        eng.storage_store = None
        return fake, eng, store

    @staticmethod
    def _sale(approval: str) -> ReceiptData:
        # No file hash: only the fingerprint can match, as for a re-photographed receipt
        return ReceiptData(
            merchant_name="샘플식당", business_number="220-81-62517", transaction_date="2026-12-04 12:00",
            total_amount=12000, approval_number=approval,
            items=[LineItem(name="비빔밥", quantity=1, unit_price=12000, amount=12000)],
        )

    @staticmethod
    def _seed(fake: _FakeHttpClient, approval: str, fp: str) -> None:
        fake.receipts.append(
            {"id": len(fake.receipts) + 1, "user_id": None, "file_hash": "old-hash", "source_filename": "old.jpg",
             "merchant_name": "샘플식당", "business_number": "220-81-62517",
             "transaction_date": "2026-12-04 12:00", "total_amount": 12000, "image_path": "",
             "approval_number": approval, "receipt_fingerprint": fp, "warnings": []}
        )

    def test_same_sale_with_different_approvals_is_not_a_duplicate(self) -> None:
        fake, eng, store = self._engine()
        r1 = eng.learn(self._sale("30011111"), upload_image=False)
        r2 = eng.learn(self._sale("30022222"), upload_image=False)
        assert r1 is not None and r2 is not None
        self.assertFalse(r2.is_duplicate)
        self.assertEqual([r["receipt_fingerprint"] for r in fake.receipts],
                         [f"{self._FP3}|30011111", f"{self._FP3}|30022222"])

    def test_legacy_row_is_matched_and_promoted_by_learn(self) -> None:
        for update in (True, False):
            with self.subTest(update_if_duplicate=update):
                fake, eng, store = self._engine()
                self._seed(fake, "", self._FP3)  # saved before the approval number was read
                res = eng.learn(self._sale("3001-1111"), upload_image=False, update_if_duplicate=update)
                assert res is not None
                self.assertEqual((res.receipt_id, res.duplicate_reason), (1, "fingerprint_legacy"))
                self.assertEqual(len(fake.receipts), 1)
                self.assertEqual(fake.receipts[0]["approval_number"], "3001-1111")
                self.assertEqual(fake.receipts[0]["receipt_fingerprint"], f"{self._FP3}|30011111")
                # Once keyed by its approval, another sale at the same store, minute and total stays apart
                other = compute_receipt_fingerprint("220-81-62517", "2026-12-04 12:00", 12000, "30099999")
                self.assertIsNone(store.find_duplicate(receipt_fingerprint=other))

    def test_row_with_approval_but_old_three_segment_key(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", self._FP3)  # saved after PR #12, before the key included the approval
        same = compute_receipt_fingerprint("220-81-62517", "2026-12-04 12:00", 12000, "30011111")
        dup = store.find_duplicate(receipt_fingerprint=same)
        assert dup is not None
        self.assertEqual(dup.match_type, "fingerprint_legacy")
        other = compute_receipt_fingerprint("220-81-62517", "2026-12-04 12:00", 12000, "30022222")
        self.assertIsNone(store.find_duplicate(receipt_fingerprint=other))

    def test_blank_approval_rescan_matches_and_keeps_stored_approval_in_key(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", f"{self._FP3}|30011111")
        dup = store.find_duplicate(receipt_fingerprint=compute_receipt_fingerprint("220-81-62517", "2026-12-04 12:00", 12000))
        assert dup is not None
        self.assertEqual((dup.receipt_id, dup.match_type), (1, "fingerprint"))
        # OCR missed the approval: the kept approval stays in the key instead of falling back to 3 segments
        store.update_receipt(1, self._sale(""))
        self.assertEqual(fake.receipts[0]["approval_number"], "30011111")
        self.assertEqual(fake.receipts[0]["receipt_fingerprint"], f"{self._FP3}|30011111")

    def test_blank_approval_rescan_is_ambiguous_with_two_sales(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", f"{self._FP3}|30011111")
        self._seed(fake, "30022222", f"{self._FP3}|30022222")
        # Two sales at the same store, minute and total: a key without the approval cannot pick one
        self.assertIsNone(
            store.find_duplicate(receipt_fingerprint=compute_receipt_fingerprint("220-81-62517", "2026-12-04 12:00", 12000))
        )

    def _receipt_calls(self, fake: _FakeHttpClient) -> list[tuple[str, str]]:
        return [(m, p) for m, p, _ in fake.calls if p.startswith(("/receipt", "/rpc/"))]

    def test_failed_rpc_changes_nothing(self) -> None:
        fake, store, base = self._store_with_receipt()
        fake.fail_items_post = True
        with self.assertRaises(RuntimeError):
            store.save_receipt(base, source_filename="a.jpg")
        self.assertEqual((fake.receipts, fake.receipt_items), ([], []))
        self.assertEqual(self._receipt_calls(fake), [("POST", "/rpc/save_receipt_with_items")])

        fake.fail_items_post = False
        rid = store.save_receipt(base, source_filename="a.jpg")
        fake.calls.clear()
        fake.fail_items_post = True
        with self.assertRaises(RuntimeError):
            store.update_receipt(rid, replace(base, merchant_name="바뀐이름", items=[LineItem(name="라떼", amount=5000)]))
        self.assertEqual(fake.receipts[0]["merchant_name"], "샘플카페")
        self.assertEqual([r["name"] for r in fake.receipt_items], ["아메리카노"])
        self.assertEqual(self._receipt_calls(fake), [("POST", "/rpc/update_receipt_with_items")])

    def test_update_without_validation_merges_arithmetic_warnings_in_one_call(self) -> None:
        fake, store, base = self._store_with_receipt()
        rid = store.save_receipt(base, source_filename="a.jpg")
        fake.receipts[0]["warnings"] = ["Low blur", "Total amount could not be detected."]
        fake.calls.clear()
        store.update_receipt(rid, replace(base, items=[LineItem(name="아메리카노", amount=4000)]))
        self.assertEqual(
            fake.receipts[0]["warnings"], ["Low blur", "Items sum (4,000) differs from total (5,000) by 1,000."]
        )
        self.assertEqual(self._receipt_calls(fake), [("POST", "/rpc/update_receipt_with_items")])

    def test_update_of_missing_receipt_raises(self) -> None:
        fake, store, base = self._store_with_receipt()
        with self.assertRaises(RuntimeError):
            store.update_receipt(99, base)
        self.assertEqual((fake.receipts, fake.receipt_items), ([], []))

    def test_backfill_fingerprints_patches_only_changed_rows(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", self._FP3)  # stale: approval not in the key
        self._seed(fake, "30022222", f"{self._FP3}|30022222")  # already current
        self._seed(fake, "", self._FP3)  # no approval: 3 segments is current
        self._seed(fake, "30033333", self._FP3)
        fake.receipts[-1]["user_id"] = "someone-else"  # another user's row is left alone
        self.assertEqual(store.backfill_fingerprints(), 1)
        self.assertEqual([r["receipt_fingerprint"] for r in fake.receipts],
                         [f"{self._FP3}|30011111", f"{self._FP3}|30022222", self._FP3, self._FP3])
        self.assertEqual(store.backfill_fingerprints(), 0)

    def test_blank_approval_rescan_is_ambiguous_with_legacy_and_keyed_rows(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", self._FP3)  # legacy key, approval stored
        self._seed(fake, "30022222", f"{self._FP3}|30022222")
        self.assertIsNone(store.find_duplicate(receipt_fingerprint=self._FP3))
        fake.receipts.pop()
        dup = store.find_duplicate(receipt_fingerprint=self._FP3)
        assert dup is not None
        self.assertEqual((dup.receipt_id, dup.match_type), (1, "fingerprint"))

    def test_skip_does_not_promote_a_row_another_writer_rekeyed(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "", self._FP3)
        real_find = store.find_duplicate
        calls = []

        def racing_find(**kwargs: Any):
            dup = real_find(**kwargs)
            if not calls:
                # Another client saves the row's own approval between this match and the promote
                fake.receipts[0].update(approval_number="30022222", receipt_fingerprint=f"{self._FP3}|30022222")
            calls.append(dup)
            return dup

        store.find_duplicate = racing_find  # type: ignore[method-assign]
        res = eng.learn(self._sale("30011111"), upload_image=False)
        assert res is not None
        self.assertFalse(res.is_duplicate)
        self.assertEqual([(r["approval_number"], r["receipt_fingerprint"]) for r in fake.receipts],
                         [("30022222", f"{self._FP3}|30022222"), ("30011111", f"{self._FP3}|30011111")])

    def test_skip_raises_when_the_refound_row_is_also_rekeyed(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "", self._FP3)  # two blank legacy rows of one store, minute and total
        self._seed(fake, "", self._FP3)
        real_find = store.find_duplicate
        calls = []

        def racing_find(**kwargs: Any):
            dup = real_find(**kwargs)
            # Another client re-keys each matched row before this learn() can promote it
            assert dup is not None
            row = next(r for r in fake.receipts if r["id"] == dup.receipt_id)
            appr = ("30022222", "30033333")[len(calls)]
            row.update(approval_number=appr, receipt_fingerprint=f"{self._FP3}|{appr}")
            calls.append(dup)
            return dup

        store.find_duplicate = racing_find  # type: ignore[method-assign]
        with self.assertRaises(RuntimeError):
            eng.learn(self._sale("30011111"), upload_image=False)
        self.assertEqual(len(calls), 2)
        self.assertEqual([(r["approval_number"], r["image_path"]) for r in fake.receipts],
                         [("30022222", ""), ("30033333", "")])

    def test_backfill_skips_row_changed_since_read(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", self._FP3)
        real_get = fake.get

        def racing_get(path: str, params: dict[str, str] | None = None) -> _FakeResponse:
            resp = real_get(path, params)
            if path == "/receipts":
                fake.receipts[0]["receipt_fingerprint"] = "written-concurrently"
            return resp

        fake.get = racing_get  # type: ignore[method-assign]
        self.assertEqual(store.backfill_fingerprints(), 0)
        self.assertEqual(fake.receipts[0]["receipt_fingerprint"], "written-concurrently")

    def test_backfill_pages_through_all_rows(self) -> None:
        # Page size equal to, then above, the server's max rows (a short page is not the last one)
        for page_size in (2, 1000):
            with self.subTest(page_size=page_size):
                fake, eng, store = self._engine()
                for appr in ("30011111", "30022222", "30033333", "30044444", "30055555"):
                    self._seed(fake, appr, self._FP3)
                fake.receipts[2]["receipt_fingerprint"] = ""  # never keyed: PATCH filters on receipt_fingerprint=eq.
                fake.max_rows = 2
                with mock.patch.object(supabase_store, "_BACKFILL_PAGE_SIZE", page_size, create=True):
                    self.assertEqual(store.backfill_fingerprints(), 5)
                    self.assertEqual(store.backfill_fingerprints(), 0)
                self.assertEqual([r["receipt_fingerprint"] for r in fake.receipts],
                                 [f"{self._FP3}|{r['approval_number']}" for r in fake.receipts])

    def test_item_typo_cleanup_only_removes_single_confirmed_entries(self) -> None:
        from engine.catalog import SQLiteCatalogStore

        fake = _FakeHttpClient()
        stores = [
            SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1),
            SQLiteCatalogStore(":memory:"),
        ]
        for st in stores:
            for _ in range(3):
                st.upsert_item(business_number="220-81-62517", barcode="", canonical_name="아메리카노", unit_price=4500)
            st.upsert_item(business_number="220-81-62517", barcode="", canonical_name="아메리카", unit_price=4500)
            st.delete_item_by_name("220-81-62517", "아메리카노")  # confirmed 3 times: stays
            st.delete_item_by_name("220-81-62517", "아메리카")  # typo seen once: removed
            names = [e.canonical_name for e in st.list_merchant_items("220-81-62517")]
            self.assertEqual(names, ["아메리카노"], type(st).__name__)

    def test_item_and_alias_created_concurrently_recover_from_409(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        real_get = fake.get
        raced = {"item": False, "alias": False}

        def racing_get(path: str, params: dict[str, str] | None = None) -> _FakeResponse:
            resp = real_get(path, params)
            if path == "/catalog_items" and not raced["item"]:
                raced["item"] = True
                fake.items.append(
                    {"id": 1, "org_id": 1, "business_number": "220-81-62517", "barcode": "", "canonical_name": "라떼",
                     "unit_price": 5000, "confirm_count": 1, "updated_at": "2026-12-06T00:00:00+00:00"}
                )
            elif path == "/catalog_aliases" and not raced["alias"]:
                raced["alias"] = True
                fake.aliases.append(
                    {"id": 1, "org_id": 1, "business_number": "220-81-62517", "raw_text": "라데", "canonical_name": "라떼",
                     "confirm_count": 1, "updated_at": "2026-12-06T00:00:00+00:00"}
                )
            return resp

        fake.get = racing_get  # type: ignore[method-assign]
        store.upsert_item(business_number="220-81-62517", barcode="", canonical_name="라떼", unit_price=5000)
        store.upsert_alias("220-81-62517", "라데", "라떼")
        self.assertEqual(fake.items[0]["confirm_count"], 2)
        self.assertEqual(fake.aliases[0]["confirm_count"], 2)

    def test_find_alias_fetches_merchant_and_global_in_one_call(self) -> None:
        fake = _FakeHttpClient()
        store = SupabaseCatalogStore("https://example.supabase.co", "sb_secret_test", client=fake, org_id=1)
        store.upsert_alias("", "아메리카", "글로벌아메리카노")
        store.upsert_alias("220-81-62517", "아메리카", "매장아메리카노")
        fake.calls.clear()

        hit = store.find_alias("220-81-62517", "아메리카")
        assert hit is not None
        self.assertEqual(hit.canonical_name, "매장아메리카노")
        self.assertEqual(len(fake.calls), 1)

        fake.calls.clear()
        fallback = store.find_alias("111-22-33333", "아메리카")
        assert fallback is not None
        self.assertEqual(fallback.canonical_name, "글로벌아메리카노")
        self.assertEqual(len(fake.calls), 1)

    def test_update_receipt_treats_hyphen_approval_as_blank(self) -> None:
        fake, eng, store = self._engine()
        self._seed(fake, "30011111", f"{self._FP3}|30011111")
        store.update_receipt(1, self._sale("-"))
        self.assertEqual(fake.receipts[0]["approval_number"], "30011111")
        self.assertEqual(fake.receipts[0]["receipt_fingerprint"], f"{self._FP3}|30011111")


if __name__ == "__main__":
    unittest.main()
