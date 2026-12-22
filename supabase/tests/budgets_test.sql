-- Step 6-3A: budgets (20261225_budgets.sql).
--   1. The tables: no direct writes for signed-in users, nothing for anon, constraints, immutability once approved,
--      lines only of a draft and only whole, never deleted, TRUNCATE refused
--   2. upsert_budget_draft: who may, no session, year state and the 6-1 freeze, every argument rule, version numbers,
--      one draft per year that is replaced in place, a failing call leaves nothing behind
--   3. approve_budget: the 학회장 seat (부학회장 only while it is empty), self-approval allowed, stale screen,
--      supersession of the previous approved version, freeze, states
--   4. get_budget_execution: who may read, NULL without an approved budget, exact numbers for every matching rule
--      (own event line, the common line, unbudgeted, pending revisions as a difference, excluded rows)
--   5. Who reads the tables; the audit log
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261225:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql -f ../migrations/20261218_event_fees.sql -f ../migrations/20261219_refund_engine.sql \
--        -f ../migrations/20261220_pre_step6_hardening.sql -f ../migrations/20261221_rls_initplan_and_indexes.sql \
--        -f ../migrations/20261222_bank_import_order.sql -f ../migrations/20261223_fiscal_year_close_and_handover.sql \
--        -f ../migrations/20261224_settlement_public_view.sql -f ../migrations/20261225_budgets.sql -f budgets_test.sql
-- Fixture: dept-a 2025 closed (8 = 학회장), 2026 open (1 학회장, 2 총무, 3 부학회장, 9 임시 (can_confirm), 10 서기 (no flag)),
-- 2027 pending (6 총무); dept-b 2026 open (4 학회장, 5 총무, 7 부학회장); dept-c 2026 open (5 총무) with a requested close.
-- Ledger rows are inserted directly (as the owner): this file tests what the budget makes of approved rows.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 11) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C');
select private.seed_default_categories(id) from public.organizations;
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf);
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select id, r.name, r.ord, false, false, r.cf
from public.organizations, (values ('임시', 4, true), ('서기', 5, false)) r(name, ord, cf)
where slug = 'dept-a';
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-a' or y.year = 2026;

create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user int) returns void
language sql as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, y.id, r.id, pg_temp.u(p_user), 'operator'
    from public.organizations o
    join public.fiscal_years y on y.org_id = o.id and y.year = p_year
    join public.org_roles r on r.org_id = o.id and r.name = p_role
    where o.slug = p_slug;
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2026, '임시', 9),
       pg_temp.add_member('dept-a', 2026, '서기', 10), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-a', 2025, '학회장', 8),
       pg_temp.add_member('dept-b', 2026, '학회장', 4), pg_temp.add_member('dept-b', 2026, '총무', 5),
       pg_temp.add_member('dept-b', 2026, '부학회장', 7), pg_temp.add_member('dept-c', 2026, '총무', 5);
update public.memberships set created_at = '2026-01-01';

create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;
create function pg_temp.no_session() returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', '', true);
    set local role authenticated;
end $$;
create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id
   where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.cat(p_slug text, p_name text) returns bigint language sql security definer as
$$ select c.id from public.categories c join public.organizations o on o.id = c.org_id
   where o.slug = p_slug and c.name = p_name $$;
create function pg_temp.ev(p_slug text, p_year int, p_name text) returns bigint language sql security definer as
$$ select e.id from public.events e where e.fiscal_year_id = pg_temp.year_id(p_slug, p_year) and e.name = p_name $$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
-- the statement must raise an error whose "sqlstate: message" matches p_like
create function pg_temp.fails(p_sql text, p_like text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        if (sqlstate || ': ' || sqlerrm) not like p_like then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_like;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_like;
end $$;
create function pg_temp.fails_as(p_user int, p_sql text, p_like text) returns void language plpgsql as $$
begin
    perform pg_temp.as_user(p_user);
    perform pg_temp.fails(p_sql, p_like);
    reset role;
end $$;
-- Hash of everything the budget RPCs can touch (rows are never printed)
create function pg_temp.footprint() returns text language sql security definer as $$
    select md5(concat_ws('|',
        (select string_agg(x::text, ',' order by x.id) from public.budgets x),
        (select string_agg(x::text, ',' order by x.id) from public.budget_lines x),
        (select count(*) from public.audit_log)))
$$;
-- run one call as a user, keep its result in a temp table
create temp table res (k text primary key, v bigint);
grant all on res to public;
create function pg_temp.put(p_key text, p_val bigint) returns void language sql as
$$ insert into res values (p_key, p_val) on conflict (k) do update set v = excluded.v $$;
create function pg_temp.get(p_key text) returns bigint language sql as $$ select v from res where k = p_key $$;
-- the draft call with plain arguments
create function pg_temp.lines(p_json text) returns jsonb language sql as $$ select p_json::jsonb $$;

insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, n from public.fiscal_years, (values ('MT'), ('축제')) v(n)
where id = pg_temp.year_id('dept-a', 2026);
insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, 'MT-b' from public.fiscal_years where id = pg_temp.year_id('dept-b', 2026);
insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, 'old-event' from public.fiscal_years where id = pg_temp.year_id('dept-a', 2025);
insert into public.events (org_id, fiscal_year_id, name, hidden)
select org_id, id, '숨긴 행사', true from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);

-- =====================================================================================================================
-- 1. The tables
-- =====================================================================================================================
do $$
declare
    ya bigint := pg_temp.year_id('dept-a', 2026);
    oa bigint;
    b1 bigint; b2 bigint; b3 bigint;
