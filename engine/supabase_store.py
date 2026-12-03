from datetime import datetime, timezone
import os
from pathlib import Path
from typing import Any

from .catalog import CatalogItemEntry, MerchantEntry
from .schemas import ReceiptData


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def load_dotenv(env_path: str | Path = ".env") -> dict[str, str]:
    """Minimal .env reader (sets os.environ defaults without overriding existing vars)."""
    loaded: dict[str, str] = {}
    path = Path(env_path)
    if not path.is_file():
        return loaded
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip().strip('"').strip("'")
        if key:
            loaded[key] = val
            os.environ.setdefault(key, val)
    return loaded


def get_supabase_credentials(env_path: str | Path = ".env") -> tuple[str, str] | None:
    """Return (supabase_url, secret_key) if configured in env or .env, else None."""
    load_dotenv(env_path)
    url = os.environ.get("SUPABASE_URL", "").strip().rstrip("/")
    key = (
        os.environ.get("SUPABASE_SECRET_KEY", "").strip()
        or os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "").strip()
    )
    if url and key:
        return url, key
    return None


class _PostgrestBase:
    """Lightweight Supabase PostgREST client using httpx (already installed with PaddlePaddle)."""

    def __init__(
        self,
        url: str,
        api_key: str,
        *,
        timeout: float = 15.0,
        client: Any = None,
    ) -> None:
        self.base_url = url.rstrip("/") + "/rest/v1"
        self.api_key = api_key
        self._owns_client = client is None
        if client is not None:
            self._client = client
        else:
            import httpx

            self._client = httpx.Client(
                base_url=self.base_url,
                timeout=timeout,
                headers={
                    "apikey": api_key,
                    "Authorization": f"Bearer {api_key}",
                    "Content-Type": "application/json",
                },
            )

    def close(self) -> None:
        if self._owns_client and hasattr(self._client, "close"):
            self._client.close()

    def _get(self, table: str, params: dict[str, str]) -> list[dict[str, Any]]:
        resp = self._client.get(f"/{table}", params=params)
        resp.raise_for_status()
        data = resp.json()
        return data if isinstance(data, list) else []

    def _post(
        self,
        table: str,
        payload: dict[str, Any] | list[dict[str, Any]],
        *,
        prefer: str = "return=representation",
    ) -> list[dict[str, Any]]:
        resp = self._client.post(
            f"/{table}",
            json=payload,
            headers={"Prefer": prefer},
        )
        resp.raise_for_status()
        if not resp.content:
            return []
        data = resp.json()
        return data if isinstance(data, list) else [data]

    def _patch(
        self,
        table: str,
        params: dict[str, str],
        payload: dict[str, Any],
    ) -> list[dict[str, Any]]:
        resp = self._client.patch(
            f"/{table}",
            params=params,
            json=payload,
            headers={"Prefer": "return=representation"},
        )
        resp.raise_for_status()
        if not resp.content:
            return []
        data = resp.json()
        return data if isinstance(data, list) else [data]


