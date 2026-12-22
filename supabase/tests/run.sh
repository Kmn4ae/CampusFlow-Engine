#!/usr/bin/env bash
# Runs every *_test.sql and verify/live_check.sql on fresh databases, once built from the migrations and once from
# schema.sql. Exits 1 if anything fails. Point PGHOST, PGPORT and PGUSER (a superuser) at a throw-away Postgres 17.
set -euo pipefail
export LC_ALL=C # byte order: 20261215_evidence.sql has to run before 20261215_evidence_storage.sql
export PGOPTIONS="-c client_min_messages=warning"
cd "$(dirname "$0")"

sql() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }
fresh() { dropdb --if-exists "$1" && createdb "$@"; }

# This script creates databases and roles. supabase_admin exists on every Supabase server and on no plain Postgres.
if [[ -n $(psql -X -At -d postgres -c "select 1 from pg_roles where rolname = 'supabase_admin'") ]]; then
  echo "This is a Supabase server. Use a throw-away Postgres." >&2
  exit 1
fi

fresh cf_migrations
sql -d cf_migrations -f local_supabase_stubs.sql
for m in ../migrations/*.sql; do
  name=$(basename "$m")
  [[ $name < 20261211 ]] && continue # older files predate the organization schema the tests start from
  sql -d cf_migrations -f "$m" >/dev/null || { echo "FAIL migration $name"; exit 1; }
done

fresh cf_schema
sql -d cf_schema -f local_supabase_stubs.sql
sql -d cf_schema -f ../schema.sql >/dev/null || { echo "FAIL schema.sql"; exit 1; }

failed=0
for base in cf_migrations cf_schema; do
  for t in *_test.sql; do
    fresh cf_run -T "$base"
    if out=$(sql -d cf_run -f "$t" 2>&1) && grep -q 'all checks passed' <<<"$out"; then
      echo "ok   $base $t"
    else
      echo "FAIL $base $t"
      tail -n 20 <<<"$out"
      failed=1
    fi
  done
done

# One row per check: t, f, or empty for a row that only reports numbers. Only schema.sql has the older receipt tables.
if live=$(sql -d cf_schema -At -f ../verify/live_check.sql) && [[ -n $live ]] && ! grep -E '^[a-z0-9_]+\|f\|' <<<"$live"; then
  echo "ok   cf_schema live_check.sql"
else
  echo "FAIL cf_schema live_check.sql"
  failed=1
fi

exit "$failed"