begin
    select id into oa from public.organizations where slug = 'dept-a';
    -- signed-in users cannot write directly (no grant), nor truncate; anon cannot even read
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 1, ''x'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '42501:%');
    perform pg_temp.fails('update public.budgets set title = ''y''', '42501:%');
    perform pg_temp.fails('delete from public.budgets', '42501:%');
    perform pg_temp.fails('truncate public.budgets', '42501:%');
    perform pg_temp.fails('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (1, 1, 1, 1, 1)', '42501:%');
    perform pg_temp.fails('update public.budget_lines set rationale = ''y''', '42501:%');
    perform pg_temp.fails('delete from public.budget_lines', '42501:%');
    perform pg_temp.fails('truncate public.budget_lines', '42501:%');
    reset role;
    set local role anon;
    perform pg_temp.fails('select * from public.budgets', '42501:%');
    perform pg_temp.fails('select * from public.budget_lines', '42501:%');
    reset role;
    perform pg_temp.check((select count(*) from pg_policies where schemaname = 'public' and tablename in ('budgets', 'budget_lines')) = 2
                          and (select count(*) from pg_class where relname in ('budgets', 'budget_lines') and relrowsecurity) = 2,
                          'one policy each, RLS on');

    -- constraints (as the owner)
    -- the year belongs to the org
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 3, ''x'', %L, %L)', (select id from public.organizations where slug = 'dept-b'), ya, pg_temp.u(1), pg_temp.u(1)), '23503:%');
    insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by)
    values (oa, ya, 1, '임시 1', pg_temp.u(1), pg_temp.u(1)) returning id into b1;
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 1, ''dup version'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23505:%budgets_fiscal_year_id_version_no_key%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 2, ''second draft'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23505:%budgets_one_draft%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 0, ''v0'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23514:%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 3, '' '', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23514:%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by) values (%s, %s, 3, %L, %L, %L)', oa, ya, repeat('가', 101), pg_temp.u(1), pg_temp.u(1)), '23514:%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, note, created_by, updated_by) values (%s, %s, 3, ''n'', %L, %L, %L)', oa, ya, repeat('가', 1001), pg_temp.u(1), pg_temp.u(1)), '23514:%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, status, created_by, updated_by) values (%s, %s, 3, ''s'', ''weird'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23514:%');
    -- an approval stamp goes with approved / superseded, and with nothing else
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, status, created_by, updated_by) values (%s, %s, 3, ''a'', ''approved'', %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1)), '23514:%budgets_approval_consistent%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, status, created_by, updated_by, approved_by, approved_at) values (%s, %s, 3, ''d'', ''draft'', %L, %L, %L, now())', oa, ya, pg_temp.u(1), pg_temp.u(1), pg_temp.u(1)), '23514:%budgets_approval_consistent%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, status, created_by, updated_by, approved_by) values (%s, %s, 3, ''a'', ''approved'', %L, %L, %L)', oa, ya, pg_temp.u(1), pg_temp.u(1), pg_temp.u(1)), '23514:%budgets_approval_consistent%');

    -- lines: amounts, FKs, one per (category, event) with NULL = NULL
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, -1)', oa, ya, b1, pg_temp.cat('dept-a', '식비')), '23514:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 100000000001)', oa, ya, b1, pg_temp.cat('dept-a', '식비')), '23514:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw, rationale) values (%s, %s, %s, %s, 1, %L)', oa, ya, b1, pg_temp.cat('dept-a', '식비'), repeat('가', 501)), '23514:%');
    -- a category of another org, an event of another year, a budget of another org/year
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 1)', oa, ya, b1, pg_temp.cat('dept-b', '식비')), '23503:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, event_id, planned_amount_krw) values (%s, %s, %s, %s, %s, 1)', oa, ya, b1, pg_temp.cat('dept-a', '식비'), pg_temp.ev('dept-b', 2026, 'MT-b')), '23503:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, event_id, planned_amount_krw) values (%s, %s, %s, %s, %s, 1)', oa, ya, b1, pg_temp.cat('dept-a', '식비'), pg_temp.ev('dept-a', 2025, 'old-event')), '23503:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 1)', (select id from public.organizations where slug = 'dept-b'), ya, b1, pg_temp.cat('dept-b', '식비')), '23503:%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 1)', oa, pg_temp.year_id('dept-a', 2025), b1, pg_temp.cat('dept-a', '식비')), '23503:%');
    insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw)
    values (oa, ya, b1, pg_temp.cat('dept-a', '식비'), 0);
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 5)', oa, ya, b1, pg_temp.cat('dept-a', '식비')), '23505:%');
    insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, event_id, planned_amount_krw)
    values (oa, ya, b1, pg_temp.cat('dept-a', '식비'), pg_temp.ev('dept-a', 2026, 'MT'), 1);
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, event_id, planned_amount_krw) values (%s, %s, %s, %s, %s, 5)', oa, ya, b1, pg_temp.cat('dept-a', '식비'), pg_temp.ev('dept-a', 2026, 'MT')), '23505:%');

    -- a draft: lines come and go, but are never updated; the budget row itself is never deleted
    delete from public.budget_lines where budget_id = b1 and event_id is not null;
    perform pg_temp.fails('update public.budget_lines set planned_amount_krw = 9', 'P0001:%통째로 바꿉니다%');
    perform pg_temp.fails(format('delete from public.budgets where id = %s', b1), 'P0001:%기록은 수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.budgets cascade', 'P0001:%기록은 수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.budget_lines', 'P0001:%기록은 수정하거나 삭제할 수 없습니다%');
    -- the identity of a budget never changes
    perform pg_temp.fails(format('update public.budgets set version_no = 9 where id = %s', b1), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set fiscal_year_id = %s where id = %s', pg_temp.year_id('dept-a', 2025), b1), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set created_by = %L where id = %s', pg_temp.u(2), b1), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set status = ''superseded'' where id = %s', b1), 'P0001:%임시 예산은 승인으로만%');
    perform pg_temp.fails(format('update public.budgets set approved_by = %L, approved_at = now() where id = %s', pg_temp.u(1), b1), 'P0001:%승인 정보는 승인할 때만%');
    update public.budgets set title = '임시 1 (고침)', note = 'n' where id = b1;
    -- approving may not change the content with it
    perform pg_temp.fails(format('update public.budgets set status = ''approved'', approved_by = %L, approved_at = now(), title = ''바꿔치기'' where id = %s', pg_temp.u(1), b1), 'P0001:%승인하면서 예산 내용을 바꿀 수 없습니다%');
    update public.budgets set status = 'approved', approved_by = pg_temp.u(1), approved_at = now() where id = b1;

    -- approved: nothing changes; lines are frozen; the only move is approved -> superseded
    perform pg_temp.fails(format('update public.budgets set title = ''z'' where id = %s', b1), 'P0001:%승인된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set note = ''z'' where id = %s', b1), 'P0001:%승인된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set status = ''draft'', approved_by = null, approved_at = null where id = %s', b1), 'P0001:%승인된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set status = ''superseded'', title = ''z'' where id = %s', b1), 'P0001:%승인된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set status = ''superseded'', approved_at = approved_at + interval ''1 second'' where id = %s', b1), 'P0001:%승인된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 1)', oa, ya, b1, pg_temp.cat('dept-a', '기타')), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('delete from public.budget_lines where budget_id = %s', b1), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('delete from public.budgets where id = %s', b1), 'P0001:%기록은 수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails(format('insert into public.budgets (org_id, fiscal_year_id, version_no, title, status, created_by, updated_by, approved_by, approved_at) values (%s, %s, 5, ''second approved'', ''approved'', %L, %L, %L, now())', oa, ya, pg_temp.u(1), pg_temp.u(1), pg_temp.u(1)), '23505:%budgets_one_approved%');
    update public.budgets set status = 'superseded', updated_by = pg_temp.u(1) where id = b1;
    perform pg_temp.fails(format('update public.budgets set title = ''z'' where id = %s', b1), 'P0001:%대체된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('update public.budgets set status = ''approved'' where id = %s', b1), 'P0001:%대체된 예산은 수정할 수 없습니다%');
    perform pg_temp.fails(format('delete from public.budget_lines where budget_id = %s', b1), 'P0001:%바꿀 수 없습니다%');
    perform pg_temp.fails(format('insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw) values (%s, %s, %s, %s, 1)', oa, ya, b1, pg_temp.cat('dept-a', '기타')), 'P0001:%바꿀 수 없습니다%');
    -- a superseded version never blocks the next draft or approval (the partial indexes only see draft / approved)
    insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by)
    values (oa, ya, 2, '임시 2', pg_temp.u(1), pg_temp.u(1)) returning id into b2;
    update public.budgets set status = 'approved', approved_by = pg_temp.u(1), approved_at = now() where id = b2;
    insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by)
    values (oa, ya, 3, '임시 3', pg_temp.u(1), pg_temp.u(1)) returning id into b3;
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = ya) = 3, 'three versions of the year');
end $$;
-- The section above left three scratch versions in dept-a 2026 (superseded, approved, draft: rows can never be removed).
-- The RPCs run on a fresh organization, dept-d.
insert into public.organizations (slug, name) values ('dept-d', '학과 D');
select private.seed_default_categories(id) from public.organizations where slug = 'dept-d';
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf)
where o.slug = 'dept-d';
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select id, r.name, r.ord, false, false, r.cf
from public.organizations, (values ('임시', 4, true), ('서기', 5, false)) r(name, ord, cf)
where slug = 'dept-d';
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-d';
select pg_temp.add_member('dept-d', 2026, '학회장', 1), pg_temp.add_member('dept-d', 2026, '총무', 2),
       pg_temp.add_member('dept-d', 2026, '부학회장', 3), pg_temp.add_member('dept-d', 2026, '임시', 9),
       pg_temp.add_member('dept-d', 2026, '서기', 10), pg_temp.add_member('dept-d', 2027, '총무', 6),
       pg_temp.add_member('dept-d', 2025, '학회장', 8);
