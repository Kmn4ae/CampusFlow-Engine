-- Two sessions at once (20261228..20261235): what a call does while another session's call is not committed yet.
--   1. Reordering categories and saving a budget do not wait for each other, so they cannot deadlock
--   2. Two reorders still queue
--   3. A budget approval that waited for an invite to be accepted looks at the seat again; anyone who has no seat to begin
--      with is refused without waiting
--   4. Officers who leave while another call about the same year is under way: the later call waits for the year row and
--      then goes by what the earlier one changed
--   5. A handover confirmation waits for a change of the next year's officers or status in the same way
--   6. Two officers pair one bank row with two transactions: the first pairing stays
-- Run on a fresh scratch database as a superuser, after local_supabase_stubs.sql and the migrations 20261211..20261235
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
create function pg_temp.refused(p_sql text, p_message text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        if sqlerrm = p_message then return; end if;
        raise;
    end;
    raise exception 'FAIL: [%] went through, expected "%"', p_sql, p_message;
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
select pg_temp.refused(format('select public.approve_budget(%s)', :budget), '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다');
commit;
select dblink_exec('accept', 'commit');
select pg_temp.refused('select * from public.dblink_get_result(''approve'') t(r text)', '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다');
select pg_temp.check((select status from public.budgets where id = :budget) = 'draft', 'the refused approvals changed nothing');
begin;
select pg_temp.as_user(4);
select public.approve_budget(:budget);
commit;
select pg_temp.check((select approved_by from public.budgets where id = :budget) = pg_temp.u(4), 'the new 학회장 approves it');

-- 4. Every case has an organization of its own: 2026 open, its first year, the given users as 학회장, 부학회장, 총무, 서기
insert into auth.users (id) select pg_temp.u(n) from generate_series(5, 8) n;
create function pg_temp.new_year(p_slug text, p_users int[]) returns bigint language plpgsql as $$
declare
    o bigint;
    y bigint;
begin
    insert into public.organizations (slug, name) values (p_slug, p_slug) returning id into o;
    insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
    select o, r.name, r.n, r.n = 1, r.n = 2, r.n = 3 from unnest(array['학회장', '부학회장', '총무', '서기']) with ordinality r(name, n);
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status) values (o, 2026, '2026-01-01', '2026-12-31', 'open')
    returning id into y;
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o, y, r.id, pg_temp.u(p_users[r.sort_order]), 'operator'
    from public.org_roles r where r.org_id = o and p_users[r.sort_order] is not null;
    return y;
end $$;
create function pg_temp.officers(p_year bigint) returns text language sql as
$$ select string_agg(right(user_id::text, 1), '' order by user_id) from public.memberships where fiscal_year_id = p_year and status = 'active' $$;
create function pg_temp.resign(p_year bigint, n int) returns text language sql as
$$ select format('select public.resign_membership(%s, ''사유'')', id) from public.memberships where fiscal_year_id = p_year and user_id = pg_temp.u(n) $$;
-- user n asks to remove user p_target (committed on its own, before too_late); the answer is the text of the approval
create function pg_temp.asks(p_year bigint, n int, p_target int) returns text language plpgsql as $$
declare v text;
begin
    perform pg_temp.as_user(n);
    execute (select format('select public.request_membership_removal(%s, ''사유'')', id) from public.memberships
             where fiscal_year_id = p_year and user_id = pg_temp.u(p_target)) into v;
    reset role;
    return format('select public.approve_membership_removal(%s)', v);
end $$;
-- a's call is made and not committed; b's waits for it, a commits, b's is refused
create function pg_temp.too_late(a int, p_first text, b int, p_second text, p_message text) returns void language plpgsql as $$
begin
    perform pg_temp.connect('first', a), pg_temp.connect('second', b);
    perform public.dblink_exec('first', 'begin');
    perform * from public.dblink('first', p_first) t(r text);
    perform pg_temp.send_and_wait('second', p_second);
    perform public.dblink_exec('first', 'commit');
    perform pg_temp.refused('select * from public.dblink_get_result(''second'') t(r text)', p_message);
    perform public.dblink_disconnect('first'), public.dblink_disconnect('second');
