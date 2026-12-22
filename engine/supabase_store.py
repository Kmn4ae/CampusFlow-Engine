from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import re
from typing import Any

from .catalog import AliasEntry, CatalogItemEntry, MerchantEntry
from .schemas import ReceiptData, balance_warnings, compute_balance, refreshed_warnings

DEFAULT_STORAGE_BUCKET = "receipt-images"

_MIME_BY_EXT = {
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
    ".webp": "image/webp",
    ".heic": "image/heic",
    ".pdf": "application/pdf",
}

_DATE_FP_RE = re.compile(
    r"(20\d{2})\D*(\d{1,2})\D*(\d{1,2})(?:\D+(\d{1,2})\D+(\d{2}))?"
)
_AMPM_RE = re.compile(r"(오전|오후|\bAM\b|\bPM\b)", re.IGNORECASE)
_BACKFILL_PAGE_SIZE = 1000


# Only one org and the null of the global seeds can come back, so this puts the org's rows first
_ORG_FIRST = "org_id.asc.nullslast,confirm_count.desc,updated_at.desc"


def _merge(rows: list[dict[str, Any]], *key: str) -> list[dict[str, Any]]:
    """One row per key from rows that have the org's first: its values win, and the confirmations of an org row and
    its global seed are added up. A price the org never read is taken from the seed."""
    merged: dict[tuple[Any, ...], dict[str, Any]] = {}
    for row in rows:
        first = merged.setdefault(tuple(row.get(c) for c in key), dict(row, confirm_count=0))
        first["confirm_count"] += int(row.get("confirm_count", 1))
        if first.get("unit_price") is None:
            first["unit_price"] = row.get("unit_price")
    return list(merged.values())


def _is_conflict(exc: Exception) -> bool:
    return getattr(getattr(exc, "response", None), "status_code", None) == 409


def _utc_now_iso() -> str:
    # Microseconds: which reviewer decision came last is decided by these timestamps
    return datetime.now(timezone.utc).isoformat(timespec="microseconds")


FILE_CHANGED_MESSAGE = "영수증 파일이 인식 이후 변경되었습니다. 파일을 다시 열어 인식한 뒤 저장해 주세요."
DUPLICATE_RACE_MESSAGE = "Receipt changed concurrently while matching a duplicate; retry this file."


def read_source_bytes(source: str | Path | bytes) -> bytes:
    """Read a receipt file once, so OCR, hashing and upload can all use the same bytes."""
    return bytes(source) if isinstance(source, (bytes, bytearray)) else Path(source).read_bytes()


def compute_file_hash(source: str | Path | bytes) -> str:
    """Compute SHA-256 hex digest of a receipt file path or raw bytes."""
    if isinstance(source, (bytes, bytearray)):
        return hashlib.sha256(source).hexdigest()
    path = Path(source)
    hasher = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def _normalize_approval(approval_number: str | None) -> str:
    # Must match the SQL functions' regexp_replace(coalesce(x, ''), '[[:space:]-]', '', 'g')
    return re.sub(r"[\s-]", "", approval_number or "")


def compute_receipt_fingerprint(
    business_number: str,
    transaction_date: str,
    total_amount: int | None,
    approval_number: str = "",
) -> str:
    """Build deterministic semantic key: '<10-digit-biz>|<YYYYMMDD[HHMM]>|<total>[|<approval>]'.

    Returns '' if any of the first three fields is missing so incomplete receipts do not collide;
    the approval number alone never makes a key.
    """
    biz_digits = re.sub(r"\D", "", business_number or "")
    if len(biz_digits) != 10 or total_amount is None or not (transaction_date or "").strip():
        return ""

    m = _DATE_FP_RE.search(transaction_date)
    if m:
        year, month, day = int(m.group(1)), int(m.group(2)), int(m.group(3))
        if m.group(4) is not None and m.group(5) is not None:
            ampm_m = _AMPM_RE.search(transaction_date)
            ampm = ampm_m.group(1).upper() if ampm_m else ""
            hour, minute = int(m.group(4)), int(m.group(5))
            if ampm in ("오후", "PM") and 1 <= hour < 12:
                hour += 12
            elif ampm in ("오전", "AM") and hour == 12:
                hour = 0
            date_key = f"{year:04d}{month:02d}{day:02d}{hour:02d}{minute:02d}"
        else:
            date_key = f"{year:04d}{month:02d}{day:02d}"
    else:
        digits = re.sub(r"\D", "", transaction_date)
        if len(digits) < 8:
            return ""
        date_key = digits[:12]

    key = f"{biz_digits}|{date_key}|{int(total_amount)}"
    appr = _normalize_approval(approval_number)
    return f"{key}|{appr}" if appr else key