update public.memberships set created_at = '2026-01-01';
insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, n from public.fiscal_years, (values ('MT'), ('축제')) v(n)
where id = pg_temp.year_id('dept-d', 2026);
insert into public.events (org_id, fiscal_year_id, name, hidden)
select org_id, id, '숨긴 행사', true from public.fiscal_years where id = pg_temp.year_id('dept-d', 2026);
insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, 'old-event' from public.fiscal_years where id = pg_temp.year_id('dept-d', 2025);
update public.categories set hidden = true where org_id = (select id from public.organizations where slug = 'dept-d') and name = '수수료';

-- =====================================================================================================================
-- 2. upsert_budget_draft (dept-d 2026)
-- =====================================================================================================================
do $$
declare
    yd bigint := pg_temp.year_id('dept-d', 2026);
    l1 text := format('[{"category_id": %s, "planned_amount_krw": 100000}]', pg_temp.cat('dept-d', '식비'));
    v_id bigint; v_id2 bigint; v_before text;
begin
    -- who: 총무 / 학회장 / 부학회장 / 임시 (can_confirm). Not 서기 (no flag), not other years' members, not a stranger.
    perform pg_temp.fails_as(10, format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), 'P0001:%총무·학회장·부학회장만%');
    perform pg_temp.fails_as(6, format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), 'P0001:%총무·학회장·부학회장만%');
    perform pg_temp.fails_as(8, format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), 'P0001:%총무·학회장·부학회장만%');
    perform pg_temp.fails_as(4, format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), 'P0001:%총무·학회장·부학회장만%');
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), 'P0001:%총무·학회장·부학회장만%');
    reset role;
    set local role anon;
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''제목'', '''', %L)', yd, l1), '42501:%');
    reset role;
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = yd) = 0, 'refused calls made nothing');

    -- year states: a pending year (the 2027 총무 is its member) and a closed year (the 2025 학회장) cannot be edited
    perform pg_temp.fails_as(6, format('select public.upsert_budget_draft(%s, ''제목'', '''', ''[]'')', pg_temp.year_id('dept-d', 2027)), 'P0001:%지금 편성할 수 없습니다%');
    perform pg_temp.fails_as(8, format('select public.upsert_budget_draft(%s, ''제목'', '''', ''[]'')', pg_temp.year_id('dept-d', 2025)), 'P0001:%지금 편성할 수 없습니다%');
    perform pg_temp.fails_as(1, 'select public.upsert_budget_draft(-1, ''제목'', '''', ''[]'')', 'P0001:%총무·학회장·부학회장만%');

    -- the first call makes version 1
    perform pg_temp.as_user(2);
    v_id := public.upsert_budget_draft(yd, '  2026 본예산  ', '메모', l1::jsonb);
    reset role;
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = yd and status = 'draft') = 1
                          and (select version_no from public.budgets where id = v_id) = 1
                          and (select title from public.budgets where id = v_id) = '2026 본예산'
                          and (select created_by from public.budgets where id = v_id) = pg_temp.u(2)
                          and (select org_id from public.budgets where id = v_id) = (select org_id from public.fiscal_years where id = yd),
                          'version 1 draft, trimmed title, author');
    perform pg_temp.check((select count(*) from public.budget_lines where budget_id = v_id) = 1
                          and (select planned_amount_krw from public.budget_lines where budget_id = v_id) = 100000
                          and (select rationale from public.budget_lines where budget_id = v_id) = ''
                          and (select org_id from public.budget_lines where budget_id = v_id) = (select org_id from public.fiscal_years where id = yd),
                          'the line is stored, rationale defaults to empty');
    -- the second call, by someone else, edits the same draft in place and replaces the lines as a whole
    perform pg_temp.as_user(3);
    v_id2 := public.upsert_budget_draft(yd, '2026 본예산 (수정)', '', format(
        '[{"category_id": %s, "event_id": %s, "planned_amount_krw": 30000, "rationale": "MT 식비"},
          {"category_id": %s, "event_id": null, "planned_amount_krw": 0},
          {"category_id": %s, "planned_amount_krw": 70000}]',
        pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2026, 'MT'), pg_temp.cat('dept-d', '기타'), pg_temp.cat('dept-d', '식비'))::jsonb);
    reset role;
    perform pg_temp.check(v_id2 = v_id and (select count(*) from public.budgets where fiscal_year_id = yd) = 1, 'same draft, no second row');
    perform pg_temp.check((select count(*) from public.budget_lines where budget_id = v_id) = 3
                          and (select title from public.budgets where id = v_id) = '2026 본예산 (수정)'
                          and (select updated_by from public.budgets where id = v_id) = pg_temp.u(3)
                          and (select created_by from public.budgets where id = v_id) = pg_temp.u(2)
                          and (select rationale from public.budget_lines where budget_id = v_id and event_id is not null) = 'MT 식비'
                          and (select planned_amount_krw from public.budget_lines where budget_id = v_id and event_id is null
                                 and category_id = pg_temp.cat('dept-d', '식비')) = 70000,
                          'lines replaced as a whole; the editor is recorded, the author is not');
    -- the same (category, no event) twice is refused, the same category with and without an event is fine (above)
    -- an empty list is a valid draft (clears the lines)
    perform pg_temp.as_user(9);
    perform public.upsert_budget_draft(yd, '비움', '', '[]');
    reset role;
    perform pg_temp.check((select count(*) from public.budget_lines where budget_id = v_id) = 0, 'an empty list clears the lines');
    -- 부학회장 and 학회장 also write
    perform pg_temp.as_user(1);
    perform public.upsert_budget_draft(yd, '본예산', '', l1::jsonb);
    reset role;

    -- argument rules: each is refused with its own message and leaves everything as it was
    v_before := pg_temp.footprint();
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, '' '', '''', ''[]'')', yd), 'P0001:%제목은 1~100자%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, null, '''', ''[]'')', yd), 'P0001:%제목은 1~100자%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, %L, '''', ''[]'')', yd, repeat('가', 101)), 'P0001:%제목은 1~100자%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', %L, ''[]'')', yd, repeat('가', 1001)), 'P0001:%메모는 1000자%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', null)', yd), 'P0001:%목록이어야%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', ''{}'')', yd), 'P0001:%목록이어야%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, (select jsonb_agg(jsonb_build_object('category_id', 1, 'planned_amount_krw', 1)) from generate_series(1, 501))), 'P0001:%500개까지%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', ''[1]'')', yd), 'P0001:%1번: 알 수 없는 칸%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1, "extra": 1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 알 수 없는 칸%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"planned_amount_krw": 1}]'), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"category_id": null, "planned_amount_krw": 1}]'), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": "%s", "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"category_id": 1.5, "planned_amount_krw": 1}]'), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"category_id": -3, "planned_amount_krw": 1}]'), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"category_id": 99999999999999999999, "planned_amount_krw": 1}]'), 'P0001:%1번: 항목 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": "x", "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 행사 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": "%s", "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2026, 'MT'))), 'P0001:%1번: 행사 번호%');
    -- a member who stepped down (revoked) may not edit, though the role flag is still on the role
    reset role;
    perform pg_temp.check(pg_temp.footprint() = v_before, 'refused calls so far leave everything as it was');
    update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = 'test'
    where fiscal_year_id = yd and user_id = pg_temp.u(9);
    perform pg_temp.fails_as(9, format('select public.upsert_budget_draft(%s, ''t'', '''', ''[]'')', yd), 'P0001:%총무·학회장·부학회장만%');
    update public.memberships set status = 'active', revoked_at = null, revoked_reason = ''
    where fiscal_year_id = yd and user_id = pg_temp.u(9);
    v_before := pg_temp.footprint(); -- the two direct membership changes are logged themselves (20261227)
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": 1.5, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 행사 번호%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 0 이상의 정수%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": -1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 0 이상의 정수%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1.5}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 0 이상의 정수%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": "5"}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 0 이상의 정수%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 100000000001}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 1000억원까지%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1e30}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 금액은 0 이상의 정수%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1, "rationale": 5}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 산출 근거는 글이어야%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1, "rationale": "%s"}]', pg_temp.cat('dept-d', '식비'), repeat('가', 501))), 'P0001:%1번: 산출 근거는 500자%');
    -- categories: another org, an income one, a hidden one, one that does not exist
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-a', '식비'))), 'P0001:%1번: 이 조직의 항목이 아닙니다%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, '[{"category_id": 999999, "planned_amount_krw": 1}]'), 'P0001:%1번: 이 조직의 항목이 아닙니다%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '학생회비'))), 'P0001:%1번: 지출 항목만%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '수수료'))), 'P0001:%1번: 숨긴 항목%');
    -- events: another year, another org, hidden, unknown
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2025, 'old-event'))), 'P0001:%1번: 이 연도의 행사가 아닙니다%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-b', 2026, 'MT-b'))), 'P0001:%1번: 이 연도의 행사가 아닙니다%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": 999999, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'))), 'P0001:%1번: 이 연도의 행사가 아닙니다%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": %s, "planned_amount_krw": 1}]', pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2026, '숨긴 행사'))), 'P0001:%1번: 숨긴 행사%');
    -- duplicates: reported at the second occurrence, with and without an event
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}, {"category_id": %s, "planned_amount_krw": 2}]', pg_temp.cat('dept-d', '식비'), pg_temp.cat('dept-d', '식비'))), 'P0001:%2번: 같은 항목·행사%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}, {"category_id": %s, "event_id": null, "planned_amount_krw": 2}]', pg_temp.cat('dept-d', '식비'), pg_temp.cat('dept-d', '식비'))), 'P0001:%2번: 같은 항목·행사%');
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "event_id": %s, "planned_amount_krw": 1}, {"category_id": %s, "event_id": %s, "planned_amount_krw": 2}]', pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2026, 'MT'), pg_temp.cat('dept-d', '식비'), pg_temp.ev('dept-d', 2026, 'MT'))), 'P0001:%2번: 같은 항목·행사%');
    -- the error names the line: a bad second line says 2
    perform pg_temp.fails(format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, format('[{"category_id": %s, "planned_amount_krw": 1}, {"category_id": %s, "planned_amount_krw": -1}]', pg_temp.cat('dept-d', '식비'), pg_temp.cat('dept-d', '기타'))), 'P0001:%2번: 금액은 0 이상의 정수%');
    reset role;
    perform pg_temp.check(pg_temp.footprint() = v_before, 'refused calls leave the draft, its lines and the log as they were');
    -- the audit of a refused call: nothing; a good call logs
    perform pg_temp.check((select count(*) from public.budget_lines where budget_id = v_id) = 1, 'the draft still has its one line');

    -- the 6-1 freeze: a requested close of the year refuses editing, a withdrawn one lets it through again
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(2) from public.fiscal_years where id = yd
    returning id into v_id2;
    v_before := pg_temp.footprint();
    perform pg_temp.fails_as(2, format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, l1), 'P0001:%지금 편성할 수 없습니다%');
    perform pg_temp.fails_as(1, format('select public.upsert_budget_draft(%s, ''t'', '''', %L)', yd, l1), 'P0001:%지금 편성할 수 없습니다%');
    perform pg_temp.check(pg_temp.footprint() = v_before, 'a frozen year: nothing written');
    -- withdrawn: it works again
    perform pg_temp.as_user(1);
    perform public.cancel_fiscal_year_close(v_id2);
    perform pg_temp.as_user(2);
    perform public.upsert_budget_draft(yd, '풀린 뒤', '', l1::jsonb);
    reset role;
    perform pg_temp.put('draft1', (select id from public.budgets where fiscal_year_id = yd and status = 'draft'));
end $$;

-- =====================================================================================================================
-- 3. approve_budget (dept-d 2026)
-- =====================================================================================================================
do $$
declare
    yd bigint := pg_temp.year_id('dept-d', 2026);
    d1 bigint := pg_temp.get('draft1');
    l1 text := format('[{"category_id": %s, "planned_amount_krw": 100000}]', pg_temp.cat('dept-d', '식비'));
    v_stamp timestamptz; v_before text; v_close bigint; d2 bigint;
begin
    -- who: only the seat holder of 학회장 (user 1) while the seat is filled
    perform pg_temp.fails_as(2, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(3, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(9, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(10, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(4, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(8, format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.approve_budget(%s)', d1), 'P0001:%학회장(공석이면 부학회장)만%');
    reset role;
    set local role anon;
    perform pg_temp.fails(format('select public.approve_budget(%s)', d1), '42501:%');
    reset role;
    -- an unknown id answers the same way as no right (no probing)
    perform pg_temp.fails_as(1, 'select public.approve_budget(999999)', 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.check((select status from public.budgets where id = d1) = 'draft', 'still a draft after every refusal');

    -- the 학회장 may approve what someone else wrote, and what they wrote themselves (see below)
    -- stale screen: the approver saw an older version of the draft
    select updated_at into v_stamp from public.budgets where id = d1;
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s, %L)', d1, v_stamp - interval '1 second'), 'P0001:%예산 내용이 변경되었습니다%');
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s, %L)', d1, v_stamp + interval '1 second'), 'P0001:%예산 내용이 변경되었습니다%');
    -- a draft without lines is not approvable (saves inside one transaction still get a new stamp: clock_timestamp)
    select updated_at into v_stamp from public.budgets where id = d1;
    perform pg_temp.as_user(2);
    perform public.upsert_budget_draft(yd, '빈 예산', '', '[]');
    reset role;
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s)', d1), 'P0001:%항목이 없는 예산은 승인할 수 없습니다%');
    -- the editor saves again: the stamp moved, the old stamp is stale
    perform pg_temp.check((select updated_at from public.budgets where id = d1) > v_stamp, 'saving moves updated_at');
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s, %L)', d1, v_stamp), 'P0001:%예산 내용이 변경되었습니다%');
    perform pg_temp.as_user(2);
    perform public.upsert_budget_draft(yd, '2026 본예산', '', l1::jsonb);
    reset role;

    -- the freeze refuses an approval; the calls are exactly the ones that work after the request is withdrawn
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(2) from public.fiscal_years where id = yd returning id into v_close;
    v_before := pg_temp.footprint();
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s)', d1), 'P0001:%지금 승인할 수 없습니다%');
    perform pg_temp.check(pg_temp.footprint() = v_before, 'a frozen year: nothing approved');
    perform pg_temp.as_user(1);
    perform public.cancel_fiscal_year_close(v_close);
    reset role;

    -- approve with the stamp the approver saw
    select updated_at into v_stamp from public.budgets where id = d1;
    perform pg_temp.as_user(1);
    perform public.approve_budget(d1, v_stamp);
    reset role;
    perform pg_temp.check((select status from public.budgets where id = d1) = 'approved'
                          and (select approved_by from public.budgets where id = d1) = pg_temp.u(1)
                          and (select approved_at from public.budgets where id = d1) is not null
                          and (select updated_by from public.budgets where id = d1) = pg_temp.u(1),
                          'approved, with who and when');
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s)', d1), 'P0001:%임시 예산만 승인할 수 있습니다%');
    perform pg_temp.check((select count(*) from public.budget_lines where budget_id = d1) = 1, 'its lines are untouched');

    -- a 추경: version 2 as a draft next to the approved one; the approved one still runs until version 2 is approved.
    -- 학회장 writes it and approves it herself.
    perform pg_temp.as_user(1);
    d2 := public.upsert_budget_draft(yd, '추경', '', format('[{"category_id": %s, "planned_amount_krw": 150000}]', pg_temp.cat('dept-d', '식비'))::jsonb);
    reset role;
    perform pg_temp.check((select version_no from public.budgets where id = d2) = 2 and d2 <> d1
                          and (select status from public.budgets where id = d1) = 'approved', 'version 2 is a new draft; version 1 stays approved');
    perform pg_temp.as_user(1);
    perform public.approve_budget(d2);
    reset role;
    perform pg_temp.check((select status from public.budgets where id = d1) = 'superseded'
                          and (select status from public.budgets where id = d2) = 'approved'
                          and (select count(*) from public.budgets where fiscal_year_id = yd and status = 'approved') = 1
                          and (select approved_by from public.budgets where id = d1) = pg_temp.u(1),
                          'the previous version is superseded and keeps its approval; one approved version');
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s)', d1), 'P0001:%임시 예산만 승인할 수 있습니다%');
    -- the next edit is version 3
    perform pg_temp.as_user(2);
    perform pg_temp.put('draft3', public.upsert_budget_draft(yd, '또 추경', '', l1::jsonb));
    reset role;
    perform pg_temp.check((select version_no from public.budgets where id = pg_temp.get('draft3')) = 3, 'version 3');

    -- a vacant 학회장 seat: the 부학회장 approves instead, and only then
    update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = 'test'
    where fiscal_year_id = yd and user_id = pg_temp.u(1);
    perform pg_temp.fails_as(1, format('select public.approve_budget(%s)', pg_temp.get('draft3')), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.fails_as(2, format('select public.approve_budget(%s)', pg_temp.get('draft3')), 'P0001:%학회장(공석이면 부학회장)만%');
    perform pg_temp.as_user(3);
    perform public.approve_budget(pg_temp.get('draft3'));
    reset role;
    perform pg_temp.check((select status from public.budgets where id = pg_temp.get('draft3')) = 'approved'
                          and (select approved_by from public.budgets where id = pg_temp.get('draft3')) = pg_temp.u(3)
                          and (select status from public.budgets where id = d2) = 'superseded', 'the 부학회장 approved while the seat was empty');
    -- the 학회장 comes back: the 부학회장 may not approve any more
    update public.memberships set status = 'active', revoked_at = null, revoked_reason = ''
    where fiscal_year_id = yd and user_id = pg_temp.u(1);
    perform pg_temp.as_user(2);
    perform pg_temp.put('draft4', public.upsert_budget_draft(yd, '넷째', '', l1::jsonb));
    reset role;
    perform pg_temp.fails_as(3, format('select public.approve_budget(%s)', pg_temp.get('draft4')), 'P0001:%학회장(공석이면 부학회장)만%');

    -- a closed year: its 학회장 of 2025 holds the seat but the year is no longer writable
    insert into public.budgets (org_id, fiscal_year_id, version_no, title, created_by, updated_by)
    select org_id, id, 1, '마감된 해 임시', pg_temp.u(8), pg_temp.u(8) from public.fiscal_years where id = pg_temp.year_id('dept-d', 2025)
    returning id into d2;
    insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, planned_amount_krw)
    select org_id, fiscal_year_id, id, pg_temp.cat('dept-d', '식비'), 1 from public.budgets where id = d2;
    perform pg_temp.fails_as(8, format('select public.approve_budget(%s)', d2), 'P0001:%지금 승인할 수 없습니다%');
    perform pg_temp.check((select status from public.budgets where id = d2) = 'draft', 'a closed year stays as it was');
    -- and its draft cannot be edited either
    perform pg_temp.fails_as(8, format('select public.upsert_budget_draft(%s, ''t'', '''', ''[]'')', pg_temp.year_id('dept-d', 2025)), 'P0001:%지금 편성할 수 없습니다%');
