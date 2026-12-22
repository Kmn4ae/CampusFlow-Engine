-- 6-3B-2: the catalog split by organization (20261226_org_scoped_catalog.sql).
--   1. The upgrade: the existing rows survive as global seeds, no older policy is left, running it twice is harmless
--   2. PT-01: an org's officer writes the org's rows; the org reads them together with the seeds
--   3. PT-02: seeds cannot be written; another org, a past officer, a revoked member and a stranger cannot write
-- Run on a fresh scratch database after the stubs and either schema.sql or the ledger migrations through 20261225
-- (the chain has no catalog tables: this file then makes them as they were before 20261226):
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql ... \
--        -f ../migrations/20261225_budgets.sql -f org_scoped_catalog_test.sql
-- Fixture: dept-a 2025 closed, 2026 open, 2027 pending; dept-b 2026 open.
-- Users: 1 officer of A 2026, 2 incoming officer of A 2027, 3 officer of A 2025 only, 4 officer of B 2026,
-- 5 revoked from A 2026, 6 no membership.
\set ON_ERROR_STOP 1

-- The catalog before 20261226 (schema.sql + 1220: every signed-in user reads, nobody writes)
do $$
begin
    if to_regclass('public.catalog_merchants') is not null then
        return;
    end if;
    create table public.catalog_merchants (
        business_number text not null,
        canonical_name text not null,
        confirm_count integer not null default 1 check (confirm_count > 0),
        created_at timestamptz not null default now(),
        updated_at timestamptz not null default now(),
        primary key (business_number, canonical_name)
    );
    create table public.catalog_items (
        id bigint generated always as identity primary key,
        business_number text not null default '',
        barcode text not null default '',
        canonical_name text not null,
        unit_price integer,
        confirm_count integer not null default 1 check (confirm_count > 0),
        created_at timestamptz not null default now(),
        updated_at timestamptz not null default now(),
        constraint uq_catalog_items_biz_barcode_name unique (business_number, barcode, canonical_name)
    );
    create table public.catalog_aliases (
        id bigint generated always as identity primary key,
        business_number text not null default '',
        raw_text text not null,
        canonical_name text not null,
        confirm_count integer not null default 1 check (confirm_count > 0),
        created_at timestamptz not null default now(),
        updated_at timestamptz not null default now(),
        constraint uq_catalog_aliases_biz_raw unique (business_number, raw_text)
    );
    alter table public.catalog_merchants enable row level security;
    alter table public.catalog_items enable row level security;
    alter table public.catalog_aliases enable row level security;
    revoke all on public.catalog_merchants, public.catalog_items, public.catalog_aliases from anon, authenticated;
    grant select on public.catalog_merchants, public.catalog_items, public.catalog_aliases to authenticated;
    create policy "authenticated_read_catalog_merchants" on public.catalog_merchants for select to authenticated using (true);
    create policy "authenticated_read_catalog_items" on public.catalog_items for select to authenticated using (true);
    create policy "catalog_aliases_authenticated_read" on public.catalog_aliases for select to authenticated using (true);
end $$;

insert into public.catalog_merchants (business_number, canonical_name, confirm_count)
values ('111', 'seed store', 3), ('111', 'seed branch', 1);
insert into public.catalog_items (business_number, barcode, canonical_name, unit_price, confirm_count)
values ('111', '', 'seed item', 1000, 5);
insert into public.catalog_aliases (business_number, raw_text, canonical_name, confirm_count)
values ('111', 'sead item', 'seed item', 2);
-- A policy made by hand in the dashboard must not survive the upgrade either
create policy "stray_open" on public.catalog_items for all to authenticated using (true) with check (true);

create temp table seed_before as
select 'm' as t, business_number, canonical_name, confirm_count from public.catalog_merchants
union all select 'i', business_number, canonical_name, confirm_count from public.catalog_items
union all select 'a', business_number, canonical_name, confirm_count from public.catalog_aliases;

\ir ../migrations/20261226_org_scoped_catalog.sql
\ir ../migrations/20261226_org_scoped_catalog.sql

create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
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
create function pg_temp.affected(p_sql text) returns bigint language plpgsql as $$
declare
    n bigint;
begin
    execute p_sql;
    get diagnostics n = row_count;
    return n;
