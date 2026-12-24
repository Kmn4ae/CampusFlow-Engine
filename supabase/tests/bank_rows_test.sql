-- Step 4-1: bank statement rows (20261217_bank_rows.sql).
--   1. import_bank_rows: a chained statement is stored (time read as KST, same-second rows kept apart by the
--      balance); importing it again, or an overlapping file, adds only the new rows
--   2. Malformed files are refused whole with a line number and no values: balance chain, time order, direction,
--      date, amounts, unknown keys, length, 1~5000 rows
--   3. A file that does not continue the stored statement is refused unless allowed (adjacent files pass)
--   4. Who imports and who reads (roster rules); direct writes refused; rows never deleted
--   5. link_bank_row / unlink_bank_row: direction and amount, submitted records only, one row per transaction,
--      a paired row keeps its transaction until it is unpaired (20261235), open-year officers only
--   6. The log of a pairing keeps neither the 보낸분/받는분 nor the 송금메모, and follows the roster
--   (1b also: ids follow the file's order within one second, 20261222)
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261217:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql [... through 20261235_bank_row_no_overwrite_link.sql] -f bank_rows_test.sql
-- Same fixture as students_fees_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; 2027 pending: 6 총무;
-- dept-b 2026 open: 4, 5, 7; 8 has no membership; 9: 총무 of dept-a's closed 2025 only). Names and memos are made up.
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
select pg_temp.add_member('dept-a', 2025, '총무', 9);

create function pg_temp.org(p_slug text) returns bigint language sql security definer as
$$ select id from public.organizations where slug = p_slug $$;
create function pg_temp.stu(p_slug text, p_no text) returns bigint language sql security definer as
$$ select s.id from public.students s where s.org_id = pg_temp.org(p_slug) and s.student_no = p_no $$;
create function pg_temp.st(p_id bigint) returns public.students language sql security definer as
$$ select * from public.students where id = p_id $$;
create function pg_temp.r(p_no text, p_name text, p_status text default 'enrolled') returns jsonb language sql as
$$ select jsonb_build_object('student_no', p_no, 'name', p_name, 'status', p_status) $$;
create function pg_temp.roster(p_slug text, p_rows jsonb, p_digits int default 4) returns jsonb language sql as
$$ select public.import_roster(pg_temp.org(p_slug), p_rows, p_digits) $$;
create function pg_temp.links(p_id bigint, p_links jsonb) returns void language sql as
$$ select public.set_payment_links(p_id, p_links) $$;
create function pg_temp.link(p_slug text, p_no text, p_amount bigint) returns jsonb language sql as
$$ select jsonb_build_object('student_id', pg_temp.stu(p_slug, p_no), 'amount', p_amount) $$;
create function pg_temp.n_links(p_id bigint) returns bigint language sql security definer as
$$ select count(*) from public.student_payments where transaction_id = p_id $$;
-- What a student has paid: past payments plus links of approved deposits (as the screen computes it)
create function pg_temp.paid(p_id bigint) returns bigint language sql security definer as $$
    select coalesce(sum(sp.amount), 0) from public.student_payments sp
    where sp.student_id = p_id
      and (sp.source = 'legacy' or exists (select 1 from public.ledger_entries e where e.id = sp.transaction_id))
$$;
create function pg_temp.seen(n int, p_sql text) returns bigint language plpgsql as $$
declare v bigint;
begin
    perform pg_temp.as_user(n);
    execute p_sql into v;
    reset role;
    return v;
end $$;
create function pg_temp.save(p_id bigint, p_kind text, p_cat bigint, p_amount bigint) returns bigint language sql as $$
    select public.save_draft(p_id, pg_temp.year_id('dept-a', 2026), null, p_kind, p_cat, '2026-03-02', p_amount, '적요')
$$;


-- One statement row as the API sends it
create function pg_temp.b(p_ts text, p_out bigint, p_in bigint, p_bal bigint, p_cp text default '', p_memo text default '',
                          p_label text default '체크카드') returns jsonb language sql as
$$ select jsonb_build_object('occurred_at', p_ts, 'type_label', p_label, 'counterparty', p_cp, 'remit_memo', p_memo,
                             'out_amount', p_out, 'in_amount', p_in, 'balance', p_bal) $$;
create function pg_temp.imp(p_slug text, p_rows jsonb, p_gap boolean default false) returns jsonb language sql as
$$ select public.import_bank_rows(pg_temp.org(p_slug), p_rows, p_gap) $$;
create function pg_temp.nrows(p_slug text) returns bigint language sql security definer as
$$ select count(*) from public.bank_rows where org_id = pg_temp.org(p_slug) $$;
create function pg_temp.brow(p_slug text, p_bal bigint) returns bigint language sql security definer as
$$ select id from public.bank_rows where org_id = pg_temp.org(p_slug) and balance = p_bal $$;
create function pg_temp.bt(p_id bigint) returns bigint language sql security definer as
$$ select transaction_id from public.bank_rows where id = p_id $$;
create function pg_temp.nlog(p_row bigint) returns bigint language sql security definer as
$$ select count(*) from public.audit_log where table_name = 'bank_rows' and row_id = p_row $$;
create function pg_temp.sub(p_id bigint) returns text language sql as $$ select public.submit_transaction(p_id) $$;
create function pg_temp.lnk(p_row bigint, p_tx bigint) returns void language sql as $$ select public.link_bank_row(p_row, p_tx) $$;

-- 1. import: starting balance 1,000,000; the first two rows share a second and differ by balance
do $$
declare
    f jsonb := jsonb_build_array(
        pg_temp.b('2026-03-02 09:00:00', 0, 300000, 1300000, '가나다', '김가나2021000001', '전자금융'),
        pg_temp.b('2026-03-02 09:00:00', 5500, 0, 1294500, '편의점'),
        pg_temp.b('2026-03-03 10:00:00', 0, 300000, 1594500, '라마바', '-'),
        pg_temp.b('2026-03-04 12:30:00', 20000, 0, 1574500, '인쇄소'));
    r jsonb;
begin
    perform pg_temp.as_user(2);
    r := pg_temp.imp('dept-a', f);
    perform pg_temp.check(r = '{"added": 4, "skipped": 0}', 'a chained statement is stored');
    reset role;
    perform pg_temp.check((select occurred_at = '2026-03-02 00:00:00+00' from public.bank_rows where balance = 1300000),
                          'the printed time is Korean time');
    perform pg_temp.check((select imported_by = pg_temp.u(2) from public.bank_rows where balance = 1300000), 'importer recorded');
    perform pg_temp.check((select count(*) from public.bank_rows where occurred_at = '2026-03-02 00:00:00+00') = 2,
                          'two rows of the same second are both kept');
    perform pg_temp.as_user(1);
    r := pg_temp.imp('dept-a', f);
    perform pg_temp.check(r = '{"added": 0, "skipped": 4}', 'importing the same file again changes nothing');
    r := pg_temp.imp('dept-a', jsonb_build_array(f->2, f->3, pg_temp.b('2026-03-05 08:00:00', 4500, 0, 1570000, '식당')));
    perform pg_temp.check(r = '{"added": 1, "skipped": 2}', 'an overlapping file adds only the new row');
    reset role;
    perform pg_temp.check(pg_temp.nrows('dept-a') = 5, 'five rows stored');
end $$;

-- 1b. A deposit, a withdrawal and a deposit of 100 in one second leave two equal-looking rows; neither is a repeat
do $$
declare
    f jsonb := jsonb_build_array(
        pg_temp.b('2026-06-10 09:00:00', 0, 100, 100, '가'), pg_temp.b('2026-06-10 09:00:00', 100, 0, 0, '나'),
        pg_temp.b('2026-06-10 09:00:00', 0, 100, 100, '다'));
begin
    perform pg_temp.as_user(5);
    perform pg_temp.check(pg_temp.imp('dept-c', f) = '{"added": 3, "skipped": 0}', 'all three rows of the second are stored');
    perform pg_temp.check(pg_temp.imp('dept-c', f) = '{"added": 0, "skipped": 3}', 'and importing them again adds none');
    reset role;
    perform pg_temp.check(pg_temp.nrows('dept-c') = 3, 'dept-c has three rows');
    -- 20261222: ids follow the file, not the amounts (the file's second row is the withdrawal, which sorts last by amount)
    perform pg_temp.check((select array_agg(counterparty order by id) from public.bank_rows
                           where org_id = (select id from public.organizations where slug = 'dept-c')) = array['가', '나', '다'],
                          'rows of one second get their ids in file order');
end $$;

-- 2. Malformed files: refused whole, naming the line
do $$
declare
    ok1 jsonb := pg_temp.b('2026-04-01 09:00:00', 0, 1000, 1571000, '가', '');
    ok2 jsonb := pg_temp.b('2026-04-01 09:00:10', 500, 0, 1570500, '나', '');
    n bigint := pg_temp.nrows('dept-a');
begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(ok1, pg_temp.b('2026-04-01 09:00:10', 500, 0, 1570400))), '%2번째 줄에서 잔액이%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(ok1, ok2, pg_temp.b('2026-04-01 09:00:05', 0, 10, 1570510))), '%3번째 줄에서 잔액이%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(pg_temp.b('2026-04-01 09:00:00', 5, 5, 1571000))), '%1번째 줄의 금액%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(pg_temp.b('2026-04-01 09:00:00', 0, 0, 1571000))), '%1번째 줄의 금액%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(ok1, jsonb_set(ok2, '{out_amount}', '"-500"'))), '%2번째 줄의 금액%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{in_amount}', '1000.5'))), '%1번째 줄의 금액%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{balance}', 'null'))), '%1번째 줄의 금액%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{occurred_at}', '"2026.04.01 09:00:00"'))), '%1번째 줄의 거래일시%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{occurred_at}', '"2026-13-01 09:00:00"'))), '%1번째 줄의 거래일시%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(ok1, jsonb_set(ok2, '{occurred_at}', '"2026-02-30 09:00:00"'))), '%2번째 줄의 거래일시%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(ok1, ok1 || '{"account_no": "1"}')), '%2번째 줄에 알 수 없는 항목%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{remit_memo}', to_jsonb(repeat('가', 101))))), '%1번째 줄의 적요%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        jsonb_build_array(jsonb_set(ok1, '{counterparty}', '5'))), '%1번째 줄의 적요%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a', jsonb_build_array(ok1, '"x"'::jsonb)),
                          '%2번째 줄이 올바르지 않습니다%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a', '[]'), '%1~5000건%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a', '{"a": 1}'), '%1~5000건%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
        (select jsonb_agg(ok1) from generate_series(1, 5001))), '%1~5000건%');
    begin
        perform pg_temp.imp('dept-a', jsonb_build_array(jsonb_set(ok1, '{occurred_at}', '"가나다라"')));
        raise exception 'FAIL: a bad date was accepted';
    exception when others then
        perform pg_temp.check(sqlerrm like '%1번째 줄의 거래일시%' and sqlerrm not like '%가나다라%',
                              'error text names the line, not the value');
    end;
    reset role;
    perform pg_temp.check(pg_temp.nrows('dept-a') = n, 'refused files store nothing');