end $$;

-- =====================================================================================================================
-- 4. get_budget_execution (dept-e 2026)
-- =====================================================================================================================
insert into public.organizations (slug, name) values ('dept-e', '학과 E');
select private.seed_default_categories(id) from public.organizations where slug = 'dept-e';
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf)
where o.slug = 'dept-e';
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select id, '서기', 5, false, false, false from public.organizations where slug = 'dept-e';
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-e';
select pg_temp.add_member('dept-e', 2026, '학회장', 1), pg_temp.add_member('dept-e', 2026, '총무', 2),
       pg_temp.add_member('dept-e', 2026, '서기', 10), pg_temp.add_member('dept-e', 2027, '총무', 6),
       pg_temp.add_member('dept-e', 2025, '학회장', 8);
update public.memberships set created_at = '2026-01-01';
insert into public.events (org_id, fiscal_year_id, name)
select org_id, id, n from public.fiscal_years, (values ('MT'), ('축제')) v(n) where id = pg_temp.year_id('dept-e', 2026);

-- A ledger row inserted directly (as the owner)
create function pg_temp.ins(p_slug text, p_year int, p_kind text, p_cat text, p_amount bigint, p_event text default null,
                            p_status text default 'approved', p_action text default 'record', p_replaces bigint default null,
                            p_on date default null, p_correction boolean default false) returns bigint