end $$;
create function pg_temp.org(p_slug text) returns bigint language sql security definer as
$$ select id from public.organizations where slug = p_slug $$;
-- an insert of one row (org null = a seed) into one of the three tables; p_tag keeps the keys apart
create function pg_temp.ins(p_table text, p_org bigint, p_tag text) returns text language sql as $$
    select case p_table
        when 'catalog_merchants' then format('insert into public.catalog_merchants (org_id, business_number, canonical_name) values (%L, ''111'', %L)', p_org, p_tag)
        when 'catalog_items' then format('insert into public.catalog_items (org_id, business_number, barcode, canonical_name) values (%L, ''111'', '''', %L)', p_org, p_tag)
        else format('insert into public.catalog_aliases (org_id, business_number, raw_text, canonical_name) values (%L, ''111'', %L, ''x'')', p_org, p_tag)
    end
$$;
-- the rows the caller sees, as "<seed or org slug>:<canonical or raw name>"
create function pg_temp.seen(p_table text) returns text language plpgsql as $$
declare
    s text;
begin
    execute format('select string_agg(case when org_id is null then ''seed'' when org_id = pg_temp.org(''dept-a'') then ''a'' else ''b'' end '
                   || '|| '':'' || %I, '','' order by org_id nulls first, %I) from public.%I',
                   case p_table when 'catalog_aliases' then 'raw_text' else 'canonical_name' end,
                   case p_table when 'catalog_aliases' then 'raw_text' else 'canonical_name' end, p_table) into s;
    return s;
end $$;

insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 6) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B');
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, false, false, true from public.organizations o
cross join (values ('총무', 1), ('서기', 2)) r(name, ord);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-a' or y.year = 2026;
insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via, status, revoked_at, revoked_reason)
select o.id, y.id, r.id, pg_temp.u(m.n), 'operator', m.status,
       case when m.status = 'revoked' then now() end, case when m.status = 'revoked' then '사직' else '' end
from (values ('dept-a', 2026, '총무', 1, 'active'), ('dept-a', 2027, '총무', 2, 'active'),
             ('dept-a', 2025, '총무', 3, 'active'), ('dept-b', 2026, '총무', 4, 'active'),
             ('dept-a', 2026, '서기', 5, 'revoked')) m(slug, year, role, n, status)
join public.organizations o on o.slug = m.slug
join public.fiscal_years y on y.org_id = o.id and y.year = m.year
join public.org_roles r on r.org_id = o.id and r.name = m.role;

-- =====================================================================================================================
-- 1. The upgrade
-- =====================================================================================================================
do $$
declare
    t text;
begin
    perform pg_temp.check(not exists (
        (select * from seed_before)
        except all
        (select 'm', business_number, canonical_name, confirm_count from public.catalog_merchants where org_id is null
         union all select 'i', business_number, canonical_name, confirm_count from public.catalog_items where org_id is null
         union all select 'a', business_number, canonical_name, confirm_count from public.catalog_aliases where org_id is null)),
        'every row from before is still there, as a seed');
    perform pg_temp.check((select count(distinct id) from public.catalog_merchants) = 2, 'merchants got ids');
    perform pg_temp.check((select pg_get_constraintdef(oid) from pg_constraint
                           where conrelid = 'public.catalog_merchants'::regclass and contype = 'p') = 'PRIMARY KEY (id)',
                          'merchants primary key is id');
    foreach t in array array['catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        perform pg_temp.check((select string_agg(policyname || ' ' || cmd || ' ' || roles::text, ', ' order by policyname)
                               from pg_policies where schemaname = 'public' and tablename = t)
            = format('%1$s_delete DELETE {authenticated}, %1$s_insert INSERT {authenticated}, '
                     '%1$s_select SELECT {authenticated}, %1$s_update UPDATE {authenticated}', t),
            t || ': exactly the four policies');
        perform pg_temp.check((select count(*) from pg_constraint where conrelid = ('public.' || t)::regclass and contype = 'f') = 1,
                              t || ': one foreign key after two runs');
        -- nulls not distinct: a second seed with the same key is refused, the same key inside an org is not
        execute pg_temp.ins(t, null, 'dup');
        perform pg_temp.fails(pg_temp.ins(t, null, 'dup'), '23505:%');
        execute pg_temp.ins(t, pg_temp.org('dept-a'), 'dup');
        perform pg_temp.fails(pg_temp.ins(t, pg_temp.org('dept-a'), 'dup'), '23505:%');
        execute format('delete from public.%I where %I = ''dup''', t,
                       case t when 'catalog_aliases' then 'raw_text' else 'canonical_name' end);
    end loop;
end $$;

-- =====================================================================================================================
-- 2. and 3. Who writes and who reads (PT-01, PT-02)
-- =====================================================================================================================
do $$
declare
    t text;
    col text;
    oa bigint := pg_temp.org('dept-a');
    ob bigint := pg_temp.org('dept-b');
    seeds text;
    n int;
