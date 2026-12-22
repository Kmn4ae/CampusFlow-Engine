from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
import sqlite3
import threading
from typing import Protocol, runtime_checkable


@dataclass(slots=True)
class MerchantEntry:
    business_number: str
    canonical_name: str
    confirm_count: int = 1
    updated_at: str = ""


@dataclass(slots=True)
class CatalogItemEntry:
    business_number: str
    barcode: str
    canonical_name: str
    unit_price: int | None
    confirm_count: int = 1
    updated_at: str = ""


@dataclass(slots=True)
class AliasEntry:
    business_number: str
    raw_text: str
    canonical_name: str
    confirm_count: int = 1
    updated_at: str = ""


@runtime_checkable
class CatalogStore(Protocol):
    """Abstract catalog persistence interface (SQLite local / Supabase SaaS compatible)."""

    def get_merchant(self, business_number: str) -> MerchantEntry | None: ...

    def list_merchants(self, business_number: str) -> list[MerchantEntry]: ...

    def upsert_merchant(self, business_number: str, canonical_name: str) -> None: ...

    def find_by_barcode(self, barcode: str) -> CatalogItemEntry | None: ...

    def list_merchant_items(self, business_number: str) -> list[CatalogItemEntry]: ...

    def list_global_items(self, min_confirm_count: int = 2) -> list[CatalogItemEntry]: ...

    def upsert_item(
        self,
        *,
        business_number: str,
        barcode: str,
        canonical_name: str,
        unit_price: int | None,
    ) -> None: ...

    def delete_item_by_name(self, business_number: str, canonical_name: str) -> bool: ...

    def find_alias(self, business_number: str, raw_text: str) -> AliasEntry | None: ...

    def upsert_alias(
        self,
        business_number: str,
        raw_text: str,
        canonical_name: str,
    ) -> None: ...


def _utc_now_iso() -> str:
    # Microseconds: which reviewer decision came last is decided by these timestamps
    return datetime.now(timezone.utc).isoformat(timespec="microseconds")


_MERCHANTS_DDL = """
    CREATE TABLE {if_not_exists}catalog_merchants (
        business_number TEXT NOT NULL,
        canonical_name TEXT NOT NULL,
        confirm_count INTEGER NOT NULL DEFAULT 1,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (business_number, canonical_name)
    )
"""