language sql as $$
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, counterparty,
                                     event_id, status, action, replaces_id, prior_year_correction, author_id, submitted_at,
                                     rejected_reason)
    select y.org_id, y.id, p_kind,
           (select c.id from public.categories c where c.org_id = y.org_id and c.name = p_cat),
           coalesce(p_on, make_date(p_year, 6, 15)), p_amount, '거래', '', 
           (select e.id from public.events e where e.fiscal_year_id = y.id and e.name = p_event),
           p_status, p_action, p_replaces, p_correction, pg_temp.u(2), now(),
           case when p_status = 'rejected' then '반려' else '' end
    from public.fiscal_years y join public.organizations o on o.id = y.org_id
    where o.slug = p_slug and y.year = p_year
    returning id
$$;

do $$
declare
    ye bigint := pg_temp.year_id('dept-e', 2026);
    t6 bigint; t7 bigint; t12 bigint; o2 bigint; ov bigint; v_id bigint; r jsonb; v text; n int;
    v_budget text; p0 bigint; u0 bigint; x1 bigint; x2 bigint; x3 bigint; x4 bigint;
begin
    -- before any budget: NULL for every reader
    perform pg_temp.as_user(10);
    perform pg_temp.check(public.get_budget_execution(ye) is null, 'no budget at all: NULL');
    reset role;
    -- a draft alone is not an execution baseline
    perform pg_temp.as_user(2);
    perform public.upsert_budget_draft(ye, '본예산', '', format(
        '[{"category_id": %s, "planned_amount_krw": 100000, "rationale": "분기별 회식"},
          {"category_id": %s, "event_id": %s, "planned_amount_krw": 50000},
          {"category_id": %s, "planned_amount_krw": 20000},
          {"category_id": %s, "planned_amount_krw": 30000},
          {"category_id": %s, "event_id": %s, "planned_amount_krw": 40000},
          {"category_id": %s, "planned_amount_krw": 0}]',
        pg_temp.cat('dept-e', '식비'), pg_temp.cat('dept-e', '식비'), pg_temp.ev('dept-e', 2026, 'MT'),
        pg_temp.cat('dept-e', '비품·소모품'), pg_temp.cat('dept-e', '인쇄·홍보'),
        pg_temp.cat('dept-e', '행사 운영'), pg_temp.ev('dept-e', 2026, '축제'), pg_temp.cat('dept-e', '수수료'))::jsonb);
    perform pg_temp.check(public.get_budget_execution(ye) is null, 'a draft alone: NULL');
    reset role;
    perform pg_temp.as_user(1);
    perform public.approve_budget((select id from public.budgets where fiscal_year_id = ye and status = 'draft'));
    reset role;

    -- the ledger (all amounts of 2026, dept-e)
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 10000);                                -- T1 own common line
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 15000, 'MT');                          -- T2 own event line
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 7000, '축제');                         -- T3 event without a line: common line
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 5000, 'MT', 'approving');              -- T4 in flight, event line
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 3000, null, 'confirming');             -- T5 in flight, common line
    t6 := pg_temp.ins('dept-e', 2026, 'expense', '비품·소모품', 4000);                             -- T6 approved ...
    perform pg_temp.ins('dept-e', 2026, 'expense', '비품·소모품', 9000, null, 'approving', 'record', t6); -- ... with a pending revision: +5000
    t7 := pg_temp.ins('dept-e', 2026, 'expense', '인쇄·홍보', 6000);                               -- T7 approved ...
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 6500, null, 'confirming', 'record', t7); -- ... revised into another category
    perform pg_temp.ins('dept-e', 2026, 'expense', '행사 운영', 8000);                             -- T8 only an event line exists: unbudgeted
    perform pg_temp.ins('dept-e', 2026, 'expense', '행사 운영', 12000, '축제');                    -- T9 own event line
    perform pg_temp.ins('dept-e', 2026, 'expense', '교통·운송', 2000, null, 'approving');          -- T10 no line at all: unbudgeted, in flight
    perform pg_temp.ins('dept-e', 2026, 'expense', '수수료', 1500);                                -- T11 planned 0
    t12 := pg_temp.ins('dept-e', 2026, 'expense', '식비', 1200);                                   -- T12 approved ...
    perform pg_temp.ins('dept-e', 2026, 'income', '학생회비', 1200, null, 'confirming', 'record', t12); -- ... revised into an income: -1200 only
    o2 := pg_temp.ins('dept-e', 2026, 'expense', '식비', 2000, null, 'replaced');                  -- replaced original: not counted
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 2500, null, 'approved', 'record', o2);  -- its approved revision: counted
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 1000, p_on => '2025-12-20', p_correction => true); -- 전년도 정정 of this year
    -- never counted
    perform pg_temp.ins('dept-e', 2026, 'income', '학생회비', 99999);
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 77777, null, 'draft');
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 66666, null, 'rejected');
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 55555, null, 'cancelled');
    ov := pg_temp.ins('dept-e', 2026, 'expense', '식비', 44444, null, 'voided');
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 44444, null, 'approved', 'void', ov);    -- the approved void row itself
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 33333, null, 'approved', 'record', null, '2025-06-01');
    update public.transactions set fiscal_year_id = pg_temp.year_id('dept-e', 2025), occurred_on = '2025-06-01'
    where amount = 33333;                                                                              -- another year of the org
    perform pg_temp.ins('dept-b', 2026, 'expense', '식비', 22222);                                    -- another org
    insert into public.transactions (org_id, fiscal_year_id, kind, occurred_on, amount, summary, status, action, author_id, submitted_at)
    select org_id, id, 'carryover', starts_on, 500000, '이월', 'approved', 'record', pg_temp.u(2), now() from public.fiscal_years where id = ye;

    perform pg_temp.as_user(10); -- 서기: no budget flag, still reads
    r := public.get_budget_execution(ye);
    reset role;
    select string_agg(format('%s|%s|%s|%s|%s|%s|%s', x->>'category_name', coalesce(x->>'event_name', '-'), x->>'planned_krw',
                             x->>'confirmed_krw', x->>'pending_krw', x->>'remaining_krw', coalesce(x->>'execution_rate_pct', 'null')),
                      E'\n' order by o)
    into v from jsonb_array_elements(r->'lines') with ordinality t(x, o);
    perform pg_temp.check(v = E'식비|-|100000|21700|8300|70000|21.7\n식비|MT|50000|15000|5000|30000|30.0\n비품·소모품|-|20000|4000|5000|11000|20.0\n인쇄·홍보|-|30000|6000|-6000|30000|20.0\n행사 운영|축제|40000|12000|0|28000|30.0\n수수료|-|0|1500|0|-1500|null',
                          'the lines, in category order, exact: ' || coalesce(v, 'NULL'));
    perform pg_temp.check((r->'summary') = jsonb_build_object('planned_krw', 240000, 'confirmed_krw', 60200, 'pending_krw', 12300,
                              'remaining_krw', 167500, 'execution_rate_pct', 25.1,
                              'unbudgeted_confirmed_krw', 8000, 'unbudgeted_pending_krw', 2000),
                          'the summary, exact: ' || (r->'summary')::text);
    -- nothing is dropped: confirmed + unbudgeted = every approved expense record of the year, summed on its own
    perform pg_temp.check((r->'summary'->>'confirmed_krw')::bigint + (r->'summary'->>'unbudgeted_confirmed_krw')::bigint
                          = (select sum(amount) from public.transactions where fiscal_year_id = ye and kind = 'expense'
                             and status = 'approved' and action = 'record'),
                          'confirmed + unbudgeted = all approved expense records');
    perform pg_temp.check((r->'budget'->>'version_no')::int = 1 and r->'budget'->>'title' = '본예산' and (r->'budget'->>'id')::bigint is not null
                          and r->'lines'->0->>'rationale' = '분기별 회식', 'budget header and rationale');
    -- keys of the answer: no user, org or year id leaks, only line and category numbers
    perform pg_temp.check((select string_agg(k, ',' order by k) from jsonb_object_keys(r) k) = 'budget,lines,summary'
                          and (select string_agg(k, ',' order by k) from jsonb_object_keys(r->'budget') k) = 'approved_at,id,note,title,version_no',
                          'answer shape');

    -- live: the in-flight T4 gets approved, the numbers move at once (pending -> confirmed on its own line)
    update public.transactions set status = 'approved' where amount = 5000 and status = 'approving' and fiscal_year_id = ye;
    perform pg_temp.as_user(2);
    r := public.get_budget_execution(ye);
    reset role;
    perform pg_temp.check(r->'lines'->1->>'confirmed_krw' = '20000' and r->'lines'->1->>'pending_krw' = '0'
                          and r->'lines'->1->>'remaining_krw' = '30000' and r->'lines'->1->>'execution_rate_pct' = '40.0'
                          and r->'summary'->>'confirmed_krw' = '65200' and r->'summary'->>'pending_krw' = '7300', 'approval moves pending to confirmed');
    -- a pending revision is approved: the original is replaced, the revision confirmed (T6 4000 -> 9000)
    update public.transactions set status = 'replaced' where id = t6;
    update public.transactions set status = 'approved' where replaces_id = t6;
    perform pg_temp.as_user(2);
    r := public.get_budget_execution(ye);
    reset role;
    perform pg_temp.check(r->'lines'->2->>'confirmed_krw' = '9000' and r->'lines'->2->>'pending_krw' = '0', 'an approved revision counts once');

    -- who may read: any member of the year, and a member of a LATER year; not an older year's member, not another org
    perform pg_temp.as_user(6);
    perform pg_temp.check(public.get_budget_execution(ye) is not null, 'a later year''s member reads the earlier budget');
    perform pg_temp.check(public.get_budget_execution(pg_temp.year_id('dept-e', 2027)) is null, 'a year without a budget: NULL');
    reset role;
    perform pg_temp.fails_as(8, format('select public.get_budget_execution(%s)', ye), 'P0001:%볼 수 없습니다%');
    perform pg_temp.fails_as(4, format('select public.get_budget_execution(%s)', ye), 'P0001:%볼 수 없습니다%');
    perform pg_temp.fails_as(1, 'select public.get_budget_execution(-5)', 'P0001:%볼 수 없습니다%');
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.get_budget_execution(%s)', ye), 'P0001:%볼 수 없습니다%');
    reset role;
    set local role anon;
    perform pg_temp.fails(format('select public.get_budget_execution(%s)', ye), '42501:%');
    reset role;

    -- a 추경 changes the baseline only when approved; the old version never counts again
    perform pg_temp.as_user(2);
    v_id := public.upsert_budget_draft(ye, '추경', '', format('[{"category_id": %s, "planned_amount_krw": 500000}]', pg_temp.cat('dept-e', '식비'))::jsonb);
    r := public.get_budget_execution(ye);
    perform pg_temp.check(r->'budget'->>'title' = '본예산' and r->'summary'->>'planned_krw' = '240000', 'the draft does not change the execution');
    reset role;
    perform pg_temp.as_user(1);
    perform public.approve_budget(v_id);
    perform pg_temp.check((public.get_budget_execution(ye)->'budget'->>'version_no') = '2'
                          and (public.get_budget_execution(ye)->'summary'->>'planned_krw') = '500000'
                          and jsonb_array_length(public.get_budget_execution(ye)->'lines') = 1, 'the new version is the baseline');
    reset role;
    -- the one 식비 line now holds only the common-line rule: T8 (행사 운영), T9, ... fall out as unbudgeted
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'unbudgeted_confirmed_krw')::bigint
                          = (select sum(amount) from public.transactions where fiscal_year_id = ye and kind = 'expense'
                             and status = 'approved' and action = 'record' and category_id <> pg_temp.cat('dept-e', '식비')) , 'other categories are unbudgeted now');

    -- rows that must NOT move the in-flight amount (pending is measured before and after each one)
    select (public.get_budget_execution(ye)->'summary'->>'pending_krw')::bigint,
           (public.get_budget_execution(ye)->'summary'->>'unbudgeted_pending_krw')::bigint into p0, u0;
    -- (a) a pending cancellation (void) of an approved expense: not an amount of its own
    x1 := pg_temp.ins('dept-e', 2026, 'expense', '식비', 1111);
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 1111, null, 'confirming', 'void', x1);
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'pending_krw')::bigint = p0, 'a pending void is not in flight money');
    -- (b) a revision still being drafted does not take the original out of the confirmed amount's pending side
    x2 := pg_temp.ins('dept-e', 2026, 'expense', '식비', 2222);
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 3333, null, 'draft', 'record', x2);
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'pending_krw')::bigint = p0, 'a draft revision moves nothing');
    -- (c) an expense revision of an INCOME original: only the new amount, nothing is taken off the income
    x3 := pg_temp.ins('dept-e', 2026, 'income', '학생회비', 4444);
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 5555, null, 'confirming', 'record', x3);
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'pending_krw')::bigint = p0 + 5555, 'revision of an income: only its own amount')
    ;
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'unbudgeted_pending_krw')::bigint = u0,
                          'revision of an income takes nothing off the income side either');
    -- (d) a revision whose original is no longer approved takes nothing off
    x4 := pg_temp.ins('dept-e', 2026, 'expense', '식비', 6666, null, 'replaced');
    perform pg_temp.ins('dept-e', 2026, 'expense', '식비', 7777, null, 'confirming', 'record', x4);
    perform pg_temp.check((public.get_budget_execution(ye)->'summary'->>'pending_krw')::bigint = p0 + 5555 + 7777, 'revision of a replaced row: only its own amount');
