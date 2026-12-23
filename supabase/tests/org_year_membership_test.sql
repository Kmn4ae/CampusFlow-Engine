-- Run on a scratch cluster after local_supabase_stubs.sql and the ledger migrations (helpers live in private since 20261212):
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql -f ../migrations/20261212_ledger_approval.sql -f org_year_membership_test.sql
-- u1 = 2026 president (org A), u2 = 2026 treasurer, u3 = 2027 incoming officer, u5 = 2025 officer, u4 = org B.
\set ON_ERROR_STOP 1
insert into auth.users (id) values
    ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002'),
    ('00000000-0000-0000-0000-000000000003'), ('00000000-0000-0000-0000-000000000004'),
    ('00000000-0000-0000-0000-000000000005');
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B');
insert into public.org_roles (org_id, name, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', true, false, false), ('부학회장', false, true, false),
                   ('총무', false, false, true)) r(name, ap, px, cf);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from public.organizations o
cross join (values (2025, 'closed'), (2026, 'open'), (2027, 'pending')) y(year, status)
where o.slug = 'dept-a' or y.year = 2026;

create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user text) returns void
language sql as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, y.id, r.id, p_user::uuid, 'operator'
    from public.organizations o
    join public.fiscal_years y on y.org_id = o.id and y.year = p_year
    join public.org_roles r on r.org_id = o.id and r.name = p_role
    where o.slug = p_slug;
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', '00000000-0000-0000-0000-000000000001');
select pg_temp.add_member('dept-a', 2026, '총무', '00000000-0000-0000-0000-000000000002');
select pg_temp.add_member('dept-a', 2027, '총무', '00000000-0000-0000-0000-000000000003');
select pg_temp.add_member('dept-a', 2025, '총무', '00000000-0000-0000-0000-000000000005');
select pg_temp.add_member('dept-b', 2026, '학회장', '00000000-0000-0000-0000-000000000004');
-- Concurrent office: the 2026 president also holds 부학회장
select pg_temp.add_member('dept-a', 2026, '부학회장', '00000000-0000-0000-0000-000000000001');
insert into public.profiles (user_id, full_name)
select id, 'user' || right(id::text, 1) from auth.users;

-- Integrity (as owner)
do $$ begin
    perform pg_temp.add_member('dept-a', 2026, '총무', '00000000-0000-0000-0000-000000000005');
    raise exception 'FAIL: second active 총무 in 2026 was accepted';
exception when unique_violation then null; end $$;
do $$ begin
    update public.fiscal_years set status = 'open' where year = 2027;
    raise exception 'FAIL: second open year was accepted';
exception when unique_violation then null; end $$;
do $$ begin
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select a.id, ya.id, rb.id, '00000000-0000-0000-0000-000000000005', 'operator'
    from public.organizations a
    join public.fiscal_years ya on ya.org_id = a.id and ya.year = 2026
    join public.org_roles rb on rb.org_id <> a.id and rb.name = '학회장'
    where a.slug = 'dept-a';
    raise exception 'FAIL: role from another organization was accepted';
exception when foreign_key_violation then null; end $$;

create function pg_temp.check_years(p_user text, p_expected text) returns void
language plpgsql as $$
declare got text;
begin
    perform set_config('request.jwt.claim.sub', p_user, true);
    set local role authenticated;
    select string_agg(o.slug || ':' || y.year, ',' order by o.slug, y.year) into got
    from public.fiscal_years y join public.organizations o on o.id = y.org_id;
    reset role;
    if coalesce(got, '') <> p_expected then
        raise exception 'FAIL: % sees years [%], expected [%]', p_user, got, p_expected;
    end if;
end $$;

-- Readable years: own year and every earlier one, never a later one, never another org
begin;
select pg_temp.check_years('00000000-0000-0000-0000-000000000001', 'dept-a:2025,dept-a:2026');
select pg_temp.check_years('00000000-0000-0000-0000-000000000003', 'dept-a:2025,dept-a:2026,dept-a:2027');
select pg_temp.check_years('00000000-0000-0000-0000-000000000005', 'dept-a:2025');
select pg_temp.check_years('00000000-0000-0000-0000-000000000004', 'dept-b:2026');
commit;

