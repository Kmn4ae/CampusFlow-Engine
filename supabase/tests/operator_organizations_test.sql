-- Operators add organizations (20261236): who is one (register_operator.sql), what they may and may not see, every value
-- create_organization refuses, what a new organization holds, and that it works under its own titles: the approver invites
-- the confirmer, who enters the opening balance, which the approver approves.
-- Run from supabase/tests on a fresh scratch database after local_supabase_stubs.sql and the migrations (or schema.sql):
--   psql -v ON_ERROR_STOP=1 -f operator_organizations_test.sql
\set ON_ERROR_STOP 1
\set script `cat ../register_operator.sql`
select set_config('test.script', :'script', false) \g /dev/null
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
-- 1 the operator (address as the auth server may keep it), 2 the approver, 3 the confirmer, 4 has not confirmed the address,
-- 5 an officer of an organization that was there before
insert into auth.users (id, email, email_confirmed_at) values
    (pg_temp.u(1), 'U1@Test.Local', now()), (pg_temp.u(2), 'U2@Test.Local', now()), (pg_temp.u(3), 'u3@test.local', now()),
    (pg_temp.u(4), 'u4@test.local', null), (pg_temp.u(5), 'u5@test.local', now());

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
    raise exception 'FAIL: [%] was allowed', p_sql;
end $$;
create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', coalesce(pg_temp.u(n)::text, ''), true);
    set local role authenticated;
end $$;
create function pg_temp.this_year() returns int language sql as $$ select extract(year from now() at time zone 'Asia/Seoul')::int $$;
-- A valid call, with the values in p_change instead of its own
create function pg_temp.make(p_change jsonb default '{}') returns jsonb language sql as $$
    select public.create_organization(v->>'name', v->>'slug', (v->>'year')::int, (v->>'month')::int, v->>'approver', v->>'deputy',
                                      v->>'confirmer', v->>'email', v->>'person')
    from (select jsonb_build_object('name', '조직 A', 'slug', 'org-a', 'year', pg_temp.this_year(), 'month', 1, 'approver', '회장',
                                    'deputy', '부회장', 'confirmer', '회계', 'email', 'u2@test.local', 'person', '가상 회장') || p_change) x(v)
$$;
create function pg_temp.rows() returns text language sql security definer as $$
    select concat_ws(' ', (select count(*) from public.organizations), (select count(*) from public.org_roles),
                     (select count(*) from public.fiscal_years), (select count(*) from public.categories),
                     (select count(*) from public.memberships), (select count(*) from public.profiles))
$$;