class SupabaseCatalogStore(_PostgrestBase):
    """Supabase-backed CatalogStore implementation (implements engine.catalog.CatalogStore)."""

    def get_merchant(self, business_number: str) -> MerchantEntry | None:
        biz = business_number.strip()
        if not biz:
            return None
        rows = self._get(
            "catalog_merchants",
            {
                "select": "business_number,canonical_name,confirm_count,updated_at",
                "business_number": f"eq.{biz}",
                "limit": "1",
            },
        )
        if not rows:
            return None
        r = rows[0]
        return MerchantEntry(
            business_number=str(r["business_number"]),
            canonical_name=str(r["canonical_name"]),
            confirm_count=int(r.get("confirm_count", 1)),
            updated_at=str(r.get("updated_at", "")),
        )

    def upsert_merchant(self, business_number: str, canonical_name: str) -> None:
        biz = business_number.strip()
        name = canonical_name.strip()
        if not biz or not name:
            return
        now = _utc_now_iso()
        existing = self.get_merchant(biz)
        if existing is None:
            self._post(
                "catalog_merchants",
                {
                    "business_number": biz,
                    "canonical_name": name,
                    "confirm_count": 1,
                    "updated_at": now,
                },
                prefer="return=minimal",
            )
        else:
            new_count = existing.confirm_count + 1 if existing.canonical_name == name else 1
            self._patch(
                "catalog_merchants",
                {"business_number": f"eq.{biz}"},
                {
                    "canonical_name": name,
                    "confirm_count": new_count,
                    "updated_at": now,
                },
            )

    def find_by_barcode(self, barcode: str) -> CatalogItemEntry | None:
        code = barcode.strip()
        if not code:
            return None
        rows = self._get(
            "catalog_items",
            {
                "select": "business_number,barcode,canonical_name,unit_price,confirm_count,updated_at",
                "barcode": f"eq.{code}",
                "order": "confirm_count.desc,updated_at.desc",
                "limit": "1",
            },
        )
        return self._row_to_item(rows[0]) if rows else None

    def list_merchant_items(self, business_number: str) -> list[CatalogItemEntry]:
        biz = business_number.strip()
        if not biz:
            return []
        rows = self._get(
            "catalog_items",
            {
                "select": "business_number,barcode,canonical_name,unit_price,confirm_count,updated_at",
                "business_number": f"eq.{biz}",
                "order": "confirm_count.desc,updated_at.desc",
            },
        )
        return [self._row_to_item(r) for r in rows]

    def list_global_items(self, min_confirm_count: int = 2) -> list[CatalogItemEntry]:
        rows = self._get(
            "catalog_items",
            {
                "select": "canonical_name,unit_price,confirm_count,updated_at",
                "confirm_count": f"gte.{min_confirm_count}",
                "order": "confirm_count.desc,updated_at.desc",
                "limit": "500",
            },
        )
        # Aggregate duplicate canonical names across merchants
        grouped: dict[str, list[dict[str, Any]]] = {}
        for r in rows:
            grouped.setdefault(str(r["canonical_name"]), []).append(r)

        result: list[CatalogItemEntry] = []
        for name, grp in grouped.items():
            total_conf = sum(int(x.get("confirm_count", 1)) for x in grp)
            if total_conf < min_confirm_count:
                continue
            prices = [int(x["unit_price"]) for x in grp if x.get("unit_price") is not None]
            avg_price = round(sum(prices) / len(prices)) if prices else None
            latest = max(str(x.get("updated_at", "")) for x in grp)
            result.append(
                CatalogItemEntry(
                    business_number="",
                    barcode="",
                    canonical_name=name,
                    unit_price=avg_price,
                    confirm_count=total_conf,
                    updated_at=latest,
                )
            )
        result.sort(key=lambda e: e.confirm_count, reverse=True)
        return result

    def upsert_item(
        self,
        *,
        business_number: str,
        barcode: str,
        canonical_name: str,
        unit_price: int | None,
    ) -> None:
        biz = business_number.strip()
        code = barcode.strip()
        name = canonical_name.strip()
        if not name:
            return
        now = _utc_now_iso()
        existing = self._get(
            "catalog_items",
            {
                "select": "id,unit_price,confirm_count",
                "business_number": f"eq.{biz}",
                "barcode": f"eq.{code}",
                "canonical_name": f"eq.{name}",
                "limit": "1",
            },
        )
        if not existing:
            self._post(
                "catalog_items",
                {
                    "business_number": biz,
                    "barcode": code,
                    "canonical_name": name,
                    "unit_price": unit_price,
                    "confirm_count": 1,
                    "updated_at": now,
                },
                prefer="return=minimal",
            )
        else:
            row = existing[0]
            new_price = unit_price if unit_price is not None else row.get("unit_price")
            self._patch(
                "catalog_items",
                {"id": f"eq.{row['id']}"},
                {
                    "unit_price": new_price,
                    "confirm_count": int(row.get("confirm_count", 1)) + 1,
                    "updated_at": now,
                },
            )

    @staticmethod
    def _row_to_item(row: dict[str, Any]) -> CatalogItemEntry:
        return CatalogItemEntry(
            business_number=str(row.get("business_number", "")),
            barcode=str(row.get("barcode", "")),
            canonical_name=str(row["canonical_name"]),
            unit_price=int(row["unit_price"]) if row.get("unit_price") is not None else None,
            confirm_count=int(row.get("confirm_count", 1)),
            updated_at=str(row.get("updated_at", "")),
        )


class SupabaseReceiptStore(_PostgrestBase):
    """Stores parsed/verified ReceiptData and LineItems into Supabase public.receipts."""

    def save_receipt(
        self,
        receipt: ReceiptData,
        *,
        source_filename: str = "",
        user_id: str | None = None,
    ) -> int:
        val = receipt.validation
        items_sum = val.items_sum if val else sum(it.amount for it in receipt.items)
        payload: dict[str, Any] = {
            "user_id": user_id,
            "source_filename": source_filename,
            "merchant_name": receipt.merchant_name,
            "business_number": receipt.business_number,
            "transaction_date": receipt.transaction_date,
            "subtotal": receipt.subtotal,
            "tax": receipt.tax,
            "total_amount": receipt.total_amount,
            "items_sum": items_sum,
            "is_balanced": bool(val.is_balanced) if val else False,
            "business_number_valid": val.business_number_valid if val else None,
            "tax_consistent": val.tax_consistent if val else None,
            "blur_score": val.blur_score if val else None,
            "warnings": list(val.warnings) if val else [],
            "updated_at": _utc_now_iso(),
        }
        inserted = self._post("receipts", payload)
        receipt_id = int(inserted[0]["id"])

        if receipt.items:
            item_rows = [
                {
                    "receipt_id": receipt_id,
                    "line_order": idx,
                    "name": item.name,
                    "barcode": item.barcode,
                    "quantity": item.quantity,
                    "unit_price": item.unit_price,
                    "amount": item.amount,
                    "confidence": round(item.confidence, 4),
                    "raw_line": item.raw_line,
                }
                for idx, item in enumerate(receipt.items, start=1)
            ]
            self._post("receipt_items", item_rows, prefer="return=minimal")

        return receipt_id
