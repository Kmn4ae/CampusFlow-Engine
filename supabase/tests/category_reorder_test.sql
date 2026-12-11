-- Run on a fresh scratch database after the stubs and the four ledger migrations:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f category_reorder_test.sql
-- Same fixture as change_requests_test.sql (dept-a: 2026 open with 1 학회장, 2 총무, 3 부학회장; 2027 pending with 6;
-- dept-b: 2026 open with 4, 5, 7; 8 has no membership).
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 9) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C');
select private.seed_default_categories(id) from public.organizations;
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                   ('총무', 3, false, false, true)) r(name, ord, ap, px, cf);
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
create function pg_temp.revoke_member(p_user int, p_role text) returns void
language sql as $$
    update public.memberships m set status = 'revoked', revoked_at = now(), revoked_reason = '테스트'
    from public.org_roles r
    where r.id = m.role_id and r.name = p_role and m.user_id = pg_temp.u(p_user) and m.status = 'active';
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-b', 2026, '학회장', 4), pg_temp.add_member('dept-b', 2026, '총무', 5),
       pg_temp.add_member('dept-b', 2026, '부학회장', 7), pg_temp.add_member('dept-c', 2026, '총무', 5);
-- Officers took office at the start of the year (overdue tests move stages days into the past)
update public.memberships set created_at = '2026-01-01';

-- Test helpers. Lookups run as the owner so they work for any caller; as_user switches the JWT subject.
create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;
create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id
   where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.cat(p_slug text, p_kind text, p_name text) returns bigint language sql security definer as
$$ select c.id from public.categories c join public.organizations o on o.id = c.org_id
   where o.slug = p_slug and c.kind = p_kind and c.name = p_name $$;
create function pg_temp.tx(p_id bigint) returns public.transactions language sql security definer as
$$ select * from public.transactions where id = p_id $$;
create function pg_temp.draft(p_slug text, p_kind text, p_amount bigint, p_on date default '2026-03-02',
                              p_replaces bigint default null, p_correction boolean default false)
returns bigint language sql as $$
    select public.save_draft(null, pg_temp.year_id(p_slug, 2026), p_replaces, p_kind,
        case p_kind when 'income' then pg_temp.cat(p_slug, 'income', '학생회비')
                    when 'expense' then pg_temp.cat(p_slug, 'expense', '식비') end,
        p_on, p_amount, '적요', '', '', p_correction);