end $$;

-- the 총무 resigns, and asks for the close of the year from another screen: it must not freeze under somebody who left
select pg_temp.new_year('close-after-resign', array[5, 6, 7, 8]) as y \gset
select format('select public.request_fiscal_year_close(%s, ''메모'')', :y) as close_year \gset
select pg_temp.too_late(7, pg_temp.resign(:y, 7), 7, :'close_year', '연도 마감은 총무만 요청할 수 있습니다');
select pg_temp.check(pg_temp.officers(:y) = '568' and not exists (select 1 from public.fiscal_year_closings where fiscal_year_id = :y),
                     'the year is not frozen');
-- the other way round: the close is asked for first, so the resignation finds a frozen year
select pg_temp.new_year('resign-after-close', array[5, 6, 7, 8]) as y \gset
select format('select public.request_fiscal_year_close(%s, ''메모'')', :y) as close_year \gset
select pg_temp.too_late(7, :'close_year', 8, pg_temp.resign(:y, 8), '마감 요청 중에는 사직하거나 해임할 수 없습니다');
-- somebody who is no officer of the year (4) is refused at once, while an officer's call would wait
select pg_temp.new_year('stranger', array[5, 6, 7, 8]) as y \gset
select pg_temp.asks(:y, 5, 8) as approve_it \gset
select pg_temp.resign(:y, 8) as resign_it, replace(:'approve_it', 'approve', 'cancel') as cancel_it,
       replace(pg_temp.resign(:y, 6), 'resign_membership', 'request_membership_removal') as request_it,
       format('select public.request_fiscal_year_close(%s, ''메모'')', :y) as close_it,
       format('select public.upsert_budget_draft(%s, ''예산'', '''', ''[]'')', :y) as save_it \gset
select pg_temp.connect('first', 7);
select dblink_exec('first', 'begin');
select * from dblink('first', pg_temp.resign(:y, 7)) t(r text);
begin;
select pg_temp.as_user(4);
select pg_temp.refused(:'resign_it', '사직할 수 있는 내 직책이 없습니다'), pg_temp.refused(:'request_it', '이 연도의 임원만 할 수 있습니다'),
       pg_temp.refused(:'approve_it', '이 연도의 임원만 할 수 있습니다'), pg_temp.refused(:'cancel_it', '철회할 수 있는 해임 요청이 없습니다'),
       pg_temp.refused(:'close_it', '연도 마감은 총무만 요청할 수 있습니다'),
       pg_temp.refused(:'save_it', '예산 편성은 총무·학회장·부학회장만 할 수 있습니다');
commit;
select dblink_disconnect('first');
-- two officers approve each other's removal: the one removed first approves nothing any more
select pg_temp.new_year('crossed', array[5, 6, 7, 8]) as y \gset
select pg_temp.asks(:y, 5, 7) as removes_7, pg_temp.asks(:y, 8, 6) as removes_6 \gset
select pg_temp.too_late(6, :'removes_7', 7, :'removes_6', '이 연도의 임원만 할 수 있습니다');
select pg_temp.check(pg_temp.officers(:y) = '568', 'only the first removal took effect');
-- the requester resigns: the approval that waited must not finish the removal alone
select pg_temp.new_year('requester-leaves', array[5, 6, 7, 8]) as y \gset
select pg_temp.asks(:y, 5, 8) as removes_8 \gset
select pg_temp.too_late(5, pg_temp.resign(:y, 5), 7, :'removes_8', '진행 중인 해임 요청만 승인할 수 있습니다');
select pg_temp.check(pg_temp.officers(:y) = '678', 'the target stays');
-- two approvals of one request
select pg_temp.new_year('approved-twice', array[5, 6, 7, 8]) as y \gset
select pg_temp.asks(:y, 5, 8) as removes_8 \gset
select pg_temp.too_late(6, :'removes_8', 7, :'removes_8', '진행 중인 해임 요청만 승인할 수 있습니다');
-- the last two officers resign at once: one stays
select pg_temp.new_year('last-two', array[null, 6, 7]) as y \gset
select pg_temp.too_late(7, pg_temp.resign(:y, 7), 6, pg_temp.resign(:y, 6),
                        '마지막 남은 임원은 사직할 수 없습니다. 다른 임원이 먼저 들어와야 합니다');
-- the 부학회장 and the 학회장 resign at once: one of them stays to invite
select pg_temp.new_year('both-seats', array[5, 6, 7]) as y \gset
select pg_temp.too_late(6, pg_temp.resign(:y, 6), 5, pg_temp.resign(:y, 5),
                        '사직하면 후임을 초대할 사람이 없습니다. 비어 있는 학회장·부학회장 자리를 먼저 채워 주세요');
select pg_temp.check(pg_temp.officers(:y) = '57', 'the 학회장 stays');
-- 7 is 총무 and 서기 and gives up the 총무 seat: still an officer, but the budget that waited is no longer theirs to save
select pg_temp.new_year('budget-seat-lost', array[5, 6, 7, 7]) as y \gset
select format('select public.upsert_budget_draft(%s, ''예산'', '''', ''[]'')', :y) as save_it,
       format('select public.resign_membership(%s, ''사유'')', m.id) as resign_it