@dataclass(slots=True)
class DuplicateMatch:
    """Existing receipt matched by file_hash or semantic receipt_fingerprint."""

    receipt_id: int
    # "file_hash" | "fingerprint" | "fingerprint_legacy" (row keyed before its approval number joined the key)
    match_type: str
    source_filename: str = ""
    merchant_name: str = ""
    transaction_date: str = ""
    total_amount: int | None = None
    image_path: str = ""
    approval_number: str = ""  # stored raw value; only read for "fingerprint_legacy"


@dataclass(slots=True)
class SaveReceiptResult:
    """Outcome of saving a verified receipt into Supabase DB + Storage."""

    receipt_id: int
    is_duplicate: bool = False
    duplicate_reason: str = ""
    image_path: str = ""
    image_backfilled: bool = False
    updated_existing: bool = False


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


def get_supabase_publishable_key(env_path: str | Path = ".env") -> tuple[str, str] | None:
    """Return (supabase_url, publishable_key) if configured in env or .env, else None."""
    load_dotenv(env_path)
    url = os.environ.get("SUPABASE_URL", "").strip().rstrip("/")
    key = os.environ.get("SUPABASE_PUBLISHABLE_KEY", "").strip()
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
        access_token: str | None = None,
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
                    "Authorization": f"Bearer {access_token or api_key}",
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

    def _delete(
        self,
        table: str,
        params: dict[str, str],
        *,
        prefer: str = "return=minimal",
    ) -> list[dict[str, Any]]:
        resp = self._client.delete(
            f"/{table}",
            params=params,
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

    def _rpc(self, name: str, payload: dict[str, Any]) -> Any:
        resp = self._client.post(f"/rpc/{name}", json=payload)
        resp.raise_for_status()
        return resp.json()


class SupabaseCatalogStore(_PostgrestBase):
    """Supabase-backed CatalogStore implementation (implements engine.catalog.CatalogStore).

    Rows with org_id null are the global seeds; they are only ever read. With org_id set, that organization's rows are
    read on top of the seeds (and win over them) and are the only rows written; without it nothing is written."""

    def __init__(self, url: str, api_key: str, *, org_id: int | None = None, **kwargs: Any) -> None:
        super().__init__(url, api_key, **kwargs)
        self.org_id = org_id

    def _visible(self) -> dict[str, str]:
        """The rows to read. The filter is needed: RLS alone would return every org the caller ever belonged to (or, with
        the secret key, every org)."""
        if self.org_id is None:
            return {"org_id": "is.null"}
        return {"or": f"(org_id.is.null,org_id.eq.{self.org_id})"}

    def get_merchant(self, business_number: str) -> MerchantEntry | None:
        """The first store name of list_merchants() for this business number (one of possibly many branches)."""
        merchants = self.list_merchants(business_number)
        return merchants[0] if merchants else None

    def list_merchants(self, business_number: str) -> list[MerchantEntry]:
        """Every store name confirmed under this business number: the org's first, each group most confirmed first."""
        # shortcut: one response page (Supabase default 1,000 rows); page with Range if a business ever has more branches
        biz = business_number.strip()
        if not biz:
            return []
        rows = self._get(
            "catalog_merchants",
            {
                "select": "business_number,canonical_name,confirm_count,updated_at",
                "business_number": f"eq.{biz}",
                **self._visible(),
                "order": _ORG_FIRST,
            },
        )
        return [
            MerchantEntry(
                business_number=str(r["business_number"]),
                canonical_name=str(r["canonical_name"]),
                confirm_count=int(r.get("confirm_count", 1)),
                updated_at=str(r.get("updated_at", "")),
            )
            for r in _merge(rows, "canonical_name")
        ]

    def upsert_merchant(self, business_number: str, canonical_name: str) -> None:
        """Confirm a store name: a new branch is added, an existing one gains a confirmation.
        Other branches under the same business number are left untouched."""
        biz = business_number.strip()
        name = canonical_name.strip()
        if self.org_id is None or not biz or not name:
            return
        now = _utc_now_iso()
        pair = {"org_id": f"eq.{self.org_id}", "business_number": f"eq.{biz}", "canonical_name": f"eq.{name}"}
        # Look up the exact pair: a listing is one response page and can miss the row
        rows = self._get("catalog_merchants", {"select": "confirm_count", **pair, "limit": "1"})
        if not rows:
            try:
                self._post(
                    "catalog_merchants",
                    {"org_id": self.org_id, "business_number": biz, "canonical_name": name, "confirm_count": 1, "updated_at": now},
                    prefer="return=minimal",
                )
                return
            except Exception as exc:
                # Another client created the same branch between the read and the insert (409 on the
                # unique key): count this as one more confirmation of that row instead of failing.
                if not _is_conflict(exc):
                    raise
                rows = self._get("catalog_merchants", {"select": "confirm_count", **pair, "limit": "1"})
                if not rows:
                    raise
        # TODO: replace this read-then-write increment with a Postgres atomic UPDATE
        # (UPDATE ... SET confirm_count = confirm_count + 1) via _rpc before running multiple
        # API workers; two concurrent requests for the same merchant can both read the same
        # confirm_count and write back the same incremented value, losing one confirmation.
        self._patch(
            "catalog_merchants",
            pair,
            {"confirm_count": int(rows[0].get("confirm_count", 1)) + 1, "updated_at": now},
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
                **self._visible(),
                "order": _ORG_FIRST,
            },
        )
        return self._row_to_item(_merge(rows, "business_number", "canonical_name")[0]) if rows else None

    def list_merchant_items(self, business_number: str) -> list[CatalogItemEntry]:
        biz = business_number.strip()
        if not biz:
            return []
        rows = self._get(
            "catalog_items",
            {
                "select": "business_number,barcode,canonical_name,unit_price,confirm_count,updated_at",
                "business_number": f"eq.{biz}",
                **self._visible(),
                "order": _ORG_FIRST,
            },
        )
        return [self._row_to_item(r) for r in _merge(rows, "barcode", "canonical_name")]

    def list_global_items(self, min_confirm_count: int = 2) -> list[CatalogItemEntry]:
        params = {
            "select": "business_number,barcode,canonical_name,unit_price,confirm_count,updated_at",
            "order": "confirm_count.desc,updated_at.desc",
            "limit": "500",
        }
        if self.org_id is None:
            org_rows: list[dict[str, Any]] = []
            rows = self._get("catalog_items", {**params, "org_id": "is.null", "confirm_count": f"gte.{min_confirm_count}"})
        else:
            # An org row confirmed once can reach the minimum together with its seed: filter after adding them up
            # shortcut: each list is cut at 500 rows before adding up; page them if an org's catalog grows past that
            org_rows = self._get("catalog_items", {**params, "org_id": f"eq.{self.org_id}"})
            rows = org_rows + self._get("catalog_items", {**params, "org_id": "is.null"})
        key = ("business_number", "barcode", "canonical_name")
        own = {tuple(r.get(c) for c in key) for r in org_rows}
        # Aggregate duplicate canonical names across merchants
        grouped: dict[str, list[dict[str, Any]]] = {}
        for r in _merge(rows, *key):
            if r["confirm_count"] >= min_confirm_count:
                grouped.setdefault(str(r["canonical_name"]), []).append(r)

        result: list[tuple[bool, CatalogItemEntry]] = []
        for name, grp in grouped.items():
            mine = own & {tuple(x.get(c) for c in key) for x in grp}
            # The org's own prices when it has any (not one _merge filled in from a seed), else the seeds'
            prices = [int(r["unit_price"]) for r in org_rows if r.get("unit_price") is not None and tuple(r.get(c) for c in key) in mine] or [
                int(x["unit_price"]) for x in grp if x.get("unit_price") is not None
            ]
            avg_price = round(sum(prices) / len(prices)) if prices else None
            latest = max(str(x.get("updated_at", "")) for x in grp)
            entry = CatalogItemEntry(
                business_number="",
                barcode="",
                canonical_name=name,
                unit_price=avg_price,
                confirm_count=sum(x["confirm_count"] for x in grp),
                updated_at=latest,
            )
            result.append((bool(mine), entry))
        # The org's names first (the matcher keeps the first of equally similar names), then the most confirmed
        result.sort(key=lambda pair: (pair[0], pair[1].confirm_count), reverse=True)
        return [entry for _, entry in result]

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
        if self.org_id is None or not name:
            return
        now = _utc_now_iso()
        key = {
            "org_id": f"eq.{self.org_id}",
            "business_number": f"eq.{biz}",
            "barcode": f"eq.{code}",
            "canonical_name": f"eq.{name}",
        }
        existing = self._get("catalog_items", {"select": "id,unit_price,confirm_count", **key, "limit": "1"})
        if not existing:
            try:
                self._post(
                    "catalog_items",
                    {
                        "org_id": self.org_id,
                        "business_number": biz,
                        "barcode": code,
                        "canonical_name": name,
                        "unit_price": unit_price,
                        "confirm_count": 1,
                        "updated_at": now,
                    },
                    prefer="return=minimal",
                )
                return
            except Exception as exc:
                if not _is_conflict(exc):
                    raise
                existing = self._get("catalog_items", {"select": "id,unit_price,confirm_count", **key, "limit": "1"})
                if not existing:
                    raise
        row = existing[0]
        new_price = unit_price if unit_price is not None else row.get("unit_price")
        # TODO: replace with an atomic UPDATE (confirm_count = confirm_count + 1) via _rpc
        # before running multiple API workers to avoid losing confirmations under concurrency.
        self._patch(
            "catalog_items",
            {"id": f"eq.{row['id']}"},
            {
                "unit_price": new_price,
                "confirm_count": int(row.get("confirm_count", 1)) + 1,
                "updated_at": now,
            },
        )

    def delete_item_by_name(self, business_number: str, canonical_name: str) -> bool:
        """Delete an item that has only been confirmed once (likely a typo).
        Returns True if a row was deleted, False if the item did not exist or has been confirmed
        more than once (well-confirmed entries are intentionally left untouched)."""
        biz = business_number.strip()
        name = canonical_name.strip()
        if self.org_id is None or not name:
            return False
        rows = self._delete(
            "catalog_items",
            # Only an entry confirmed once is a likely typo; a well-confirmed name stays
            {
                "org_id": f"eq.{self.org_id}",
                "business_number": f"eq.{biz}",
                "canonical_name": f"eq.{name}",
                "confirm_count": "eq.1",
            },
            prefer="return=representation",
        )
        return len(rows) > 0

    def find_alias(self, business_number: str, raw_text: str) -> AliasEntry | None:
        raw = raw_text.strip()
        if not raw:
            return None
        biz = business_number.strip()
        params = {
            "select": "org_id,business_number,raw_text,canonical_name,confirm_count,updated_at",
            "raw_text": f"eq.{raw}",
            **self._visible(),
        }
        # Fetch merchant-scoped and global alias in one round-trip when biz is safe for PostgREST in.()
        if biz and re.fullmatch(r"[\d-]+", biz):
            # At most four rows: merchant and generic (biz ''), each from the org and from the seeds
            rows = self._get("catalog_aliases", {**params, "business_number": f'in.("{biz}","")', "limit": "4"})
        else:
            rows = self._get("catalog_aliases", {**params, "business_number": f"eq.{biz}", "limit": "2"}) if biz else []
            rows += self._get("catalog_aliases", {**params, "business_number": "eq.", "limit": "2"})
        # The org's alias before a seed's, then this merchant's before the generic one
        rows.sort(key=lambda r: (r.get("org_id") is None, r.get("business_number") != biz))
        return self._row_to_alias(_merge(rows, "business_number", "canonical_name")[0]) if rows else None

    def upsert_alias(
        self,
        business_number: str,
        raw_text: str,
        canonical_name: str,
    ) -> None:
        biz = business_number.strip()
        raw = raw_text.strip()
        name = canonical_name.strip()
        if self.org_id is None or not raw or not name or raw == name:
            return
        now = _utc_now_iso()
        key = {"org_id": f"eq.{self.org_id}", "business_number": f"eq.{biz}", "raw_text": f"eq.{raw}"}
        existing = self._get("catalog_aliases", {"select": "id,canonical_name,confirm_count", **key, "limit": "1"})
        if not existing:
            try:
                self._post(
                    "catalog_aliases",
                    {
                        "org_id": self.org_id,
                        "business_number": biz,
                        "raw_text": raw,
                        "canonical_name": name,
                        "confirm_count": 1,
                        "updated_at": now,
                    },
                    prefer="return=minimal",
                )
                return
            except Exception as exc:
                if not _is_conflict(exc):
                    raise
                existing = self._get("catalog_aliases", {"select": "id,canonical_name,confirm_count", **key, "limit": "1"})
                if not existing:
                    raise
        row = existing[0]
        new_count = (
            int(row.get("confirm_count", 1)) + 1
            if str(row.get("canonical_name", "")) == name
            else 1
        )
        self._patch(
            "catalog_aliases",
            {"id": f"eq.{row['id']}"},
            {
                "canonical_name": name,
                "confirm_count": new_count,
                "updated_at": now,
            },
        )

    @staticmethod
    def _row_to_alias(row: dict[str, Any]) -> AliasEntry:
        return AliasEntry(
            business_number=str(row.get("business_number", "")),
            raw_text=str(row["raw_text"]),
            canonical_name=str(row["canonical_name"]),
            confirm_count=int(row.get("confirm_count", 1)),
            updated_at=str(row.get("updated_at", "")),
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

    def find_duplicate(
        self,
        *,
        file_hash: str = "",
        receipt_fingerprint: str = "",
        user_id: str | None = None,
    ) -> DuplicateMatch | None:
        """Check whether a receipt already exists by SHA-256 file_hash or semantic fingerprint."""
        user_filter = f"eq.{user_id}" if user_id else "is.null"
        cols = "id,source_filename,merchant_name,transaction_date,total_amount,image_path"

        if file_hash.strip():
            rows = self._get(
                "receipts",
                {
                    "select": cols,
                    "user_id": user_filter,
                    "file_hash": f"eq.{file_hash.strip()}",
                    "limit": "1",
                },
            )
            if rows:
                return self._row_to_dup(rows[0], "file_hash")

        fp = receipt_fingerprint.strip()
        if not fp:
            return None
        # maxsplit: a free-text approval number may itself contain '|'
        segs = fp.split("|", 3)
        if len(segs) == 4:
            rows = self._get(
                "receipts",
                {"select": cols, "user_id": user_filter, "receipt_fingerprint": f"eq.{fp}", "limit": "1"},
            )
            if rows:
                return self._row_to_dup(rows[0], "fingerprint")
            # Same sale stored under the 3-segment key: before PR #12 (no approval) or after it (same approval)
            prefix, appr = "|".join(segs[:3]), segs[3]
            rows = self._get(
                "receipts",
                {"select": cols + ",approval_number", "user_id": user_filter, "receipt_fingerprint": f"eq.{prefix}"},
            )
            for row in rows:
                if _normalize_approval(row.get("approval_number")) in ("", appr):
                    return self._row_to_dup(row, "fingerprint_legacy")
        else:
            # OCR missed the approval number: a stored row of this sale, keyed with or without its approval,
            # matches only if it is the only one; two sales at the same store, minute and total are ambiguous
            candidates = {
                r["id"]: r
                for key in (f"eq.{fp}", f"like.{fp}|*")
                for r in self._get(
                    "receipts", {"select": cols, "user_id": user_filter, "receipt_fingerprint": key, "limit": "2"}
                )
            }
            if len(candidates) == 1:
                return self._row_to_dup(next(iter(candidates.values())), "fingerprint")
        return None

    def list_receipts(self, limit: int = 50, offset: int = 0) -> list[dict[str, Any]]:
        """Newest-first receipt summaries; RLS limits them to the caller's own rows."""
        return self._get(
            "receipts",
            {
                "select": "id,source_filename,merchant_name,business_number,transaction_date,total_amount,"
                "is_balanced,image_path,created_at",
                "order": "id.desc",
                "limit": str(limit),
                "offset": str(offset),
            },
        )

    def get_receipt_with_items(self, receipt_id: int) -> dict[str, Any] | None:
        """Receipt header row plus its "items" (by line_order), or None if absent or not visible."""
        rows = self._get("receipts", {"select": "*,items:receipt_items(*)", "id": f"eq.{receipt_id}", "limit": "1"})
        if not rows:
            return None
        row = rows[0]
        row["items"] = sorted(row["items"], key=lambda i: i.get("line_order") or 0)
        return row

    def delete_receipt(self, receipt_id: int) -> bool:
        """True if a row was deleted (items cascade); False if absent or not visible."""
        return bool(self._delete("receipts", {"id": f"eq.{receipt_id}"}, prefer="return=representation"))

    def update_image_path(self, receipt_id: int, image_path: str) -> None:
        if not image_path.strip():
            return
        self._patch(
            "receipts",
            {"id": f"eq.{receipt_id}"},
            {"image_path": image_path.strip(), "updated_at": _utc_now_iso()},
        )

    def promote_fingerprint(self, dup: DuplicateMatch, approval_number: str, receipt_fingerprint: str) -> bool:
        """Give a row matched as "fingerprint_legacy" the approval number and its 4-segment key.

        Returns False if the row left the state seen at match time (e.g. another writer promoted it first).
        """
        legacy_key = "|".join(receipt_fingerprint.split("|", 3)[:3])
        return bool(
            self._patch(
                "receipts",
                {
                    "id": f"eq.{dup.receipt_id}",
                    "receipt_fingerprint": f"eq.{legacy_key}",
                    "approval_number": f"eq.{dup.approval_number}",
                },
                {"approval_number": approval_number.strip(), "receipt_fingerprint": receipt_fingerprint},
            )
        )

    def backfill_fingerprints(self, user_id: str | None = None) -> int:
        """Recompute stored fingerprints from each row's fields; returns how many rows changed (idempotent)."""
        changed = 0
        last_id = 0
        while True:
            rows = self._get(
                "receipts",
                {
                    "select": "id,business_number,transaction_date,total_amount,approval_number,receipt_fingerprint",
                    "user_id": f"eq.{user_id}" if user_id else "is.null",
                    "id": f"gt.{last_id}",
                    "order": "id.asc",
                    "limit": str(_BACKFILL_PAGE_SIZE),
                },
            )
            # Stop on an empty page, not a short one: the server's max-rows may be below the page size
            if not rows:
                return changed
            for row in rows:
                old_fp = row.get("receipt_fingerprint") or ""
                fp = compute_receipt_fingerprint(
                    row.get("business_number") or "",
                    row.get("transaction_date") or "",
                    row.get("total_amount"),
                    row.get("approval_number") or "",
                )
                # Only if unchanged since the read: a save or edit in between already wrote its own key
                if fp != old_fp and self._patch(
                    "receipts",
                    {"id": f"eq.{row['id']}", "receipt_fingerprint": f"eq.{old_fp}"},
                    {"receipt_fingerprint": fp},
                ):
                    changed += 1
            last_id = int(rows[-1]["id"])

    def update_receipt(
        self,
        receipt_id: int,
        receipt: ReceiptData,
        *,
        source_filename: str | None = None,
        image_path: str | None = None,
    ) -> int:
        """Update an existing receipt header and replace its line items with human-edited values."""
        items_sum, _, _, is_balanced, tax_consistent = compute_balance(receipt)
        fp = compute_receipt_fingerprint(
            receipt.business_number, receipt.transaction_date, receipt.total_amount, receipt.approval_number
        )

        patch_payload: dict[str, Any] = {
            "merchant_name": receipt.merchant_name,
            "business_number": receipt.business_number,
            "transaction_date": receipt.transaction_date,
            "receipt_fingerprint": fp,
            "subtotal": receipt.subtotal,
            "tax": receipt.tax,
            "total_amount": receipt.total_amount,
            "items_sum": items_sum,
            "is_balanced": is_balanced,
            "tax_consistent": tax_consistent,
            "updated_at": _utc_now_iso(),
        }
        # Stored warnings must follow the new arithmetic, or an old "Items sum (" mismatch outlives the fix
        arithmetic_warnings = None
        if receipt.validation:
            patch_payload["warnings"] = refreshed_warnings(receipt, receipt.validation.warnings)
            patch_payload["business_number_valid"] = receipt.validation.business_number_valid
        else:
            # The SQL function swaps these into the stored warnings by prefix: keep its prefix list in sync
            # with schemas._BALANCE_WARNING_PREFIXES
            arithmetic_warnings = balance_warnings(receipt)
        # A re-scan often misses these (many receipts print no representative): a blank never
        # overwrites a value already confirmed on this receipt
        rep = receipt.representative.strip()
        if rep:
            patch_payload["representative"] = rep
        # A placeholder like "-" normalizes to "" in the fingerprint, so treat it as blank too
        if _normalize_approval(receipt.approval_number):
            patch_payload["approval_number"] = receipt.approval_number.strip()
        # A rescan that misses the discount (None) keeps the stored one; 0 is a real value and updates
        if receipt.discount_amount is not None:
            patch_payload["discount_amount"] = receipt.discount_amount
        if source_filename is not None and source_filename.strip():
            patch_payload["source_filename"] = source_filename.strip()
        if image_path is not None and image_path.strip():
            patch_payload["image_path"] = image_path.strip()

        # One transaction: header, warnings and items change together or not at all
        self._rpc(
            "update_receipt_with_items",
            {
                "p_receipt_id": receipt_id,
                "p_patch": patch_payload,
                "p_items": self._item_rows(receipt),
                "p_arithmetic_warnings": arithmetic_warnings,
            },
        )
        return receipt_id

    def save_receipt(
        self,
        receipt: ReceiptData,
        *,
        source_filename: str = "",
        user_id: str | None = None,
        file_hash: str | None = None,
        image_path: str | None = None,
    ) -> int:
        val = receipt.validation
        items_sum, _, _, is_balanced, tax_consistent = compute_balance(receipt)
        resolved_hash = (file_hash if file_hash is not None else receipt.file_hash).strip()
        resolved_fp = compute_receipt_fingerprint(
            receipt.business_number, receipt.transaction_date, receipt.total_amount, receipt.approval_number
        )
        resolved_img = (image_path if image_path is not None else receipt.image_path).strip()

        payload: dict[str, Any] = {
            "user_id": user_id,
            "source_filename": source_filename,
            "file_hash": resolved_hash,
            "receipt_fingerprint": resolved_fp,
            "image_path": resolved_img,
            "merchant_name": receipt.merchant_name,
            "business_number": receipt.business_number,
            "representative": receipt.representative.strip(),
            "approval_number": receipt.approval_number.strip(),
            "transaction_date": receipt.transaction_date,
            "subtotal": receipt.subtotal,
            "tax": receipt.tax,
            "discount_amount": receipt.discount_amount,
            "total_amount": receipt.total_amount,
            "items_sum": items_sum,
            "is_balanced": is_balanced,
            "business_number_valid": val.business_number_valid if val else None,
            "tax_consistent": tax_consistent,
            "blur_score": val.blur_score if val else None,
            "warnings": refreshed_warnings(receipt, val.warnings if val else []),
            "updated_at": _utc_now_iso(),
        }
        # One transaction: no header without its items, which would later be seen as a duplicate
        return int(self._rpc("save_receipt_with_items", {"p_receipt": payload, "p_items": self._item_rows(receipt)}))

    @staticmethod
    def _item_rows(receipt: ReceiptData) -> list[dict[str, Any]]:
        return [
            {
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

    @staticmethod
    def _row_to_dup(row: dict[str, Any], match_type: str) -> DuplicateMatch:
        return DuplicateMatch(
            receipt_id=int(row["id"]),
            match_type=match_type,
            source_filename=str(row.get("source_filename", "")),
            merchant_name=str(row.get("merchant_name", "")),
            transaction_date=str(row.get("transaction_date", "")),
            total_amount=int(row["total_amount"]) if row.get("total_amount") is not None else None,
            image_path=str(row.get("image_path", "")),
            approval_number=str(row.get("approval_number", "")),
        )


class SupabaseStorageStore:
    """Lightweight Supabase Storage REST client using httpx for original receipt archival."""

    def __init__(
        self,
        url: str,
        api_key: str,
        *,
        access_token: str | None = None,
        bucket: str | None = None,
        timeout: float = 30.0,
        client: Any = None,
    ) -> None:
        self.project_url = url.rstrip("/")
        self.base_url = f"{self.project_url}/storage/v1"
        self.api_key = api_key
        self.bucket = (
            bucket
            or os.environ.get("SUPABASE_STORAGE_BUCKET", "").strip()
            or DEFAULT_STORAGE_BUCKET
        )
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
                    "Authorization": f"Bearer {access_token or api_key}",
                },
            )

    def close(self) -> None:
        if self._owns_client and hasattr(self._client, "close"):
            self._client.close()

    @staticmethod
    def _detect_ext_and_mime(filename: str) -> tuple[str, str]:
        ext = Path(filename).suffix.lower() if filename else ""
        if ext in _MIME_BY_EXT:
            return ext, _MIME_BY_EXT[ext]
        # Anything else (".html", ".jpg?x=1", client-chosen names) is stored as opaque bytes: the extension ends up in the object path
        return ".bin", "application/octet-stream"

    @classmethod
    def build_object_path(
        cls,
        *,
        file_hash: str,
        filename: str = "",
        user_id: str | None = None,
        now: datetime | None = None,
    ) -> str:
        """Build deterministic ASCII-safe path: '<user_id|local>/<YYYY>/<MM>/<hash16><ext>'."""
        ext, _ = cls._detect_ext_and_mime(filename)
        ts = now or datetime.now(timezone.utc)
        owner = (user_id or "local").strip().strip("/")
        short_hash = file_hash[:16]
        return f"{owner}/{ts.year:04d}/{ts.month:02d}/{short_hash}{ext}"

    def upload_receipt_file(
        self,
        source: str | Path | bytes,
        *,
        filename: str = "",
        file_hash: str = "",
        user_id: str | None = None,
        bucket: str | None = None,
        upsert: bool = True,
    ) -> str:
        """Upload raw receipt image/PDF to private Supabase Storage and return object_path."""
        if isinstance(source, (bytes, bytearray)):
            raw_bytes = bytes(source)
            resolved_name = filename or "receipt.jpg"
        else:
            path = Path(source)
            raw_bytes = path.read_bytes()
            resolved_name = filename or path.name

        actual_hash = hashlib.sha256(raw_bytes).hexdigest()
        # The hash comes from the OCR'd file; a mismatch means the file changed after review,
        # so the bytes about to be archived were never checked.
        if file_hash.strip() and file_hash.strip() != actual_hash:
            raise ValueError(FILE_CHANGED_MESSAGE)
        resolved_hash = actual_hash
        _, mime = self._detect_ext_and_mime(resolved_name)
        object_path = self.build_object_path(
            file_hash=resolved_hash,
            filename=resolved_name,
            user_id=user_id,
        )
        target_bucket = bucket or self.bucket
        headers = {
            "Content-Type": mime,
            "x-upsert": "true" if upsert else "false",
        }
        resp = self._client.post(
            f"/object/{target_bucket}/{object_path}",
            content=raw_bytes,
            headers=headers,
        )
        resp.raise_for_status()
        return object_path

    def create_signed_url(
        self,
        object_path: str,
        *,
        expires_in: int = 3600,
        bucket: str | None = None,
    ) -> str:
        """Generate a temporary signed URL to view a private receipt image."""
        target_bucket = bucket or self.bucket
        clean_path = object_path.lstrip("/")
        # The path is spliced into a URL: a stored value must not climb out of the bucket or add a query/fragment
        if ".." in clean_path.split("/") or any(c in clean_path for c in "?#\\"):
            raise ValueError("Unsafe storage path.")
        resp = self._client.post(
            f"/object/sign/{target_bucket}/{clean_path}",
            json={"expiresIn": int(expires_in)},
        )
        resp.raise_for_status()
        data = resp.json()
        signed_part = str(data.get("signedURL") or data.get("signedUrl") or "")
        if signed_part.startswith("http://") or signed_part.startswith("https://"):
            return signed_part
        return f"{self.base_url}{signed_part}"