class SQLiteCatalogStore:
    """Zero-dependency local SQLite catalog store using a Supabase/Postgres-compatible schema."""

    def __init__(self, db_path: str | Path = "~/.campusflow/catalog.db") -> None:
        self.db_path = Path(db_path).expanduser() if str(db_path) != ":memory:" else None
        if self.db_path is not None:
            self.db_path.parent.mkdir(parents=True, exist_ok=True)
            self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        else:
            self._conn = sqlite3.connect(":memory:", check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._lock = threading.Lock()
        self._init_schema()

    def _init_schema(self) -> None:
        with self._lock, self._conn:
            # One business number covers many branches (e.g. 이마트), so a store is keyed by both
            self._conn.execute(_MERCHANTS_DDL.format(if_not_exists="IF NOT EXISTS "))
            pk_cols = [r["name"] for r in self._conn.execute("PRAGMA table_info(catalog_merchants)") if r["pk"]]
            if pk_cols == ["business_number"]:
                self._migrate_merchants_schema()
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS catalog_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    business_number TEXT NOT NULL DEFAULT '',
                    barcode TEXT NOT NULL DEFAULT '',
                    canonical_name TEXT NOT NULL,
                    unit_price INTEGER,
                    confirm_count INTEGER NOT NULL DEFAULT 1,
                    updated_at TEXT NOT NULL,
                    UNIQUE(business_number, barcode, canonical_name)
                )
                """
            )
            self._conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_catalog_items_biz ON catalog_items(business_number)"
            )
            self._conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_catalog_items_barcode ON catalog_items(barcode)"
            )
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS catalog_aliases (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    business_number TEXT NOT NULL DEFAULT '',
                    raw_text TEXT NOT NULL,
                    canonical_name TEXT NOT NULL,
                    confirm_count INTEGER NOT NULL DEFAULT 1,
                    updated_at TEXT NOT NULL,
                    UNIQUE(business_number, raw_text)
                )
                """
            )
            self._conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_catalog_aliases_raw ON catalog_aliases(raw_text)"
            )

    def _migrate_merchants_schema(self) -> None:
        """Migrate a database created before branch support (single PK on business_number)."""
        # A database created before branches were supported: one name per business number.
        # sqlite3 autocommits DDL, so open the transaction explicitly: the rename, the new table
        # and the copy then commit together or roll back together.
        self._conn.execute("BEGIN")
        self._conn.execute("ALTER TABLE catalog_merchants RENAME TO catalog_merchants_v1")
        self._conn.execute(_MERCHANTS_DDL.format(if_not_exists=""))
        self._conn.execute(
            """
            INSERT INTO catalog_merchants (business_number, canonical_name, confirm_count, updated_at)
            SELECT business_number, canonical_name, confirm_count, updated_at FROM catalog_merchants_v1
            """
        )
        self._conn.execute("DROP TABLE catalog_merchants_v1")

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def get_merchant(self, business_number: str) -> MerchantEntry | None:
        """The most-confirmed store name for this business number (one of possibly many branches)."""
        merchants = self.list_merchants(business_number)
        return merchants[0] if merchants else None

    def list_merchants(self, business_number: str) -> list[MerchantEntry]:
        """Every store name confirmed under this business number, most confirmed first."""
        biz = business_number.strip()
        if not biz:
            return []
        with self._lock:
            rows = self._conn.execute(
                """
                SELECT business_number, canonical_name, confirm_count, updated_at
                FROM catalog_merchants
                WHERE business_number = ?
                ORDER BY confirm_count DESC, updated_at DESC
                """,
                (biz,),
            ).fetchall()
        return [
            MerchantEntry(
                business_number=r["business_number"],
                canonical_name=r["canonical_name"],
                confirm_count=int(r["confirm_count"]),
                updated_at=r["updated_at"],
            )
            for r in rows
        ]

    def upsert_merchant(self, business_number: str, canonical_name: str) -> None:
        """Confirm a store name: a new branch is added, an existing one gains a confirmation.
        Other branches under the same business number are left untouched."""
        biz = business_number.strip()
        name = canonical_name.strip()
        if not biz or not name:
            return
        with self._lock, self._conn:
            self._conn.execute(
                """
                INSERT INTO catalog_merchants (business_number, canonical_name, confirm_count, updated_at)
                VALUES (?, ?, 1, ?)
                ON CONFLICT (business_number, canonical_name)
                DO UPDATE SET confirm_count = confirm_count + 1, updated_at = excluded.updated_at
                """,
                (biz, name, _utc_now_iso()),
            )

    def find_by_barcode(self, barcode: str) -> CatalogItemEntry | None:
        code = barcode.strip()
        if not code:
            return None
        with self._lock:
            row = self._conn.execute(
                """
                SELECT business_number, barcode, canonical_name, unit_price, confirm_count, updated_at
                FROM catalog_items
                WHERE barcode = ?
                ORDER BY confirm_count DESC, updated_at DESC
                LIMIT 1
                """,
                (code,),
            ).fetchone()
        if row is None:
            return None
        return self._row_to_item(row)

    def list_merchant_items(self, business_number: str) -> list[CatalogItemEntry]:
        biz = business_number.strip()
        if not biz:
            return []
        with self._lock:
            rows = self._conn.execute(
                """
                SELECT business_number, barcode, canonical_name, unit_price, confirm_count, updated_at
                FROM catalog_items
                WHERE business_number = ?
                ORDER BY confirm_count DESC, updated_at DESC
                """,
                (biz,),
            ).fetchall()
        return [self._row_to_item(r) for r in rows]

    def list_global_items(self, min_confirm_count: int = 2) -> list[CatalogItemEntry]:
        with self._lock:
            rows = self._conn.execute(
                """
                SELECT '' AS business_number,
                       '' AS barcode,
                       canonical_name,
                       CAST(ROUND(AVG(unit_price)) AS INTEGER) AS unit_price,
                       SUM(confirm_count) AS confirm_count,
                       MAX(updated_at) AS updated_at
                FROM catalog_items
                GROUP BY canonical_name
                HAVING SUM(confirm_count) >= ?
                ORDER BY SUM(confirm_count) DESC
                """,
                (min_confirm_count,),
            ).fetchall()
        return [self._row_to_item(r) for r in rows]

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
        with self._lock, self._conn:
            row = self._conn.execute(
                """
                SELECT id, unit_price, confirm_count
                FROM catalog_items
                WHERE business_number = ? AND barcode = ? AND canonical_name = ?
                """,
                (biz, code, name),
            ).fetchone()
            if row is None:
                self._conn.execute(
                    """
                    INSERT INTO catalog_items
                        (business_number, barcode, canonical_name, unit_price, confirm_count, updated_at)
                    VALUES (?, ?, ?, ?, 1, ?)
                    """,
                    (biz, code, name, unit_price, now),
                )
            else:
                new_price = unit_price if unit_price is not None else row["unit_price"]
                self._conn.execute(
                    """
                    UPDATE catalog_items
                    SET unit_price = ?, confirm_count = confirm_count + 1, updated_at = ?
                    WHERE id = ?
                    """,
                    (new_price, now, row["id"]),
                )

    def delete_item_by_name(self, business_number: str, canonical_name: str) -> bool:
        """Delete an item that has only been confirmed once (likely a typo).
        Returns True if a row was deleted, False if the item did not exist or has been confirmed
        more than once (well-confirmed entries are intentionally left untouched)."""
        biz = business_number.strip()
        name = canonical_name.strip()
        if not name:
            return False
        with self._lock, self._conn:
            cursor = self._conn.execute(
                """
                DELETE FROM catalog_items
                WHERE business_number = ? AND canonical_name = ? AND confirm_count = 1
                """,
                (biz, name),
            )
            return cursor.rowcount > 0

    def find_alias(self, business_number: str, raw_text: str) -> AliasEntry | None:
        raw = raw_text.strip()
        if not raw:
            return None
        biz = business_number.strip()
        with self._lock:
            if biz:
                row = self._conn.execute(
                    """
                    SELECT business_number, raw_text, canonical_name, confirm_count, updated_at
                    FROM catalog_aliases
                    WHERE business_number = ? AND raw_text = ?
                    LIMIT 1
                    """,
                    (biz, raw),
                ).fetchone()
                if row is not None:
                    return self._row_to_alias(row)
            row = self._conn.execute(
                """
                SELECT business_number, raw_text, canonical_name, confirm_count, updated_at
                FROM catalog_aliases
                WHERE business_number = '' AND raw_text = ?
                LIMIT 1
                """,
                (raw,),
            ).fetchone()
        return self._row_to_alias(row) if row is not None else None

    def upsert_alias(
        self,
        business_number: str,
        raw_text: str,
        canonical_name: str,
    ) -> None:
        biz = business_number.strip()
        raw = raw_text.strip()
        name = canonical_name.strip()
        if not raw or not name or raw == name:
            return
        now = _utc_now_iso()
        with self._lock, self._conn:
            row = self._conn.execute(
                """
                SELECT id, canonical_name, confirm_count
                FROM catalog_aliases
                WHERE business_number = ? AND raw_text = ?
                """,
                (biz, raw),
            ).fetchone()
            if row is None:
                self._conn.execute(
                    """
                    INSERT INTO catalog_aliases
                        (business_number, raw_text, canonical_name, confirm_count, updated_at)
                    VALUES (?, ?, ?, 1, ?)
                    """,
                    (biz, raw, name, now),
                )
            else:
                new_count = int(row["confirm_count"]) + 1 if row["canonical_name"] == name else 1
                self._conn.execute(
                    """
                    UPDATE catalog_aliases
                    SET canonical_name = ?, confirm_count = ?, updated_at = ?
                    WHERE id = ?
                    """,
                    (name, new_count, now, row["id"]),
                )

    @staticmethod
    def _row_to_alias(row: sqlite3.Row) -> AliasEntry:
        return AliasEntry(
            business_number=row["business_number"],
            raw_text=row["raw_text"],
            canonical_name=row["canonical_name"],
            confirm_count=int(row["confirm_count"]),
            updated_at=row["updated_at"],
        )

    @staticmethod
    def _row_to_item(row: sqlite3.Row) -> CatalogItemEntry:
        return CatalogItemEntry(
            business_number=row["business_number"],
            barcode=row["barcode"],
            canonical_name=row["canonical_name"],
            unit_price=int(row["unit_price"]) if row["unit_price"] is not None else None,
            confirm_count=int(row["confirm_count"]),
            updated_at=row["updated_at"],
        )
