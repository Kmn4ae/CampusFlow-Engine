-- register_department.sql: refuses a wrong value without leaving anything behind, and the department it makes works:
-- the 학회장 invites the 총무, who enters the opening balance, which the 학회장 approves.
-- Run from supabase/tests on a fresh scratch database after local_supabase_stubs.sql and the migrations (or schema.sql):
--   psql -v ON_ERROR_STOP=1 -f register_department_test.sql
\set ON_ERROR_STOP 1
\set script `cat ../register_department.sql`
select set_config('test.script', :'script', false) \g /dev/null
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
-- 1 the 학회장 (address as the auth server may keep it), 2 the 총무, 3 has not confirmed the address
insert into auth.users (id, email, email_confirmed_at) values
    (pg_temp.u(1), 'U1@Test.Local', now()), (pg_temp.u(2), 'u2@test.local', now()), (pg_temp.u(3), 'u3@test.local', null);

create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
create function pg_temp.next_year() returns int language sql as $$ select extract(year from now())::int + 1 $$;
-- Runs the file with its six values filled in, the way the operator does
create function pg_temp.register(p_name text, p_slug text, p_year int, p_month int, p_email text, p_person text) returns void
language plpgsql as $$
declare
    s text := current_setting('test.script');
begin
    s := replace(s, 'v_name text := ''''', 'v_name text := ' || quote_literal(p_name));
    s := replace(s, 'v_slug text := ''''', 'v_slug text := ' || quote_literal(p_slug));
    s := replace(s, 'v_year integer := null', 'v_year integer := ' || p_year);
    s := replace(s, 'v_start_month integer := 1', 'v_start_month integer := ' || p_month);
    s := replace(s, 'v_president_email text := ''''', 'v_president_email text := ' || quote_literal(p_email));
    s := replace(s, 'v_president_name text := ''''', 'v_president_name text := ' || quote_literal(p_person));
    execute s;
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
    perform set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true);
    set local role authenticated;
end $$;

-- §1 refused: the file as it is in the repository (no real values in it), an address nobody signed in with, an address
-- that is not confirmed, a mistyped year, a slug with capitals. Nothing stays behind.
select pg_temp.fails(current_setting('test.script'), 'P0001: 맨 위의 값을 모두 채워 주세요');
select pg_temp.fails(format($$select pg_temp.register('학과 A', 'dept-a', %s, 1, 'nobody@test.local', '회장')$$, pg_temp.next_year()),
                     'P0001: 이 이메일로 로그인한 계정이 없습니다%');
select pg_temp.fails(format($$select pg_temp.register('학과 A', 'dept-a', %s, 1, 'u3@test.local', '회장')$$, pg_temp.next_year()),
                     'P0001: 이 이메일로 로그인한 계정이 없습니다%');
select pg_temp.fails($$select pg_temp.register('학과 A', 'dept-a', 207, 1, 'u1@test.local', '회장')$$, 'P0001: 첫 회계연도는%');
select pg_temp.fails(format($$select pg_temp.register('학과 A', 'Dept A', %s, 1, 'u1@test.local', '회장')$$, pg_temp.next_year()),
                     '23514: %');
select pg_temp.check((select count(*) from public.organizations) = 0 and (select count(*) from public.profiles) = 0,
                     'a refused registration left rows');

-- §2 one department with everything the app needs
select pg_temp.register('학과 A', 'dept-a', pg_temp.next_year(), 1, ' u1@test.local ', '회장');
select pg_temp.check((select array_agg((name, sort_order, can_approve, can_proxy_approve, can_confirm)::text order by sort_order)
                      from public.org_roles)
                     = array['(학회장,1,t,f,f)', '(부학회장,2,f,t,f)', '(총무,3,f,f,t)'], 'roles');
select pg_temp.check((select (status, starts_on, ends_on)::text from public.fiscal_years)
                     = format('(open,%1$s-01-01,%1$s-12-31)', pg_temp.next_year()), 'fiscal year');
select pg_temp.check((select count(*) from public.categories) = 12, 'default categories');
select pg_temp.check((select (r.name, m.user_id, m.status, m.appointed_via, p.full_name)::text
                      from public.memberships m
                      join public.org_roles r on r.id = m.role_id
                      join public.profiles p on p.user_id = m.user_id)
                     = format('(학회장,%s,active,operator,회장)', pg_temp.u(1)), 'the 학회장 seat');

-- §3 it works: invite, accept, opening balance, approval, each as the person who does it
begin;
select pg_temp.as_user(1);
select id as year_id from public.fiscal_years \gset
select id as treasurer from public.org_roles where can_confirm \gset
select public.create_officer_invite(:year_id, :treasurer, 'u2@test.local') ->> 'token' as token \gset
select pg_temp.as_user(2);
select public.accept_officer_invite(:'token', '총무') \g /dev/null
select public.save_draft(null, :year_id, null, 'carryover', null, null, 1000, '시작 잔액', '', '', false) as tx \gset
select public.submit_transaction(:tx) \g /dev/null
select pg_temp.as_user(1);
select public.sign_transaction(:tx, (select updated_at from public.transactions where id = :tx)) \g /dev/null
select pg_temp.check((select sum(amount) from public.ledger_entries) = 1000, 'the opening balance is in the ledger');
commit;

-- §4 the same file again: refused, and nothing changes. Another department of the same person: their name stays as it was
select pg_temp.fails(format($$select pg_temp.register('학과 A', 'dept-a', %s, 1, 'u1@test.local', '다른 이름')$$, pg_temp.next_year()),
                     '23505: %');
select pg_temp.check((select count(*) from public.organizations) = 1, 'registered twice');
select pg_temp.register('학과 B', 'dept-b', pg_temp.next_year(), 3, 'u1@test.local', '다른 이름');
select pg_temp.check((select (y.starts_on = make_date(y.year, 3, 1) and y.ends_on = make_date(y.year + 1, 3, 1) - 1)
                      from public.fiscal_years y join public.organizations o on o.id = y.org_id where o.slug = 'dept-b'),
                     'a fiscal year from March');
select pg_temp.check((select full_name from public.profiles where user_id = pg_temp.u(1)) = '회장', 'an existing name was changed');
select 'register_department: all checks passed' as result;