-- §1 register_operator.sql: the file as it is in the repository (no real address in it), an address that is not confirmed
select pg_temp.fails(current_setting('test.script'), 'P0001: 이 이메일로 로그인한 계정이 없습니다%');
create function pg_temp.register(p_email text) returns void language plpgsql as $$
begin
    execute replace(current_setting('test.script'), 'v_email text := ''''', 'v_email text := ' || quote_literal(p_email));
end $$;
select pg_temp.fails($$select pg_temp.register('u4@test.local')$$, 'P0001: 이 이메일로 로그인한 계정이 없습니다%');
select pg_temp.check((select count(*) from private.operators) = 0, 'nobody is an operator yet');
select pg_temp.register(' u1@test.local ');
select pg_temp.register('u1@test.local'); -- again: harmless
select pg_temp.check((select array_agg(user_id) from private.operators) = array[pg_temp.u(1)], 'one operator');

-- §2 everyone else, signed in or not: no list, no new organization, and the table itself is closed to the API roles
begin;
do $$
declare
    n int;
begin
    foreach n in array array[2, 4, null] loop
        perform pg_temp.as_user(n);
        perform pg_temp.check(public.operator_organizations() is null, format('user %s is told nothing', n));
        perform pg_temp.fails('select pg_temp.make()', 'P0001: 조직을 추가할 권한이 없습니다');
    end loop;
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select * from private.operators', '42501: %');
    perform pg_temp.fails(format('insert into private.operators (user_id) values (%L)', pg_temp.u(2)), '42501: %');
    perform pg_temp.fails('delete from private.operators', '42501: %');
    perform pg_temp.check(public.operator_organizations() = '[]', 'an operator without organizations gets an empty list');
end $$;
rollback;

-- §3 every value that is refused, one at a time. Nothing stays behind.
begin;
do $$
declare
    y int := pg_temp.this_year();
    c record;
begin
    perform pg_temp.as_user(1);
    for c in
        select v.change, v.message from (values
            ('{"name": null}', '조직 이름은 1~50자%'), ('{"name": "  "}', '조직 이름은 1~50자%'),
            (format('{"name": "%s"}', repeat('가', 51)), '조직 이름은 1~50자%'),
            ('{"slug": null}', '영문 식별자는%'), ('{"slug": ""}', '영문 식별자는%'), ('{"slug": "Org-a"}', '영문 식별자는%'),
            ('{"slug": "org a"}', '영문 식별자는%'), ('{"slug": "-org"}', '영문 식별자는%'), ('{"slug": "org-"}', '영문 식별자는%'),
            (format('{"slug": "%s"}', repeat('a', 51)), '영문 식별자는%'),
            ('{"year": null}', '첫 회계연도는%'), (format('{"year": %s}', y - 2), '첫 회계연도는%'), (format('{"year": %s}', y + 2), '첫 회계연도는%'),
            ('{"month": null}', '회계연도 시작 월은%'), ('{"month": 0}', '회계연도 시작 월은%'), ('{"month": 13}', '회계연도 시작 월은%'),
            ('{"approver": null}', '역할 이름은 1~20자%'), ('{"deputy": " "}', '역할 이름은 1~20자%'), ('{"confirmer": ""}', '역할 이름은 1~20자%'),
            (format('{"confirmer": "%s"}', repeat('가', 21)), '역할 이름은 1~20자%'),
            ('{"deputy": " 회장 "}', '역할 이름 세 개는%'), ('{"confirmer": "회장"}', '역할 이름 세 개는%'), ('{"confirmer": "부회장"}', '역할 이름 세 개는%'),
            ('{"email": null}', '이 이메일로 로그인한 계정이 없습니다%'), ('{"email": "nobody@test.local"}', '이 이메일로 로그인한 계정이 없습니다%'),
            ('{"email": "u4@test.local"}', '이 이메일로 로그인한 계정이 없습니다%'),
            ('{"person": null}', '이름은 1~30자%'), ('{"person": " "}', '이름은 1~30자%'), (format('{"person": "%s"}', repeat('가', 31)), '이름은 1~30자%')
        ) v(change, message)
    loop
        perform pg_temp.fails(format('select pg_temp.make(%L)', c.change), 'P0001: ' || c.message);
    end loop;
end $$;
commit;
select pg_temp.check(pg_temp.rows() = '0 0 0 0 0 0', 'a refused organization left rows: ' || pg_temp.rows());

-- §4 what a new organization holds. Spaces around the values are dropped.
begin;
select pg_temp.as_user(1);
select pg_temp.make('{"name": " 조직 A ", "slug": " org-a ", "approver": " 회장 ", "email": " u2@test.local ", "person": " 가상 회장 "}') as made \gset
commit;
select pg_temp.check((:'made'::jsonb) = jsonb_build_object('id', o.id, 'approver_name', '가상 회장'), 'the answer')
from public.organizations o;
select pg_temp.check((select (slug, name, fiscal_start_month)::text from public.organizations) = '(org-a,"조직 A",1)', 'organization');
select pg_temp.check((select array_agg((name, sort_order, can_approve, can_proxy_approve, can_confirm)::text order by sort_order)
                      from public.org_roles)
                     = array['(회장,1,t,f,f)', '(부회장,2,f,t,f)', '(회계,3,f,f,t)'], 'three roles under their own titles');
select pg_temp.check((select (status, starts_on, ends_on)::text from public.fiscal_years)
                     = format('(open,%1$s-01-01,%1$s-12-31)', pg_temp.this_year()), 'fiscal year');
select pg_temp.check((select count(*) from public.categories) = 12, 'default categories');
select pg_temp.check((select (r.name, m.user_id, m.status, m.appointed_via, p.full_name)::text
                      from public.memberships m
                      join public.org_roles r on r.id = m.role_id
                      join public.profiles p on p.user_id = m.user_id)
                     = format('(회장,%s,active,operator,"가상 회장")', pg_temp.u(2)), 'the approving seat');
select pg_temp.check((select actor from public.audit_log where table_name = 'memberships') = pg_temp.u(1), 'the log names the operator');

-- §5 it works under those titles: invite, accept, opening balance, approval, each as the person who does it
begin;
select pg_temp.as_user(2);
select id as year_id from public.fiscal_years \gset
select id as confirmer from public.org_roles where can_confirm \gset
select public.create_officer_invite(:year_id, :confirmer, 'u3@test.local') ->> 'token' as token \gset
select pg_temp.as_user(3);
select pg_temp.check(public.preview_officer_invite(:'token') ->> 'role_name' = '회계', 'the invite shows the title');
select public.accept_officer_invite(:'token', '가상 회계') \g /dev/null
select public.save_draft(null, :year_id, null, 'carryover', null, make_date(pg_temp.this_year(), 1, 1), 1000, '시작 잔액', '', '', false) as tx \gset
select public.submit_transaction(:tx) \g /dev/null
select pg_temp.as_user(2);
select public.sign_transaction(:tx, (select updated_at from public.transactions where id = :tx)) \g /dev/null
select pg_temp.check((select sum(amount) from public.ledger_entries) = 1000, 'the opening balance is in the ledger');
-- the approver is the only one who can invite: the refusal names the seats, not the titles of another organization
select pg_temp.fails(format('select public.resign_membership(%s, ''사유'')', m.id),
                     'P0001: 사직하면 후임을 초대할 사람이 없습니다. 비어 있는 승인·대행 자리를 먼저 채워 주세요')
from public.memberships m where m.user_id = pg_temp.u(2);
commit;

-- §6 adding it gives the operator no way in: the list holds these six values, and every table stays empty for them
begin;
select pg_temp.as_user(1);
select pg_temp.check(public.operator_organizations()
                     = jsonb_build_array(jsonb_build_object('id', (:'made'::jsonb)->'id', 'name', '조직 A', 'slug', 'org-a', 'year', pg_temp.this_year(),
                                                            'approver_title', '회장', 'approver_name', '가상 회장')), 'the list');
do $$
declare
    t text;
    n bigint;
begin
    foreach t in array array['organizations', 'org_roles', 'fiscal_years', 'memberships', 'profiles', 'categories', 'transactions',
                             'ledger_entries', 'transaction_signoffs', 'audit_log', 'officer_invites', 'students', 'bank_rows'] loop
        execute format('select count(*) from public.%I', t) into n;
        perform pg_temp.check(n = 0, format('the operator reads %s rows of %s', n, t));
    end loop;
end $$;
select pg_temp.fails(format('select public.create_officer_invite(%s, %s, ''u5@test.local'')', :year_id, :confirmer), 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
commit;

-- §7 more organizations: the longest values, a year from March, the year before; an identifier is used once; a name that is
-- already there stays, whatever was typed; the operator may take the seat too
begin;
select pg_temp.as_user(1);
select pg_temp.fails('select pg_temp.make()', 'P0001: 이미 쓰고 있는 영문 식별자입니다');
select pg_temp.check(pg_temp.make(jsonb_build_object('slug', repeat('b', 50), 'name', repeat('나', 50), 'approver', repeat('가', 20), 'month', 3,
                                                     'person', '다른 이름')) ->> 'approver_name' = '가상 회장', 'the stored name is the answer');
select pg_temp.check(pg_temp.make(jsonb_build_object('slug', 'org-c', 'email', 'u1@test.local', 'person', repeat('다', 30), 'year', pg_temp.this_year() - 1))
                     ->> 'approver_name' = repeat('다', 30), 'the operator takes a seat');
select pg_temp.check(pg_temp.make(jsonb_build_object('slug', 'org-d', 'year', pg_temp.this_year() + 1, 'person', null)) ->> 'approver_name' = '가상 회장',
                     'no name is needed for somebody who has one');
select pg_temp.check((select string_agg(x ->> 'slug', ' ' order by n) from jsonb_array_elements(public.operator_organizations()) with ordinality e(x, n))
                     = 'org-d org-c ' || repeat('b', 50) || ' org-a', 'newest first');
select pg_temp.check((select array_agg(slug) from public.organizations) = array['org-c'], 'the operator reads the one they belong to');
commit;
select pg_temp.check((select full_name from public.profiles where user_id = pg_temp.u(2)) = '가상 회장', 'an existing name was changed');
select pg_temp.check((select (y.starts_on = make_date(y.year, 3, 1) and y.ends_on = make_date(y.year + 1, 3, 1) - 1 and o.fiscal_start_month = 3)
                      from public.fiscal_years y join public.organizations o on o.id = y.org_id where o.slug = repeat('b', 50)), 'a fiscal year from March');

-- §8 the list follows the organization: the open year rather than a later one, no name while the seat is empty, and one
-- put in by hand without a year or roles is listed too
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
select o.id, pg_temp.this_year() + 1, make_date(pg_temp.this_year() + 1, 1, 1), make_date(pg_temp.this_year() + 1, 12, 31), 'pending'
from public.organizations o where o.slug = 'org-a';
create function pg_temp.listed(p_slug text) returns text language sql as $$
    select concat_ws('|', x ->> 'year', x ->> 'approver_title', coalesce(x ->> 'approver_name', '-'))
    from jsonb_array_elements(public.operator_organizations()) x where x ->> 'slug' = p_slug $$;
begin;
select pg_temp.as_user(1);
select pg_temp.check(pg_temp.listed('org-a') = pg_temp.this_year() || '|회장|가상 회장', 'the open year');
reset role;
update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '시험' where user_id = pg_temp.u(2);
update public.fiscal_years y set status = 'closed', closed_at = now() from public.organizations o where o.id = y.org_id and o.slug = 'org-c';
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, pg_temp.this_year() - 2, make_date(pg_temp.this_year() - 2, 1, 1), make_date(pg_temp.this_year() - 2, 12, 31), 'closed', now()
from public.organizations o where o.slug = 'org-c';
insert into public.organizations (slug, name) values ('org-bare', '연도 없음');
select pg_temp.as_user(1);
select pg_temp.check(pg_temp.listed('org-a') = pg_temp.this_year() || '|회장|-', 'an empty seat');
select pg_temp.check(pg_temp.listed('org-c') = (pg_temp.this_year() - 1) || '|회장|' || repeat('다', 30), 'the latest year while none is open');
select pg_temp.check(pg_temp.listed('org-bare') = '-', 'an organization without a year or roles');
rollback;

-- §9 no longer an operator, by the line register_operator.sql gives for it: nothing any more. Deleting the account ends it too.
insert into private.operators (user_id) values (pg_temp.u(2));
do $$ begin execute replace(substring(current_setting('test.script') from 'delete from private[^\n]*'), '이메일', ' u1@test.local'); end $$;
select pg_temp.check((select array_agg(user_id) from private.operators) = array[pg_temp.u(2)], 'only the one named is taken out');
delete from private.operators;
begin;
select pg_temp.as_user(1);
select pg_temp.check(public.operator_organizations() is null, 'a former operator is told nothing');
select pg_temp.fails($$select pg_temp.make('{"slug": "org-e"}')$$, 'P0001: 조직을 추가할 권한이 없습니다');
commit;
insert into private.operators (user_id) values (pg_temp.u(5));
delete from auth.users where id = pg_temp.u(5);
select pg_temp.check((select count(*) from private.operators) = 0, 'an operator without an account');
select 'operator_organizations: all checks passed' as result;