$$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
create function pg_temp.fails(p_sql text, p_like text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        -- Match on "SQLSTATE: message" so permission errors (42501) pass whatever the server language
        if (sqlstate || ': ' || sqlerrm) not like p_like then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_like;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_like;
end $$;
create function pg_temp.balance(p_slug text) returns bigint language sql security definer as $$
    select coalesce(sum(case when kind = 'expense' then -amount else amount end), 0)
    from public.ledger_entries where fiscal_year_id = pg_temp.year_id(p_slug, 2026)
$$;
create function pg_temp.sign(p_id bigint) returns text language sql as
$$ select public.sign_transaction(p_id, (pg_temp.tx(p_id)).updated_at) $$;
create function pg_temp.reject(p_id bigint, p_reason text) returns void language sql as
$$ select public.reject_transaction(p_id, p_reason, (pg_temp.tx(p_id)).updated_at) $$;
create table pg_temp.ids (name text primary key, id bigint);
create function pg_temp.put(p_name text, p_id bigint) returns bigint language sql security definer as
$$ insert into pg_temp.ids values (p_name, p_id) on conflict (name) do update set id = excluded.id returning id $$;
create function pg_temp.get(p_name text) returns bigint language sql security definer as
$$ select id from pg_temp.ids where name = p_name $$;

create function pg_temp.cr(p_id bigint) returns public.change_requests language sql security definer as
$$ select * from public.change_requests where id = p_id $$;
create function pg_temp.req(p_slug text, p_kind text, p_payload jsonb, p_year int default 2026) returns bigint
language sql as $$ select public.request_change(pg_temp.year_id(p_slug, p_year), p_kind, p_payload) $$;
create function pg_temp.rsign(p_id bigint) returns text language sql as
$$ select public.sign_request(p_id, (pg_temp.cr(p_id)).updated_at) $$;
create function pg_temp.rreject(p_id bigint, p_reason text) returns void language sql as
$$ select public.reject_request(p_id, p_reason, (pg_temp.cr(p_id)).updated_at) $$;
create function pg_temp.event(p_slug text, p_name text) returns bigint language sql security definer as
$$ select e.id from public.events e where e.fiscal_year_id = pg_temp.year_id(p_slug, 2026) and e.name = p_name $$;

create function pg_temp.ids(p_slug text, p_kind text) returns bigint[] language sql security definer as
$$ select array_agg(c.id order by c.sort_order, c.id) from public.categories c join public.organizations o on o.id = c.org_id
   where o.slug = p_slug and c.kind = p_kind $$;
create function pg_temp.reorder(p_slug text, p_kind text, p_ids bigint[], p_year int default 2026) returns void language sql as
$$ select public.reorder_categories(pg_temp.year_id(p_slug, p_year), p_kind, p_ids) $$;
create function pg_temp.audits() returns bigint language sql security definer as
$$ select count(*) from public.audit_log where table_name = 'categories' $$;

-- 1. Any officer of the open year reorders at once (no approval); hidden categories keep their place in the list;
--    only moved rows are written to the audit log, so the same order twice writes nothing
do $$
declare v bigint[]; n bigint; e text;
begin
    reset role;
    e := (select string_agg(id || ':' || sort_order, ',' order by id) from public.categories
          where org_id = (select id from public.organizations where slug = 'dept-a') and kind = 'expense');
    update public.categories set hidden = true where id = pg_temp.cat('dept-a', 'income', '후원·기타');
    v := pg_temp.ids('dept-a', 'income');
    perform pg_temp.check(cardinality(v) = 4, 'four income categories');
    n := pg_temp.audits();
    perform pg_temp.as_user(3);
    perform pg_temp.reorder('dept-a', 'income', array[v[4], v[1], v[2], v[3]]);
    reset role;
    perform pg_temp.check(pg_temp.ids('dept-a', 'income') = array[v[4], v[1], v[2], v[3]], 'new order saved');
    perform pg_temp.check((select array_agg(sort_order order by sort_order) from public.categories
                           where id = any (v)) = '{1,2,3,4}', 'sort_order is 1..n');
    perform pg_temp.check(pg_temp.audits() = n + 4, 'four moved rows audited');
    perform pg_temp.check((select actor from public.audit_log where table_name = 'categories' order by id desc limit 1)
                          = pg_temp.u(3), 'audit names the officer');
    perform pg_temp.as_user(2);
    perform pg_temp.reorder('dept-a', 'income', array[v[4], v[1], v[3], v[2]]);
    reset role;
    perform pg_temp.check(pg_temp.audits() = n + 6, 'only the two swapped rows audited');
    perform pg_temp.as_user(1);
    perform pg_temp.reorder('dept-a', 'income', array[v[4], v[1], v[3], v[2]]);
    reset role;
    perform pg_temp.check(pg_temp.audits() = n + 6, 'same order again writes nothing');
    perform pg_temp.check(e = (select string_agg(id || ':' || sort_order, ',' order by id) from public.categories
        where org_id = (select id from public.organizations where slug = 'dept-a') and kind = 'expense'),
        'other kind untouched');
end $$;

-- 2. The list must be exactly this organization's categories of that kind: no other org, kind, gaps, repeats or nulls
do $$
declare v bigint[]; w bigint[]; e bigint[];
begin
    reset role;
    v := pg_temp.ids('dept-a', 'income');
    w := pg_temp.ids('dept-b', 'income');
    e := pg_temp.ids('dept-a', 'expense');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', array[v[1], v[2], v[3], w[1]]), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', array[v[1], v[2], v[3]]), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', array[v[1], v[2], v[3], v[3]]), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', v || v[1]), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', array[v[1], v[2], v[3], null]), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails('select pg_temp.reorder(''dept-a'', ''income'', null)', '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', e), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''carryover'', %L)', v), '%알 수 없는 항목 종류%');
    -- dept-b's categories through dept-a's year: still checked against dept-a
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', w), '%항목 목록이 바뀌었습니다%');
    reset role;
    perform pg_temp.check(pg_temp.ids('dept-a', 'income') = v, 'refused calls change nothing');
end $$;

-- 3. Who may: not another org's officer, not a closed or pending year, not a non-member, not anon
do $$
declare v bigint[];
begin
    reset role;
    v := pg_temp.ids('dept-a', 'income');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', v), '%권한이 없습니다%');
    perform pg_temp.as_user(8);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', v), '%권한이 없습니다%');
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L, 2027)', v), '%권한이 없습니다%');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L, 2025)', v), '%권한이 없습니다%');
    perform pg_temp.fails(format('select public.reorder_categories(-1, ''income'', %L)', v), '%권한이 없습니다%');
    reset role;
    perform pg_temp.check(not has_function_privilege('anon', 'public.reorder_categories(bigint, text, bigint[])', 'execute'),
                          'anon cannot execute');
    perform pg_temp.check(has_function_privilege('authenticated', 'public.reorder_categories(bigint, text, bigint[])', 'execute'),
                          'authenticated can execute');
    perform pg_temp.check(pg_temp.ids('dept-a', 'income') = v, 'refused callers change nothing');
end $$;

-- 4. A category added by an approved request joins the list: the old full list is now refused
do $$
declare v bigint[]; r bigint;
begin
    reset role;
    v := pg_temp.ids('dept-a', 'income');
    perform pg_temp.as_user(1);
    r := pg_temp.req('dept-a', 'category_add', '{"kind": "income", "name": "기부금"}');
    perform pg_temp.as_user(2);
    perform pg_temp.rsign(r);
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.reorder(''dept-a'', ''income'', %L)', v), '%항목 목록이 바뀌었습니다%');
    perform pg_temp.reorder('dept-a', 'income', pg_temp.cat('dept-a', 'income', '기부금') || v);
    reset role;
    perform pg_temp.check((pg_temp.ids('dept-a', 'income'))[1] = pg_temp.cat('dept-a', 'income', '기부금'), 'new one moved first');
end $$;

select 'category_reorder_test: all checks passed' as result;
