-- Two sessions at once (20261228): what a call does while another session's call is not committed yet.
--   1. Reordering categories and saving a budget do not wait for each other, so they cannot deadlock
--   2. Two reorders still queue
--   3. A budget approval that waited for an invite to be accepted looks at the seat again; anyone who has no seat to begin
--      with is refused without waiting
-- Run on a fresh scratch database as a superuser, after local_supabase_stubs.sql and the migrations 20261211..20261228
-- (or schema.sql):  psql -v ON_ERROR_STOP=1 -f concurrency_test.sql
-- The other sessions are dblink connections to this server. They see committed rows only, so this file commits its rows.
-- dept-a 2026 open: 2 총무, 3 부학회장, nobody in the 학회장 seat until 4 accepts the invite.
\set ON_ERROR_STOP 1
create extension if not exists dblink;
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id, email, email_confirmed_at)
select pg_temp.u(n), 'u' || n || '@test.local', now() from generate_series(2, 4) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A') returning id as org \gset
select private.seed_default_categories(:org);
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
values (:org, '학회장', 1, true, false, false), (:org, '부학회장', 2, false, true, false), (:org, '총무', 3, false, false, true);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
values (:org, 2026, '2026-01-01', '2026-12-31', 'open') returning id as year \gset
insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
select :org, :year, r.id, pg_temp.u(case r.name when '총무' then 2 else 3 end), 'operator'
from public.org_roles r where r.name <> '학회장';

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
-- another session, signed in as user n; a wait this file does not expect ends as a lock timeout
create function pg_temp.connect(p_name text, n int) returns void language plpgsql as $$
begin
    perform public.dblink_connect(p_name, format('host=%s port=%s dbname=%s user=%s',
        split_part(current_setting('unix_socket_directories'), ',', 1), current_setting('port'), current_database(), current_user));
    perform public.dblink_exec(p_name, format('set request.jwt.claim.sub = %L; set role authenticated; set lock_timeout = ''5s''',
                                              pg_temp.u(n)));
end $$;
-- starts a call in another session and returns once it waits for a lock
create function pg_temp.send_and_wait(p_name text, p_sql text) returns void language plpgsql as $$
declare v_pid int := (select pid from public.dblink(p_name, 'select pg_backend_pid()') t(pid int));
begin
    perform public.dblink_send_query(p_name, p_sql);
    for i in 1..250 loop
        if cardinality(pg_blocking_pids(v_pid)) > 0 then return; end if;
        perform pg_sleep(0.02);
    end loop;
    raise exception 'FAIL: [%] was expected to wait for the other session', p_sql;
end $$;
create function pg_temp.no_seat(p_sql text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        if sqlerrm = '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다' then return; end if;
        raise;
    end;
    raise exception 'FAIL: [%] approved the budget', p_sql;
end $$;
set lock_timeout = '5s';

select array_agg(id order by sort_order desc) as reversed,
       jsonb_agg(jsonb_build_object('category_id', id, 'planned_amount_krw', 1000)) as lines
from public.categories where kind = 'expense' \gset
select format('select public.upsert_budget_draft(%s, ''예산'', '''', %L)', :year, :'lines') as save_budget \gset

-- 1. A budget line takes a key-share lock on its category through the foreign key. In each direction the first call is
--    still uncommitted when the second one runs
select pg_temp.connect('budget', 2);
select dblink_exec('budget', 'begin');
select id from dblink('budget', :'save_budget') t(id bigint);
begin;
select pg_temp.as_user(2);
select public.reorder_categories(:year, 'expense', :'reversed');
reset role;
select dblink_exec('budget', 'rollback');
select id as budget from dblink('budget', :'save_budget') t(id bigint) \gset
commit;
select pg_temp.check((select array_agg(id order by sort_order) from public.categories where kind = 'expense') = :'reversed'::bigint[]
                     and (select status from public.budgets where id = :budget) = 'draft', 'both calls went through');

-- 2. Both reorders ask for the order that is already there: the lock itself is all the second one can wait for
select pg_temp.connect('reorder', 3);
select format('select public.reorder_categories(%s, ''expense'', %L)', :year, :'reversed') as same_order \gset
begin;
select pg_temp.as_user(2);
:same_order;
reset role;
select pg_temp.send_and_wait('reorder', :'same_order');
commit;
select * from dblink_get_result('reorder') t(r text);

-- 3. The 부학회장 stands in while the 학회장 seat is empty. The new 학회장 accepts first and has not committed yet: the
--    approval passes its first check, waits for the year row, and must then see that the seat is taken
begin;
select pg_temp.as_user(3);
select public.create_officer_invite(:year, (select id from public.org_roles where can_approve), 'u4@test.local') ->> 'token' as token \gset
commit;
select pg_temp.connect('accept', 4), pg_temp.connect('approve', 3);
select dblink_exec('accept', 'begin');
select r from dblink('accept', format('select public.accept_officer_invite(%L, ''새 학회장'')', :'token')) t(r jsonb);
select pg_temp.send_and_wait('approve', format('select public.approve_budget(%s)', :budget));
begin;
select pg_temp.as_user(2);
select pg_temp.no_seat(format('select public.approve_budget(%s)', :budget));
commit;
select dblink_exec('accept', 'commit');
select pg_temp.no_seat('select * from public.dblink_get_result(''approve'') t(r text)');
select pg_temp.check((select status from public.budgets where id = :budget) = 'draft', 'the refused approvals changed nothing');
begin;
select pg_temp.as_user(4);
select public.approve_budget(:budget);
commit;
select pg_temp.check((select approved_by from public.budgets where id = :budget) = pg_temp.u(4), 'the new 학회장 approves it');

select dblink_disconnect(c) from unnest(dblink_get_connections()) c;
select 'concurrency: all checks passed' as result;
