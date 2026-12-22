# Code Review — CampusFlow-Engine

Reviewed by: HW.J  
Branch: HW.J (identical to main at time of review)

---

## Summary

Overall the codebase is well-structured. The separation between `engine/` and `api/` is clean, the Supabase RLS design is thorough, and the receipt parser handles a good range of real-world Korean POS edge cases. The security model (write-only via security definer RPCs, GoTrue token validation, per-user rate limiting) is solid for the current deployment scale.

Three items below need attention before the next production push. The rest are suggestions.

---

## Critical

### 1. Rate limiter is process-local

`api/ratelimit.py` stores counters in the process's own memory. The file already notes this with a `shortcut:` comment, but it means that running more than one uvicorn worker multiplies every user's effective limit by the worker count. For the current single-worker setup this is fine, but it should be tracked as a known limitation so it isn't silently broken when the deployment scales.

**Suggestion:** add a `# TODO: replace with Redis or a Postgres sliding-window function before running multiple workers` comment next to the existing shortcut note, and document it in the README's deployment section.

---

### 2. Read-then-write race in `SupabaseCatalogStore.upsert_merchant`

```python
# shortcut: read-then-write increment can lose a count under concurrent confirmations
self._patch("catalog_merchants", pair, {"confirm_count": int(rows[0].get("confirm_count", 1)) + 1, ...})
```

Two concurrent requests for the same merchant will both read the same `confirm_count`, increment it locally, and write the same value back — so only one confirmation is recorded instead of two. The code already flags this.

**Suggestion:** move the increment into a Postgres function (`UPDATE catalog_merchants SET confirm_count = confirm_count + 1 WHERE ...`) called via `_rpc`, or use PostgREST's `x-http-method-override: PATCH` with a server-side expression. The same pattern applies to `upsert_item` and `upsert_alias`.

---

### 3. `SQLiteCatalogStore` connection is not thread-safe under `run_in_threadpool`

```python
self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
```

`check_same_thread=False` suppresses the safety check but does not add any locking. FastAPI's `run_in_threadpool` can submit multiple synchronous calls to the same store instance concurrently, which will corrupt SQLite's internal state.

**Suggestion:** add a `threading.Lock` around every method that touches `self._conn`, or open a new connection per thread using `threading.local()`. This only affects local development (production uses `SupabaseCatalogStore`), but it causes confusing intermittent test failures.

---

## Minor

### 4. `delete_item_by_name` silently does nothing when `confirm_count > 1`

The DELETE filters on `confirm_count = 1`, which is intentional (don't remove a well-confirmed entry). But the method returns `None` whether it deleted a row or not, so the caller has no way to know whether the deletion was skipped.

**Suggestion:** return `bool` (or the deleted row count) so callers can surface a message to the user: "This item has been confirmed multiple times and cannot be removed."

---

### 5. `get_user_stores` and `get_current_user` both listed as dependencies on the same route

Several routes in `routes.py` explicitly declare both `user: CurrentUser = Depends(get_current_user)` and `stores: UserStores = Depends(get_user_stores)`. Since `get_user_stores` already depends on `get_current_user`, FastAPI deduplicates the GoTrue call, but the duplicate declaration makes the dependency graph harder to read.

**Suggestion:** routes that only need `stores` should drop the explicit `user` dependency and access `user_id` through `stores` if needed, or keep it only where the route actually uses `user` directly.

---

### 6. `_check_pdf_budget` catches all exceptions as 400

```python
except Exception:  # corrupt or hostile file
    raise HTTPException(400, "Unreadable or corrupt file.") from None
```

An `MemoryError` or an unexpected `pdfium` internal error would also become a 400, hiding server-side problems.

**Suggestion:** catch `pdfium.PdfiumError` (and any other library-specific exception) explicitly as 400, and let everything else propagate as a 500.

---

### 7. Missing warning when `compute_receipt_fingerprint` returns empty

When date parsing fails, `compute_receipt_fingerprint` returns `""` and duplicate detection is silently skipped for that receipt. Duplicate receipts can then accumulate undetected.

**Suggestion:** append a warning to `ReceiptData.warnings` (e.g. `"날짜를 파싱하지 못해 중복 감지를 건너뜁니다"`) so operators can spot the issue in the review UI.

---

### 8. `read_form` imported from `api/bank.py` into `api/routes.py`

`bank.py` is a domain router for bank statement imports. `routes.py` imports `read_form` from it for general multipart parsing. This creates an unexpected dependency between two peer modules.

**Suggestion:** move `read_form` (and `MAX_UPLOAD_BYTES` if it stays alongside it) into `api/service.py` or a small `api/utils.py`, then import from there in both routers.

---

### 9. `SQLiteCatalogStore._init_schema` mixes schema creation and migration

The old-schema detection and migration logic sits inside `_init_schema`, making the method hard to test in isolation.

**Suggestion:** extract it into a `_migrate_if_needed` method called from `_init_schema`. This also makes it straightforward to write a targeted test for the migration path without re-running the full schema setup.