end $$;

-- 3. Continuing the stored statement. dept-b starts with one row (balance 500,000 after the first deposit)
do $$
begin
    perform pg_temp.as_user(5);
    perform pg_temp.check(pg_temp.imp('dept-b', jsonb_build_array(pg_temp.b('2026-05-10 09:00:00', 0, 500000, 500000, '가')))
                          = '{"added": 1, "skipped": 0}', 'the first import needs nothing to continue');
    perform pg_temp.check(pg_temp.imp('dept-b', jsonb_build_array(pg_temp.b('2026-05-11 09:00:00', 1000, 0, 499000)))
                          = '{"added": 1, "skipped": 0}', 'a file that continues the stored statement is accepted');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb)', 'dept-b',
        jsonb_build_array(pg_temp.b('2026-07-01 09:00:00', 1000, 0, 100000))), '%이어지지 않습니다%');
    perform pg_temp.fails(format('select pg_temp.imp(%L, %L::jsonb, null)', 'dept-b',
        jsonb_build_array(pg_temp.b('2026-07-01 09:00:00', 1000, 0, 100000))), '%이어지지 않습니다%');
    perform pg_temp.check(pg_temp.imp('dept-b', jsonb_build_array(pg_temp.b('2026-07-01 09:00:00', 1000, 0, 100000)), true)
                          = '{"added": 1, "skipped": 0}', 'a gap is allowed when the officer says so');
    -- an older file ending at the balance the stored statement started from (0) joins it from before
    perform pg_temp.check(pg_temp.imp('dept-b', jsonb_build_array(pg_temp.b('2026-05-09 09:00:00', 0, 100, 100),
                                                                  pg_temp.b('2026-05-09 10:00:00', 100, 0, 0)))
                          = '{"added": 2, "skipped": 0}', 'an older file that ends where the stored one begins is accepted');
    reset role;
    perform pg_temp.check(pg_temp.nrows('dept-b') = 5, 'dept-b has five rows');