from public.memberships m join public.org_roles r on r.id = m.role_id where m.fiscal_year_id = :y and r.name = '총무' \gset
select pg_temp.too_late(7, :'resign_it', 7, :'save_it', '예산 편성은 총무·학회장·부학회장만 할 수 있습니다');
select pg_temp.check(pg_temp.officers(:y) = '567' and not exists (select 1 from public.budgets where fiscal_year_id = :y), 'nothing is saved');
-- the other seat given up instead: the budget that waited is saved
select pg_temp.new_year('budget-seat-kept', array[5, 6, 7, 7]) as y \gset
select format('select public.upsert_budget_draft(%s, ''예산'', '''', ''[]'')', :y) as save_it,
       format('select public.resign_membership(%s, ''사유'')', m.id) as resign_it
from public.memberships m join public.org_roles r on r.id = m.role_id where m.fiscal_year_id = :y and r.name = '서기' \gset
select pg_temp.connect('first', 7), pg_temp.connect('second', 7);
select dblink_exec('first', 'begin');
select * from dblink('first', :'resign_it') t(r text);
select pg_temp.send_and_wait('second', :'save_it');
select dblink_exec('first', 'commit');
select * from dblink_get_result('second') t(r text);
select pg_temp.check((select count(*) from public.budgets where fiscal_year_id = :y and created_by = pg_temp.u(7)) = 1, 'the 총무 saves it');
select dblink_disconnect('first'), dblink_disconnect('second');

-- 5. The same organizations with a closed 2025 before 2026; returns the call that confirms its handover
create function pg_temp.confirms(p_year bigint) returns text language plpgsql as $$
declare
    v bigint;
    o bigint := (select org_id from public.fiscal_years where id = p_year);
begin
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
    values (o, 2025, '2025-01-01', '2025-12-31', 'closed', now()) returning id into v;
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, status, closing_balance_krw, missing_evidence_count, duplicate_suspect_count,
                                             unlinked_bank_row_count, requested_by, approved_by, approved_at)
    values (o, v, 'closed', 0, 0, 0, 0, pg_temp.u(2), pg_temp.u(3), now()) returning id into v;
    return format('select public.acknowledge_handover(%s)', v);
end $$;
create function pg_temp.confirmed(p_year bigint) returns bigint language sql as
$$ select count(*) from public.handover_acknowledgements where next_fiscal_year_id = p_year $$;
-- they resign, or are removed, while their confirmation waits
select pg_temp.new_year('confirm-after-resign', array[5, 6, 7, 8]) as y \gset
select pg_temp.confirms(:y) as confirm_it \gset
select pg_temp.too_late(8, pg_temp.resign(:y, 8), 8, :'confirm_it', '다음 연도의 임원만 인계를 확인할 수 있습니다');
select pg_temp.check(pg_temp.confirmed(:y) = 0, 'nobody confirms after leaving');
select pg_temp.new_year('confirm-after-removal', array[5, 6, 7, 8]) as y \gset
select pg_temp.confirms(:y) as confirm_it, pg_temp.asks(:y, 5, 8) as removes_8 \gset
select pg_temp.too_late(6, :'removes_8', 8, :'confirm_it', '다음 연도의 임원만 인계를 확인할 수 있습니다');
-- the next year itself closes first
select pg_temp.new_year('confirm-after-close', array[5, 6, 7, 8]) as y \gset
select pg_temp.confirms(:y) as confirm_it \gset
begin;
select pg_temp.as_user(7);
select public.request_fiscal_year_close(:y, '메모') as c \gset
commit;
select pg_temp.too_late(5, format('select public.approve_fiscal_year_close(%s)', :c), 8, :'confirm_it',
                        '이미 마감된 연도의 임원은 인계를 확인할 수 없습니다');
-- the same person on two screens
select pg_temp.new_year('confirm-twice', array[5, 6, 7, 8]) as y \gset
select pg_temp.confirms(:y) as confirm_it \gset
select pg_temp.too_late(8, :'confirm_it', 8, :'confirm_it', '이미 인계를 확인했습니다');
select pg_temp.check(pg_temp.confirmed(:y) = 1, 'one confirmation');
-- a resignation that waited for a confirmation goes through, and the confirmation stays. Meanwhile somebody who is no
-- officer of the year (4) is refused at once
select pg_temp.new_year('resign-after-confirm', array[5, 6, 7, 8]) as y \gset
select pg_temp.confirms(:y) as confirm_it \gset
select pg_temp.connect('first', 8), pg_temp.connect('second', 8);
select dblink_exec('first', 'begin');
select * from dblink('first', :'confirm_it') t(r text);
select pg_temp.send_and_wait('second', pg_temp.resign(:y, 8));
begin;
select pg_temp.as_user(4);
select pg_temp.refused(:'confirm_it', '다음 연도의 임원만 인계를 확인할 수 있습니다');
commit;
select dblink_exec('first', 'commit');
select * from dblink_get_result('second') t(r text);
select pg_temp.check(pg_temp.confirmed(:y) = 1 and pg_temp.officers(:y) = '567', 'both went through');
select dblink_disconnect('first'), dblink_disconnect('second');

-- 6. Two expenses of the same amount, both submitted, and one withdrawal that nobody has paired yet
begin;
select pg_temp.as_user(2);
select id as food from public.categories where org_id = :org and name = '식비' \gset
select public.save_draft(null, :year, null, 'expense', :food, '2026-03-02', 5500, '첫째') as tx1,
       public.save_draft(null, :year, null, 'expense', :food, '2026-03-02', 5500, '둘째') as tx2 \gset
select public.submit_transaction(:tx1), public.submit_transaction(:tx2);
select public.import_bank_rows(:org, '[{"occurred_at": "2026-03-02 09:00:00", "type_label": "체크카드", "counterparty": "",
                                        "remit_memo": "", "out_amount": 5500, "in_amount": 0, "balance": 94500}]');
commit;
select id as bank_row from public.bank_rows where org_id = :org \gset
select pg_temp.too_late(2, format('select public.link_bank_row(%s, %s)', :bank_row, :tx1),
                        3, format('select public.link_bank_row(%s, %s)', :bank_row, :tx2), '이미 다른 거래와 연결된 은행 내역입니다');
select pg_temp.check((select transaction_id from public.bank_rows where id = :bank_row) = :tx1
                     and (select count(*) from public.audit_log where table_name = 'bank_rows' and row_id = :bank_row) = 1,
                     'only the first pairing took effect');

select dblink_disconnect(c) from unnest(dblink_get_connections()) c;
select 'concurrency: all checks passed' as result;