-- What the API asks as the caller before it takes an upload (api/auth.py, require_active_officer): an active seat of an open
-- or pending year, the same people my_roster_org_ids() finds. ...5 has a seat of the closed 2025 only, ...6 has none.
create function pg_temp.check_gate(p_user text, p_expected bigint) returns void
language plpgsql as $$
declare got bigint;
begin
    perform set_config('request.jwt.claim.sub', p_user, true);
    set local role authenticated;
    select count(*) into got
    from (select m.id from public.memberships m join public.fiscal_years y on y.id = m.fiscal_year_id and y.org_id = m.org_id
          where m.user_id = p_user::uuid and m.status = 'active' and y.status in ('open', 'pending') limit 1) seat;
    reset role;
    if got <> p_expected then
        raise exception 'FAIL: the officer gate finds % rows for %, expected %', got, p_user, p_expected;
    end if;
    if exists (select private.my_roster_org_ids()) <> (p_expected = 1) then
        raise exception 'FAIL: my_roster_org_ids() disagrees with the officer gate about %', p_user;
    end if;
end $$;
begin;
select pg_temp.check_gate('00000000-0000-0000-0000-000000000001', 1);
select pg_temp.check_gate('00000000-0000-0000-0000-000000000003', 1);
select pg_temp.check_gate('00000000-0000-0000-0000-000000000005', 0);
select pg_temp.check_gate('00000000-0000-0000-0000-000000000006', 0);
commit;

-- Memberships, roles, profiles and writes, seen as the 2026 president
begin;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000001', true);
set local role authenticated;
do $$ begin
    -- 2025 총무 + 2026 x3; the 2027 incoming membership stays hidden
    if (select count(*) from public.memberships) <> 4 then raise exception 'FAIL: memberships visible = %', (select count(*) from public.memberships); end if;
    if (select count(*) from public.org_roles) <> 3 then raise exception 'FAIL: org_roles visible'; end if;
    if exists (select 1 from public.profiles where user_id = '00000000-0000-0000-0000-000000000004') then
        raise exception 'FAIL: profile from another organization visible';
    end if;
    if not exists (select 1 from public.profiles where user_id = '00000000-0000-0000-0000-000000000002') then
        raise exception 'FAIL: colleague profile hidden';
    end if;
    if exists (select 1 from public.profiles where user_id = '00000000-0000-0000-0000-000000000003') then
        raise exception 'FAIL: incoming (later-year) officer name visible to current officer';
    end if;
end $$;
rollback;

-- The incoming officer reads names of the year being handed over
begin;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000003', true);
set local role authenticated;
do $$ begin
    if not exists (select 1 from public.profiles where user_id = '00000000-0000-0000-0000-000000000001') then
        raise exception 'FAIL: incoming officer cannot read the outgoing president name';
    end if;
end $$;
rollback;

begin;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000001', true);
set local role authenticated;
do $$ begin
    insert into public.organizations (slug, name) values ('evil', 'x');
    raise exception 'FAIL: authenticated insert accepted';
exception when insufficient_privilege then null; end $$;
do $$ begin
    update public.fiscal_years set status = 'closed', closed_at = now();
    raise exception 'FAIL: authenticated update accepted';
exception when insufficient_privilege then null; end $$;
do $$ begin
    delete from public.memberships;
    raise exception 'FAIL: authenticated delete accepted';
exception when insufficient_privilege then null; end $$;
rollback;

-- anon reads nothing
begin;
set local role anon;
do $$ begin
    perform 1 from public.organizations;
    raise exception 'FAIL: anon read organizations';
exception when insufficient_privilege then null; end $$;
do $$ begin
    perform private.can_read_year(1);
    raise exception 'FAIL: anon executed helper';
exception when insufficient_privilege then null; end $$;
rollback;

-- A revoked officer loses access
update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '사직'
where user_id = '00000000-0000-0000-0000-000000000002';
begin;
select pg_temp.check_years('00000000-0000-0000-0000-000000000002', '');
select pg_temp.check_gate('00000000-0000-0000-0000-000000000002', 0);
commit;

-- A revoked officer's name stays readable for the history
begin;
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000001', true);
set local role authenticated;
do $$ begin
    if not exists (select 1 from public.profiles where user_id = '00000000-0000-0000-0000-000000000002') then
        raise exception 'FAIL: revoked officer name hidden';
    end if;
end $$;
rollback;

-- The same person can be appointed again to the role they were revoked from
select pg_temp.add_member('dept-a', 2026, '총무', '00000000-0000-0000-0000-000000000002');
begin;
select pg_temp.check_years('00000000-0000-0000-0000-000000000002', 'dept-a:2025,dept-a:2026');
commit;

select 'org_year_membership_test: all checks passed' as result;