begin
    foreach t in array array['catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        col := case t when 'catalog_aliases' then 'raw_text' else 'canonical_name' end;
        reset role;
        seeds := pg_temp.seen(t);

        -- the open year's officer and the incoming (pending year) officer write their org's rows
        perform pg_temp.as_user(1);
        execute pg_temp.ins(t, oa, 'a1');
        perform pg_temp.check(pg_temp.affected(format('update public.%I set confirm_count = 2 where %I = ''a1''', t, col)) = 1, t || ': officer updates');
        execute pg_temp.ins(t, oa, 'a2');
        perform pg_temp.check(pg_temp.affected(format('delete from public.%I where %I = ''a2''', t, col)) = 1, t || ': officer deletes');
        perform pg_temp.as_user(2);
        execute pg_temp.ins(t, oa, 'a3');
        perform pg_temp.check(pg_temp.seen(t) = seeds || ',a:a1,a:a3', t || ': the org reads its rows and the seeds');

        -- the officer of another org: does not see them, cannot write them
        perform pg_temp.as_user(4);
        execute pg_temp.ins(t, ob, 'b1');
        perform pg_temp.check(pg_temp.seen(t) = seeds || ',b:b1', t || ': B sees B and the seeds only');
        perform pg_temp.fails(pg_temp.ins(t, oa, 'b2'), '42501:%');
        perform pg_temp.check(pg_temp.affected(format('update public.%I set confirm_count = 9 where org_id = %s', t, oa)) = 0, t || ': B updates nothing of A');
        perform pg_temp.check(pg_temp.affected(format('delete from public.%I where org_id = %s', t, oa)) = 0, t || ': B deletes nothing of A');

        -- a past officer (closed year only) still reads, but no longer writes
        perform pg_temp.as_user(3);
        perform pg_temp.check(pg_temp.seen(t) = seeds || ',a:a1,a:a3', t || ': past officer reads');
        perform pg_temp.fails(pg_temp.ins(t, oa, 'p1'), '42501:%');
        perform pg_temp.check(pg_temp.affected(format('update public.%I set confirm_count = 9 where org_id = %s', t, oa)) = 0, t || ': past officer updates nothing');
        perform pg_temp.check(pg_temp.affected(format('delete from public.%I where org_id = %s', t, oa)) = 0, t || ': past officer deletes nothing');

        -- revoked, and no membership at all: the seeds only
        foreach n in array array[5, 6] loop
            perform pg_temp.as_user(n);
            perform pg_temp.check(pg_temp.seen(t) = seeds, format('%s: user %s reads seeds only', t, n));
            perform pg_temp.fails(pg_temp.ins(t, oa, 'r1'), '42501:%');
            perform pg_temp.check(pg_temp.affected(format('update public.%I set confirm_count = 9', t)) = 0, format('%s: user %s updates nothing', t, n));
            perform pg_temp.check(pg_temp.affected(format('delete from public.%I', t)) = 0, format('%s: user %s deletes nothing', t, n));
        end loop;

        -- a seed is written by nobody, and a row cannot be moved out of the org
        perform pg_temp.as_user(1);
        perform pg_temp.fails(pg_temp.ins(t, null, 'g1'), '42501:%');
        perform pg_temp.check(pg_temp.affected(format('update public.%I set confirm_count = 9 where org_id is null', t)) = 0, t || ': seeds not updated');
        perform pg_temp.check(pg_temp.affected(format('delete from public.%I where org_id is null', t)) = 0, t || ': seeds not deleted');
        perform pg_temp.fails(format('update public.%I set org_id = null where %I = ''a1''', t, col), '42501:%');
        perform pg_temp.fails(format('update public.%I set org_id = %s where %I = ''a1''', t, ob, col), '42501:%');
        perform pg_temp.fails(format('truncate public.%I', t), '42501:%');

        reset role;
        set local role anon;
        perform pg_temp.fails(format('select * from public.%I', t), '42501:%');
        perform pg_temp.fails(pg_temp.ins(t, oa, 'z1'), '42501:%');
        reset role;
        perform pg_temp.check(pg_temp.seen(t) = seeds || ',a:a1,a:a3,b:b1', t || ': nothing else changed');
    end loop;

    -- PT-02: the seeds are exactly what they were
    perform pg_temp.check(
        (select count(*) from seed_before) = 4
        and (select count(*) from (select org_id from public.catalog_merchants union all select org_id from public.catalog_items
                                   union all select org_id from public.catalog_aliases) x where org_id is null) = 4
        and not exists (
            select * from seed_before except all
            (select 'm', business_number, canonical_name, confirm_count from public.catalog_merchants where org_id is null
             union all select 'i', business_number, canonical_name, confirm_count from public.catalog_items where org_id is null
             union all select 'a', business_number, canonical_name, confirm_count from public.catalog_aliases where org_id is null)),
        'seeds unchanged');
end $$;

\echo all checks passed