end $$;

-- 4. Who imports, who reads, direct writes
do $$
declare
    f text := format('select pg_temp.imp(%L, %L::jsonb)', 'dept-a',
                     jsonb_build_array(pg_temp.b('2026-06-01 09:00:00', 0, 100, 1570100)));
    c text := 'select count(*) from public.bank_rows';
begin
    perform pg_temp.as_user(8);
    perform pg_temp.fails(f, '%가져올 권한이 없습니다%');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(f, '%가져올 권한이 없습니다%');
    perform pg_temp.as_user(6);
    perform pg_temp.fails(f, '%가져올 권한이 없습니다%');
    perform pg_temp.as_user(9);
    perform pg_temp.fails(f, '%가져올 권한이 없습니다%');
    reset role;
    set local role authenticated;
    perform set_config('request.jwt.claim.sub', '', true);
    perform pg_temp.fails(f, '%가져올 권한이 없습니다%');
    reset role;
    set local role anon;
    perform pg_temp.fails(f, '42501:%');
    perform pg_temp.fails(c, '42501:%');
    reset role;
    perform pg_temp.check(pg_temp.seen(1, c) = 5 and pg_temp.seen(2, c) = 5 and pg_temp.seen(3, c) = 5,
                          'open-year officers read the rows');
    perform pg_temp.check(pg_temp.seen(6, c) = 5, 'so does the pending year''s officer');
    perform pg_temp.check(pg_temp.seen(9, c) = 0 and pg_temp.seen(8, c) = 0, 'a past officer and an outsider read none');
    perform pg_temp.check(pg_temp.seen(4, c || ' where org_id = ' || pg_temp.org('dept-a')) = 0
                          and pg_temp.seen(4, c) = 5, 'another organization''s officer reads only their own');
    perform pg_temp.as_user(2);
    perform pg_temp.fails($q$insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by)
                             values (1, now(), 0, 1, 1, '00000000-0000-0000-0000-000000000002')$q$, '42501:%');
    perform pg_temp.fails('update public.bank_rows set balance = 1', '42501:%');
    perform pg_temp.fails('delete from public.bank_rows', '42501:%');
    reset role;
    perform pg_temp.fails('delete from public.bank_rows', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.bank_rows', '%수정하거나 삭제할 수 없습니다%');
end $$;

-- 5. Pairing with ledger transactions (dept-a). 총무(2) writes, 학회장(1) approves
do $$
declare
    row_in1 bigint := pg_temp.brow('dept-a', 1300000);
    row_out bigint := pg_temp.brow('dept-a', 1294500);
    row_in2 bigint := pg_temp.brow('dept-a', 1594500);
    row_out2 bigint := pg_temp.brow('dept-a', 1574500);
    te bigint; te3 bigint; ti5 bigint; n0 bigint; ti bigint; tw bigint; tc bigint; tv bigint; tb bigint; te2 bigint; tdraft bigint;
begin
    perform pg_temp.as_user(2);
    tdraft := pg_temp.draft('dept-a', 'expense', 5500);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tdraft), '%제출된 거래만%');
    te := pg_temp.draft('dept-a', 'expense', 5500); perform pg_temp.sub(te);
    te3 := pg_temp.draft('dept-a', 'expense', 5500); perform pg_temp.sub(te3);
    te2 := pg_temp.draft('dept-a', 'expense', 20000); perform pg_temp.sub(te2);
    tw := pg_temp.draft('dept-a', 'expense', 5600); perform pg_temp.sub(tw);
    ti := pg_temp.draft('dept-a', 'income', 300000); perform pg_temp.sub(ti);
    tc := pg_temp.draft('dept-a', 'expense', 5500); perform pg_temp.sub(tc); perform public.cancel_transaction(tc);
    ti5 := pg_temp.draft('dept-a', 'income', 5500); perform pg_temp.sub(ti5);

    -- while the row is free: what it does not match is refused for that reason
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, ti), '%방향과 금액이 같은 거래만%');
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, ti5), '%방향과 금액이 같은 거래만%');
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tw), '%방향과 금액이 같은 거래만%');
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in1, te2), '%방향과 금액이 같은 거래만%');
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tc), '%제출된 거래만%');
    perform pg_temp.lnk(row_out, te);
    perform pg_temp.check(pg_temp.bt(row_out) = te, 'a withdrawal is paired with the same-amount expense');
    perform pg_temp.lnk(row_out2, te2);
    -- a deposit; the other 300,000 row cannot take the same transaction
    perform pg_temp.lnk(row_in1, ti);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in2, ti), '%이미 다른 은행 내역과 연결%');
    -- a paired row keeps its transaction; unpaired, it takes another one and the freed transaction can be paired again
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, te3), 'P0001: 이미 다른 거래와 연결된 은행 내역입니다');
    perform pg_temp.check(pg_temp.bt(row_out) = te, 'a paired row keeps its transaction');
    perform public.unlink_bank_row(row_out);
    perform pg_temp.lnk(row_out, te3);
    perform pg_temp.check(pg_temp.bt(row_out) = te3, 'an unpaired row takes another transaction');
    perform public.unlink_bank_row(row_out);
    perform pg_temp.lnk(row_out, te);
    perform pg_temp.check(pg_temp.bt(row_out) = te, 'the freed transaction can be paired again');
    -- repeating the same pairing is not a change: no new log row
    n0 := pg_temp.nlog(row_out);
    perform pg_temp.lnk(row_out, te);
    perform pg_temp.check(pg_temp.bt(row_out) = te and pg_temp.nlog(row_out) = n0, 'pairing the same pair again logs nothing');
    -- an approved transaction can be paired too; a void request cannot
    perform pg_temp.as_user(1);
    perform pg_temp.sign(te);
    perform pg_temp.as_user(2);
    perform pg_temp.check((pg_temp.tx(te)).status = 'approved', 'setup: te approved');
    tv := public.request_void(te, '취소 사유');
    perform public.unlink_bank_row(row_out);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tv), '%제출된 거래만%');
    perform pg_temp.lnk(row_out, te);
    perform pg_temp.check(pg_temp.bt(row_out) = te, 'an approved transaction can be paired');
    -- another organization's transaction
    perform pg_temp.as_user(5);
    tb := pg_temp.draft('dept-b', 'expense', 5500); perform pg_temp.sub(tb);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tb), '%거래를 찾을 수 없습니다%');
    -- an officer who works in both organizations: only the organization match refuses dept-b's transaction
    reset role;
    perform pg_temp.revoke_member(7, '부학회장');
    perform pg_temp.add_member('dept-b', 2026, '부학회장', 2);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out, tb), '%거래를 찾을 수 없습니다%');
    -- any officer of the open year may pair and unpair (here 부학회장 moves ti from one deposit to the other)
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.unlink_bank_row(%s)', 999999), '%은행 내역을 찾을 수 없습니다%');
    perform public.unlink_bank_row(row_in1);
    perform public.unlink_bank_row(row_in1);
    perform pg_temp.check(pg_temp.bt(row_in1) is null, 'unlinking clears the pair, twice is fine');
    perform pg_temp.lnk(row_in2, ti);
    perform pg_temp.check(pg_temp.bt(row_in2) = ti, 'an open-year officer who did not write it can pair');
    -- not the pending year's officer, a past officer, an outsider, another organization's officer
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in1, te2), '%거래를 찾을 수 없습니다%');
    perform pg_temp.fails(format('select public.unlink_bank_row(%s)', row_in2), '%고칠 권한이 없습니다%');
    perform pg_temp.as_user(9);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in1, te2), '%은행 내역을 찾을 수 없습니다%');
    perform pg_temp.fails(format('select public.unlink_bank_row(%s)', row_in2), '%은행 내역을 찾을 수 없습니다%');
    perform pg_temp.as_user(8);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in1, te2), '%은행 내역을 찾을 수 없습니다%');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_in1, te2), '%은행 내역을 찾을 수 없습니다%');
    perform pg_temp.fails(format('select public.unlink_bank_row(%s)', row_in2), '%은행 내역을 찾을 수 없습니다%');
    reset role;
    perform pg_temp.check(pg_temp.bt(row_in2) = ti and pg_temp.bt(row_out) = te, 'refused calls changed nothing');
    perform pg_temp.put('row_in2', row_in2);
