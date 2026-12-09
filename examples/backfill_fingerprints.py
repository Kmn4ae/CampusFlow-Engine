"""Recompute stored receipt fingerprints after the approval number joined the key (safe to re-run)."""

import argparse

from engine import SupabaseReceiptStore, get_supabase_credentials


def main() -> None:
    parser = argparse.ArgumentParser(description="Backfill receipts.receipt_fingerprint in Supabase.")
    parser.add_argument("--user-id", default=None, help="Only this user's rows (default: rows with no user).")
    args = parser.parse_args()

    creds = get_supabase_credentials()
    if creds is None:
        raise SystemExit("SUPABASE_URL and SUPABASE_SECRET_KEY are not configured (env or .env).")
    store = SupabaseReceiptStore(*creds)
    try:
        print(f"Updated fingerprints: {store.backfill_fingerprints(args.user_id)}")
    finally:
        store.close()


if __name__ == "__main__":
    main()