end $$;

-- =====================================================================================================================
-- 5. Who reads the tables; the audit log
-- =====================================================================================================================
do $$
declare
    n bigint;
begin
    -- dept-a 2026 holds the three scratch versions of section 1 (superseded, approved, draft), the first with one line
    perform pg_temp.as_user(10);
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = pg_temp.year_id('dept-a', 2026)) = 3
                          and (select count(*) from public.budget_lines where fiscal_year_id = pg_temp.year_id('dept-a', 2026)) = 1,
                          'a member of the year reads every version, drafts included');
    reset role;
    perform pg_temp.as_user(6); -- a later year's member
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = pg_temp.year_id('dept-a', 2026)) = 3, 'a later year''s member reads it');
    reset role;
    perform pg_temp.as_user(8); -- an earlier year's member does not read a later year
    perform pg_temp.check((select count(*) from public.budgets where fiscal_year_id = pg_temp.year_id('dept-a', 2026)) = 0
                          and (select count(*) from public.budget_lines where fiscal_year_id = pg_temp.year_id('dept-a', 2026)) = 0, 'an earlier year''s member reads nothing of it');
    reset role;
    perform pg_temp.as_user(4); -- another organization
    perform pg_temp.check((select count(*) from public.budgets) = 0 and (select count(*) from public.budget_lines) = 0
                          and (select count(*) from public.audit_log where table_name in ('budgets', 'budget_lines')) = 0,
                          'another organization reads no budget, no line and no history of them');
    reset role;

    -- audit: inserts and updates of both tables are logged with who did it
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'budgets' and op = 'INSERT' and actor = pg_temp.u(2))
                          and exists (select 1 from public.audit_log where table_name = 'budgets' and op = 'UPDATE' and old_row is not null
                                      and actor = pg_temp.u(1) and new_row->>'status' = 'approved')
                          and exists (select 1 from public.audit_log where table_name = 'budgets' and op = 'UPDATE'
                                      and old_row->>'status' = 'approved' and new_row->>'status' = 'superseded')
                          and exists (select 1 from public.audit_log where table_name = 'budget_lines' and op = 'INSERT' and actor = pg_temp.u(2)),
                          'budgets and lines are logged');
    -- the history follows the row: a reader of dept-e sees it, a reader of dept-a does not see dept-e's, an outsider sees none
    perform pg_temp.as_user(10);
    select count(*) into n from public.audit_log a
    where a.table_name = 'budgets' and (a.new_row->>'fiscal_year_id')::bigint = pg_temp.year_id('dept-e', 2026);
    reset role;
    perform pg_temp.check(n >= 3, 'a member sees the history of the budgets of the year');
    perform pg_temp.as_user(10);
    select count(*) into n from public.audit_log a
    where a.table_name = 'budget_lines' and exists (select 1 from public.budget_lines l where l.id = a.row_id);
    reset role;
    perform pg_temp.check(n >= 1, 'a member sees the history of a budget line that still exists');
    perform pg_temp.as_user(4);
    select count(*) into n from public.audit_log a where a.table_name in ('budgets', 'budget_lines');
    reset role;
    perform pg_temp.check(n = 0, 'no history for an outsider');
    -- lines that were replaced no longer exist: their insertion rows are history nobody can open (the audit follows the row)
    perform pg_temp.check(exists (select 1 from public.audit_log a where a.table_name = 'budget_lines'
                                   and not exists (select 1 from public.budget_lines l where l.id = a.row_id)), 'replaced lines were logged on insert');
    perform pg_temp.as_user(2);
    select count(*) into n from public.audit_log a
    where a.table_name = 'budget_lines' and not exists (select 1 from public.budget_lines l where l.id = a.row_id);
    reset role;
    perform pg_temp.check(n = 0, 'the log of a replaced line is not shown (the row is gone)');
    -- the log itself cannot be changed
    perform pg_temp.as_user(2);
    perform pg_temp.fails('delete from public.audit_log where table_name = ''budgets''', '42501:%');
    reset role;
end $$;

select 'all checks passed' as result;