end $$;

-- 6. The log of a pairing: no 보낸분/받는분, no 송금메모; read like the roster
do $$
declare
    q text := 'select count(*) from public.audit_log where table_name = ''bank_rows''';
begin
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'bank_rows') > 0, 'pairings are logged');
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'bank_rows'
                           and (new_row ? 'counterparty' or new_row ? 'remit_memo' or old_row ? 'counterparty'
                                or old_row ? 'remit_memo' or new_row::text like '%김가나%' or new_row::text like '%가나다%')) = 0,
                          'the log keeps no name and no memo');
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'bank_rows' and new_row ? 'transaction_id') > 0,
                          'but it keeps the pairing');
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'bank_rows' and op = 'INSERT') = 0,
                          'an import writes no per-row log (imported_by / imported_at are on the row)');
    perform pg_temp.check(pg_temp.seen(1, q) > 0 and pg_temp.seen(6, q) > 0, 'officers of the open and pending year read it');
    perform pg_temp.check(pg_temp.seen(9, q) = 0 and pg_temp.seen(8, q) = 0 and pg_temp.seen(4, q) = 0,
                          'a past officer, an outsider and another organization read none');
end $$;

-- 7. A pairing ends with its transaction (20261220): rejected, cancelled, voided or replaced transactions release their bank row
do $$
declare
    row_out2 bigint := pg_temp.brow('dept-a', 1574500);  -- paired with te2 (20,000, submitted) in section 5
    row_out bigint := pg_temp.brow('dept-a', 1294500);   -- paired with te (5,500, approved; a void request is pending)
    row_in2 bigint := pg_temp.get('row_in2');            -- paired with ti (300,000, submitted)
    row_in1 bigint := pg_temp.brow('dept-a', 1300000);   -- free
    te2 bigint := pg_temp.bt(row_out2);
    te bigint := pg_temp.bt(row_out);
    ti bigint := pg_temp.bt(row_in2);
    tv bigint; tr bigint; tn bigint;
begin
    perform pg_temp.check(te2 is not null and te is not null and ti is not null, 'setup: three pairings from section 5');
    -- reject: the approver sends te2 back, the withdrawal is unpaired and the author cannot keep the old pairing by editing
    perform pg_temp.as_user(1);
    perform pg_temp.reject(te2, '사유');
    perform pg_temp.check(pg_temp.bt(row_out2) is null, 'a rejected transaction releases its bank row');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.lnk(%s, %s)', row_out2, te2), '%제출된 거래만%');
    -- cancel
    perform public.cancel_transaction(ti);
    perform pg_temp.check(pg_temp.bt(row_in2) is null, 'a cancelled transaction releases its bank row');
    -- void: approving the void request voids te
    tv := (select id from public.transactions where replaces_id = te and action = 'void');
    perform pg_temp.as_user(1);
    perform pg_temp.sign(tv);
    perform pg_temp.check((pg_temp.tx(te)).status = 'voided', 'setup: te voided');
    perform pg_temp.check(pg_temp.bt(row_out) is null, 'a voided transaction releases its bank row');
    -- replace: a revision of an approved, paired deposit takes over when approved; the pairing is released (not moved)
    perform pg_temp.as_user(2);
    tr := pg_temp.draft('dept-a', 'income', 300000); perform pg_temp.sub(tr);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(tr);
    perform pg_temp.as_user(2);
    perform pg_temp.lnk(row_in1, tr);
    perform pg_temp.check(pg_temp.bt(row_in1) = tr, 'setup: the approved deposit is paired');
    tn := pg_temp.draft('dept-a', 'income', 300000, '2026-03-02', tr);
    perform pg_temp.sub(tn);
    perform pg_temp.check(pg_temp.bt(row_in1) = tr, 'a revision still waiting for approval changes nothing');
    perform pg_temp.as_user(1);
    perform pg_temp.sign(tn);
    perform pg_temp.check((pg_temp.tx(tr)).status = 'replaced', 'setup: the revision replaced the original');
    perform pg_temp.check(pg_temp.bt(row_in1) is null, 'a replaced transaction releases its bank row');
    perform pg_temp.as_user(2);
    perform pg_temp.lnk(row_in1, tn);
    perform pg_temp.check(pg_temp.bt(row_in1) = tn, 'the officer pairs the bank row with the new transaction');
    -- the release is logged like any pairing change, without a name or a memo
    reset role;
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'bank_rows' and row_id = row_out
                           and new_row ->> 'transaction_id' is null) > 0, 'the release is logged');
end $$;

select 'bank_rows_test: all checks passed' as result;
