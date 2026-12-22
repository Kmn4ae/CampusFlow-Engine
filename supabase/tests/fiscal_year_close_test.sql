-- Step 6-1: year-end close, freeze, automatic carryover (20261223_fiscal_year_close_and_handover.sql).
--   1. The table: no direct writes, rows never deleted, a decided request never changes, the constraints
--   2. check_fiscal_year_close_readiness: who may look, the numbers of an empty year
--   3. Hard blocks (CHK-01 / 02 / 06): each stops the request; leavers' drafts and rejections do not
--   4. Soft warnings (CHK-03 / 04 / 05): counted into the snapshot, a note is required, the bank balance difference
--   5. request_fiscal_year_close: 총무 only, once per year; the year freezes (the freeze of every write RPC is in
--      security_baseline_test §2b); prepare_next_fiscal_year keeps working while frozen
--   6. cancel_fiscal_year_close: requester or 학회장 seat, thaws at once; asking again is allowed
--   7. approve_fiscal_year_close: 학회장 seat only, not the requester, checked again, year closed for good
--   8. prepare_next_fiscal_year / open_next_fiscal_year: pending year, automatic carryover, proxy seat, the order
--   9. The audit log and who reads the closings
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261221 (20261222 is independent):
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql -f ../migrations/20261218_event_fees.sql -f ../migrations/20261219_refund_engine.sql \
--        -f ../migrations/20261220_pre_step6_hardening.sql -f ../migrations/20261221_rls_initplan_and_indexes.sql \
--        -f ../migrations/20261223_fiscal_year_close_and_handover.sql -f fiscal_year_close_test.sql
-- Fixture: dept-a 2025 closed, 2026 open (1 학회장, 2 총무, 3 부학회장), 2027 pending (6 총무); dept-b 2026 open (4 학회장,
-- 5 총무, 7 부학회장); dept-c 2026 open (5 총무, 9 부학회장, no 학회장); 8 has no membership.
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
create function pg_temp.revoke_member(p_user int, p_slug text, p_role text) returns void
language sql as $$
    update public.memberships m set status = 'revoked', revoked_at = now(), revoked_reason = '테스트'
    from public.org_roles r, public.organizations o
    where r.id = m.role_id and o.id = m.org_id and o.slug = p_slug and r.name = p_role
      and m.user_id = pg_temp.u(p_user) and m.status = 'active';
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-b', 2026, '학회장', 4), pg_temp.add_member('dept-b', 2026, '총무', 5),
       pg_temp.add_member('dept-b', 2026, '부학회장', 7),
       pg_temp.add_member('dept-c', 2026, '총무', 5), pg_temp.add_member('dept-c', 2026, '부학회장', 9);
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
create function pg_temp.org_id(p_slug text) returns bigint language sql security definer as
$$ select id from public.organizations where slug = p_slug $$;
create function pg_temp.cat(p_slug text, p_kind text, p_name text) returns bigint language sql security definer as
$$ select c.id from public.categories c join public.organizations o on o.id = c.org_id
   where o.slug = p_slug and c.kind = p_kind and c.name = p_name $$;
create function pg_temp.tx(p_id bigint) returns public.transactions language sql security definer as
$$ select * from public.transactions where id = p_id $$;
create function pg_temp.draft(p_slug text, p_kind text, p_amount bigint, p_on date default '2026-03-02')
returns bigint language sql as $$
    select public.save_draft(null, pg_temp.year_id(p_slug, 2026), null, p_kind,
        case p_kind when 'income' then pg_temp.cat(p_slug, 'income', '학생회비')
                    when 'expense' then pg_temp.cat(p_slug, 'expense', '식비') end,
        p_on, p_amount, '적요');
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
        if (sqlstate || ': ' || sqlerrm) not like p_like then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_like;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_like;
end $$;
create function pg_temp.sign(p_id bigint) returns text language sql as
$$ select public.sign_transaction(p_id, (pg_temp.tx(p_id)).updated_at) $$;
create function pg_temp.reject(p_id bigint, p_reason text) returns void language sql as
$$ select public.reject_transaction(p_id, p_reason, (pg_temp.tx(p_id)).updated_at) $$;
create table pg_temp.ids (name text primary key, id bigint);
create function pg_temp.put(p_name text, p_id bigint) returns bigint language sql security definer as
$$ insert into pg_temp.ids values (p_name, p_id) on conflict (name) do update set id = excluded.id returning id $$;
create function pg_temp.get(p_name text) returns bigint language sql security definer as
$$ select id from pg_temp.ids where name = p_name $$;
-- The numbers of one year as user n sees them
create function pg_temp.ready(n int, p_slug text, p_year int default 2026) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    perform pg_temp.as_user(n);
    r := public.check_fiscal_year_close_readiness(pg_temp.year_id(p_slug, p_year));
    reset role;
    return r;
end $$;
-- An approved row of one organization: author n writes it (총무 skips the confirm step), 학회장 m signs
create function pg_temp.approved(p_slug text, p_kind text, p_amount bigint, p_author int, p_signer int,
                                 p_on date default '2026-03-02') returns bigint language plpgsql as $$
declare id bigint;
begin
    perform pg_temp.as_user(p_author);
    id := pg_temp.draft(p_slug, p_kind, p_amount, p_on);
    perform public.submit_transaction(id);
    perform pg_temp.as_user(p_signer);
    perform pg_temp.check(pg_temp.sign(id) = 'approved', 'setup: approved row');
    reset role;
    return id;
end $$;
create function pg_temp.closing(p_slug text, p_year int default 2026) returns public.fiscal_year_closings
language sql security definer as $$
    select c from public.fiscal_year_closings c
    where c.fiscal_year_id = pg_temp.year_id(p_slug, p_year) and c.status in ('requested', 'closed')
$$;

-- 1. The table ----------------------------------------------------------------------------------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    o bigint := pg_temp.org_id('dept-a');
begin
    -- direct writes of a signed-in officer
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by) values (%s, %s, 0, 0, 0, 0, %L)',
        o, y, pg_temp.u(2)), '42501%');
    perform pg_temp.fails('update public.fiscal_year_closings set status = ''closed''', '42501%');
    perform pg_temp.fails('delete from public.fiscal_year_closings', '42501%');
    perform pg_temp.fails('truncate public.fiscal_year_closings', '42501%');
    reset role;
    set local role anon;
    perform pg_temp.fails('select * from public.fiscal_year_closings', '42501%');
    reset role;

    -- the privileges themselves (the policy and the missing grants both say no to writes)
    perform pg_temp.check(has_table_privilege('authenticated', 'public.fiscal_year_closings', 'select')
        and not has_table_privilege('authenticated', 'public.fiscal_year_closings', 'insert')
        and not has_table_privilege('authenticated', 'public.fiscal_year_closings', 'update')
        and not has_table_privilege('authenticated', 'public.fiscal_year_closings', 'delete')
        and not has_table_privilege('authenticated', 'public.fiscal_year_closings', 'truncate')
        and not has_table_privilege('anon', 'public.fiscal_year_closings', 'select'), 'table privileges: select only');
    -- the year lock of the request and the approval must conflict with the key-share lock of a writer's foreign key: a
    -- single session cannot show that, so the function text is pinned (a two-session check was done by hand, see the PR)
    perform pg_temp.check(pg_get_functiondef('public.request_fiscal_year_close(bigint, text, bigint)'::regprocedure)
                              ~ 'from public\.fiscal_years where id = p_year for update;'
                          and pg_get_functiondef('public.approve_fiscal_year_close(bigint)'::regprocedure)
                              ~ 'from public\.fiscal_years where id = c\.fiscal_year_id for update;',
                          'request and approval lock the year with for update');
    -- constraints (as the owner, the way a bug or an operator would break them)
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by) values (%s, %s, -1, 0, 0, 0, %L)',
        o, y, pg_temp.u(2)), '23514%closing_balance_krw%');
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by) values (%s, %s, 100000001, 0, 0, 0, %L)',
        o, y, pg_temp.u(2)), '23514%closing_balance_krw%');
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by) values (%s, %s, 0, 1, 0, 0, %L)',
        o, y, pg_temp.u(2)), '23514%closings_note_for_warnings%');
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, balance_diff_krw, bank_ending_balance_krw,
        requested_by) values (%s, %s, 0, 0, 0, 0, 5, 5, %L)', o, y, pg_temp.u(2)), '23514%closings_note_for_warnings%');
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, bank_ending_balance_krw, requested_by)
        values (%s, %s, 0, 0, 0, 0, 5, %L)', o, y, pg_temp.u(2)), '23514%');
    -- two people: the approver is not the requester, and a closed row has both fields
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, status, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by, approved_by, approved_at)
        values (%s, %s, ''closed'', 0, 0, 0, 0, %L, %L, now())', o, y, pg_temp.u(2), pg_temp.u(2)), '23514%closings_cross_approval%');
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, status, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by)
        values (%s, %s, ''closed'', 0, 0, 0, 0, %L)', o, y, pg_temp.u(2)), '23514%closings_cross_approval%');
    -- a year of another organization does not fit (composite key)
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by) values (%s, %s, 0, 0, 0, 0, %L)',
        pg_temp.org_id('dept-b'), y, pg_temp.u(2)), '23503%');
end $$;

-- 2. Readiness -----------------------------------------------------------------------------------------------------
do $$
declare
    r jsonb;
begin
    r := pg_temp.ready(1, 'dept-a');
    perform pg_temp.check(r = jsonb_build_object(
        'year_id', pg_temp.year_id('dept-a', 2026), 'closing_balance_krw', 0, 'chk01_open_transactions', 0,
        'chk02_open_requests', 0, 'chk06_balance_ok', true, 'chk03_missing_evidence', 0, 'chk04_duplicate_suspects', 0,
        'chk04_unlinked_bank_rows', 0, 'bank_row_count', 0, 'bank_ending_balance_krw', null, 'balance_diff_krw', null,
        'blocked', false, 'note_required', false), 'an empty year is ready: ' || r::text);
    -- any active officer may look; nobody else
    perform pg_temp.check((pg_temp.ready(2, 'dept-a') ->> 'blocked')::boolean = false, '총무 looks');
    perform pg_temp.check((pg_temp.ready(3, 'dept-a') ->> 'blocked')::boolean = false, '부학회장 looks');
    perform pg_temp.as_user(8);
    perform pg_temp.fails(format('select public.check_fiscal_year_close_readiness(%s)', pg_temp.year_id('dept-a', 2026)),
                          'P0001: 이 연도 임원만 마감 준비 상태를 볼 수 있습니다');
    perform pg_temp.as_user(6); -- a 2027 officer is not an officer of 2026
    perform pg_temp.fails(format('select public.check_fiscal_year_close_readiness(%s)', pg_temp.year_id('dept-a', 2026)),
                          'P0001: 이 연도 임원만 마감 준비 상태를 볼 수 있습니다');
    perform pg_temp.as_user(4); -- another organization
    perform pg_temp.fails(format('select public.check_fiscal_year_close_readiness(%s)', pg_temp.year_id('dept-a', 2026)),
                          'P0001: 이 연도 임원만 마감 준비 상태를 볼 수 있습니다');
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.check_fiscal_year_close_readiness(%s)', pg_temp.year_id('dept-a', 2026)),
                          'P0001: 이 연도 임원만 마감 준비 상태를 볼 수 있습니다');
    reset role;
    set local role anon;
    perform pg_temp.fails('select public.check_fiscal_year_close_readiness(1)', '42501%');
    perform pg_temp.fails('select public.request_fiscal_year_close(1, ''x'')', '42501%');
    perform pg_temp.fails('select public.cancel_fiscal_year_close(1)', '42501%');
    perform pg_temp.fails('select public.approve_fiscal_year_close(1)', '42501%');
    perform pg_temp.fails('select public.prepare_next_fiscal_year(1)', '42501%');
    perform pg_temp.fails('select public.open_next_fiscal_year(1)', '42501%');
    reset role;
    -- the helper is not callable by signed-in users
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select private.year_close_checks(1)', '42501%');
    reset role;
end $$;

-- 3. Hard blocks (dept-a) ------------------------------------------------------------------------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    d bigint; w bigint; c3 bigint; d3 bigint; q bigint;
    msg text := 'P0001: 진행 중인 거래 %';
begin
    -- CHK-01: a draft of an active officer blocks
    perform pg_temp.as_user(2);
    d := pg_temp.draft('dept-a', 'income', 500000);
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 1, 'a draft counts');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), msg);
    perform public.submit_transaction(d); -- 총무 skips confirm: approving
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 1, 'approving counts');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(d) = 'approved', 'approved');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 0, 'approved does not');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'closing_balance_krw')::bigint = 500000, 'balance 500,000');
    perform pg_temp.put('income1', d);

    -- a rejected row of an active author blocks until the author cancels it
    perform pg_temp.as_user(2);
    w := pg_temp.draft('dept-a', 'expense', 1000);
    perform public.submit_transaction(w);
    perform pg_temp.as_user(1);
    perform pg_temp.reject(w, '사유');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 1, 'rejected counts');
    perform pg_temp.as_user(2);
    perform public.cancel_transaction(w);
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 0, 'cancelled does not');

    -- an officer who leaves: their draft and rejection stop counting, but a row in the flow still does
    perform pg_temp.as_user(3);
    d3 := pg_temp.draft('dept-a', 'expense', 2000);
    c3 := pg_temp.draft('dept-a', 'expense', 3000);
    perform pg_temp.check(public.submit_transaction(c3) = 'confirming', 'setup: confirming row of 3');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 2, 'draft + confirming');
    reset role;
    perform pg_temp.revoke_member(3, 'dept-a', '부학회장');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 1,
                          'the draft of someone who left is ignored, the confirming row is not');
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(c3) = 'approving', 'setup: confirmed');
    perform pg_temp.as_user(1);
    perform pg_temp.reject(c3, '사유');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk01_open_transactions')::int = 0,
                          'the rejection of someone who left is ignored too');
    perform pg_temp.check((select status from pg_temp.tx(d3)) = 'draft' and (select status from pg_temp.tx(c3)) = 'rejected',
                          'both rows are still there');

    -- CHK-02: a change request in the flow
    perform pg_temp.as_user(2);
    q := public.request_change(y, 'event_add', '{"name": "마감 전 행사"}');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk02_open_requests')::int = 1, 'a request counts');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 진행 중인 거래 0건, 변경 요청 1건%');
    perform public.cancel_request(q);
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk02_open_requests')::int = 0, 'cancelled request does not');
    reset role;

    -- CHK-06: a negative balance
    perform pg_temp.put('expense1', pg_temp.approved('dept-a', 'expense', 600000, 2, 1));
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'closing_balance_krw')::bigint = -100000, 'balance -100,000');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk06_balance_ok')::boolean = false
                          and (pg_temp.ready(1, 'dept-a') ->> 'blocked')::boolean, 'a negative balance blocks');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y),
                          'P0001: 마감 잔액은 0원 이상 100,000,000원 이하여야 합니다');
    reset role;
    perform pg_temp.put('income2', pg_temp.approved('dept-a', 'income', 400000, 2, 1));
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'closing_balance_krw')::bigint = 300000, 'balance 300,000');
end $$;

-- 4. Soft warnings (dept-a) ----------------------------------------------------------------------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    o bigint := pg_temp.org_id('dept-a');
    r jsonb;
    e1 bigint := pg_temp.get('expense1');
begin
    -- CHK-03: the 600,000 expense has no evidence (incomes never count)
    r := pg_temp.ready(1, 'dept-a');
    perform pg_temp.check((r ->> 'chk03_missing_evidence')::int = 1 and (r ->> 'note_required')::boolean, 'one missing evidence');
    -- a file on the row, or an extra document, clears it
    update public.transactions set evidence_path = pg_temp.u(2)::text || '/evidence/a.jpg' where id = e1;
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk03_missing_evidence')::int = 0, 'a file clears it');
    update public.transactions set evidence_path = '' where id = e1;
    -- a replaced row never counts (the extra-document and refund cases are in the dept-b scenario)
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, author_id, status)
    values (o, y, 'expense', pg_temp.cat('dept-a', 'expense', '환불'), '2026-04-01', 1, '환불', pg_temp.u(2), 'replaced');
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'chk03_missing_evidence')::int = 1, 'a replaced row does not count');
    -- CHK-04: duplicate suspects (approved or in the flow) and bank rows of the year without a transaction
    update public.transactions set duplicate_suspect = true where id = pg_temp.get('income2');
    insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by) values
        (o, '2025-12-30 09:00:00+09', 0, 1000000, 1000000, pg_temp.u(2)),   -- another year
        (o, '2026-03-01 09:00:00+09', 600000, 0, 400000, pg_temp.u(2)),
        (o, '2026-03-05 09:00:00+09', 0, 100000, 500000, pg_temp.u(2)),
        (o, '2026-03-05 09:00:00+09', 100000, 0, 400000, pg_temp.u(2));     -- same second, later id
    update public.bank_rows set transaction_id = e1 where org_id = o and balance = 400000 and out_amount = 600000;
    r := pg_temp.ready(1, 'dept-a');
    perform pg_temp.check((r ->> 'chk04_duplicate_suspects')::int = 1, 'one duplicate suspect: ' || r::text);
    perform pg_temp.check((r ->> 'chk04_unlinked_bank_rows')::int = 2, 'two unlinked rows of the year (2025 and linked ones do not count)');
    -- CHK-05: the last row up to the end of the year; the pair of 2026-03-05 is a same-second +X / -X loop (no chain end),
    -- so the later id decides; ledger minus bank
    perform pg_temp.check((r ->> 'bank_row_count')::int = 4 and (r ->> 'bank_ending_balance_krw')::bigint = 400000
                          and (r ->> 'balance_diff_krw')::bigint = -100000, 'bank end 400,000, difference -100,000: ' || r::text);
    -- a row of another organization or after the year does not move it
    insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by) values
        (pg_temp.org_id('dept-b'), '2026-06-01 09:00:00+09', 0, 5, 5, pg_temp.u(5)),
        (o, '2027-01-01 00:00:00+09', 0, 7, 9999, pg_temp.u(2));
    r := pg_temp.ready(1, 'dept-a');
    perform pg_temp.check((r ->> 'bank_ending_balance_krw')::bigint = 400000 and (r ->> 'bank_row_count')::int = 4,
                          'rows of other organizations and later years are not read');
    -- rows of one second imported before 20261222 got ids by amount: the end of the second is the end of the balance chain,
    -- not the later id. 05-01: +200 -> 700; 05-02 (one second): -100 -> 600, then -100 -> 500, the 500 row with the LOWER id.
    -- The 05-01 row's balance before (500) equals the 500 row's balance: a follower from another second must not count.
    -- (rolled back at the end: the bank rows cannot be deleted)
    begin
        insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by) values
            (o, '2026-05-01 09:00:00+09', 0, 200, 700, pg_temp.u(2)),
            (o, '2026-05-02 09:00:00+09', 100, 0, 500, pg_temp.u(2)),
            (o, '2026-05-02 09:00:00+09', 100, 0, 600, pg_temp.u(2));
        r := pg_temp.ready(1, 'dept-a');
        perform pg_temp.check((r ->> 'bank_ending_balance_krw')::bigint = 500 and (r ->> 'bank_row_count')::int = 7,
                              'the end of the balance chain wins over the later id: ' || r::text);
        reset role;
        raise exception 'undo' using errcode = 'XX999';
    exception when sqlstate 'XX999' then
        null;
    end;
    reset role;
    r := pg_temp.ready(1, 'dept-a');
    perform pg_temp.check((r ->> 'bank_row_count')::int = 4 and (r ->> 'bank_ending_balance_krw')::bigint = 400000,
                          'the chain-end fixture is rolled back');
end $$;

create function pg_temp.succeeds_then_undo(p_user int, p_sql text) returns void language plpgsql as $$
begin
    begin
        perform pg_temp.as_user(p_user);
        execute p_sql;
        raise exception 'undo';
    exception when others then
        if sqlerrm <> 'undo' then
            raise exception 'FAIL: control [%] as user % raised "%: %"', p_sql, p_user, sqlstate, sqlerrm;
        end if;
    end;
    reset role;
end $$;
create function pg_temp.count_as(n int, p_sql text) returns bigint language plpgsql as $$
declare v bigint;
begin
    perform pg_temp.as_user(n);
    execute p_sql into v;
    reset role;
    return v;
end $$;

-- 5. The request (dept-a): who asks, the note, the snapshot, once per year --------------------------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    o bigint := pg_temp.org_id('dept-a');
    n int;
    v_id bigint;
    c public.fiscal_year_closings;
begin
    -- only the 총무 seat: not the 학회장, not a leaver, not a stranger, not another organization, not a 2027 officer
    foreach n in array array[1, 3, 8, 4, 6] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y),
                              'P0001: 연도 마감은 총무만 요청할 수 있습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 연도 마감은 총무만 요청할 수 있습니다');
    -- the note: required with warnings, 500 characters at most, a bank balance is not negative
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, '''')', y), 'P0001: 경고 항목이 있어 마감 메모(소명)를 적어야 합니다');
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, null)', y), 'P0001: 경고 항목이 있어 마감 메모(소명)를 적어야 합니다');
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, %L)', y, '   '), 'P0001: 경고 항목이 있어 마감 메모(소명)를 적어야 합니다');
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, %L)', y, repeat('가', 501)), 'P0001: 마감 메모는 500자까지 적을 수 있습니다');
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'', -1)', y), 'P0001: 통장 잔액은 0원 이상이어야 합니다');
    -- a closed or pending year cannot be asked about
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', pg_temp.year_id('dept-a', 2027)),
                          'P0001: 연도 마감은 총무만 요청할 수 있습니다'); -- 6 holds the 2027 seat, 2 does not
    reset role;
    perform pg_temp.check((select count(*) from public.fiscal_year_closings) = 0, 'nothing was written by the refusals');

    perform pg_temp.as_user(2);
    v_id := public.request_fiscal_year_close(y, '  증빙 1건 분실, 통장 차액은 수수료  ', 400000);
    reset role;
    perform pg_temp.put('close1', v_id);
    c := pg_temp.closing('dept-a');
    perform pg_temp.check(c.id = v_id and c.status = 'requested' and c.org_id = o and c.fiscal_year_id = y, 'the request row');
    perform pg_temp.check(c.closing_balance_krw = 300000 and c.closing_note = '증빙 1건 분실, 통장 차액은 수수료', 'balance and trimmed note');
    perform pg_temp.check(c.missing_evidence_count = 1 and c.duplicate_suspect_count = 1 and c.unlinked_bank_row_count = 2,
                          'warning snapshot');
    perform pg_temp.check(c.bank_ending_balance_krw = 400000 and c.balance_diff_krw = -100000 and c.reported_bank_balance_krw = 400000,
                          'bank snapshot');
    perform pg_temp.check(c.requested_by = pg_temp.u(2) and c.approved_by is null and c.cancelled_by is null, 'who');
    perform pg_temp.check((select status from public.fiscal_years where id = y) = 'open', 'the year stays open (it only freezes)');

    -- once per year
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 이미 마감을 요청했거나 마감된 연도입니다');
    -- frozen: a few of the ledger writes (security_baseline_test §2b tries all 26)
    perform pg_temp.fails(format('select pg_temp.draft(''dept-a'', ''expense'', 1)'), 'P0001: 마감 요청 중에는 장부를 바꿀 수 없습니다');
    perform pg_temp.check(private.can_write_year(y) = false, 'can_write_year is false while requested');
    perform pg_temp.check(private.can_write_year(pg_temp.year_id('dept-a', 2027)) = false, 'the pending year was never writable');
    -- reading and the readiness view keep working
    perform pg_temp.check((pg_temp.ready(1, 'dept-a') ->> 'closing_balance_krw')::bigint = 300000, 'readiness works while frozen');
    -- preparing the next year is independent of the freeze (the year already exists here: the same id comes back)
    perform pg_temp.as_user(1);
    perform pg_temp.check(public.prepare_next_fiscal_year(o) = pg_temp.year_id('dept-a', 2027), 'prepare works while frozen');
    reset role;
end $$;

-- 6. Withdrawing (dept-a): requester or 학회장 seat; the freeze ends in the same transaction -----------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    close1 bigint := pg_temp.get('close1');
    n int;
    id2 bigint;
    id3 bigint;
    c public.fiscal_year_closings;
begin
    foreach n in array array[3, 8, 4, 6] loop -- a leaver, a stranger, another organization, a 2027 officer
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.cancel_fiscal_year_close(%s)', close1),
                              'P0001: 마감 요청을 찾을 수 없거나 철회할 권한이 없습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.cancel_fiscal_year_close(%s)', close1), 'P0001: 마감 요청을 찾을 수 없거나 철회할 권한이 없습니다');
    perform pg_temp.as_user(2);
    perform pg_temp.fails('select public.cancel_fiscal_year_close(0)', 'P0001: 마감 요청을 찾을 수 없거나 철회할 권한이 없습니다');
    reset role;
    perform pg_temp.check((select status from public.fiscal_year_closings where id = close1) = 'requested', 'refusals changed nothing');

    -- the requester withdraws
    perform pg_temp.as_user(2);
    perform public.cancel_fiscal_year_close(close1);
    reset role;
    select * into c from public.fiscal_year_closings where id = close1;
    perform pg_temp.check(c.status = 'cancelled' and c.cancelled_by = pg_temp.u(2) and c.cancelled_at is not null, 'cancelled by the requester');
    -- thawed at once: the same officer writes again (the control is undone so the year stays free of drafts)
    perform pg_temp.as_user(2);
    perform pg_temp.check(private.can_write_year(y), 'thawed: 총무 may write again');
    perform pg_temp.succeeds_then_undo(2, 'select pg_temp.draft(''dept-a'', ''expense'', 1)');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.cancel_fiscal_year_close(%s)', close1), 'P0001: 진행 중인 마감 요청만 철회할 수 있습니다');

    -- asking again is allowed; the 학회장 seat withdraws this one
    id2 := public.request_fiscal_year_close(y, '다시 요청');
    perform pg_temp.as_user(1);
    perform public.cancel_fiscal_year_close(id2);
    reset role;
    perform pg_temp.check((select cancelled_by from public.fiscal_year_closings where id = id2) = pg_temp.u(1), 'cancelled by the 학회장');
    perform pg_temp.as_user(2);
    id3 := public.request_fiscal_year_close(y, '세 번째 요청');
    reset role;
    perform pg_temp.put('close3', id3);
    perform pg_temp.check((select count(*) from public.fiscal_year_closings where fiscal_year_id = y) = 3
                          and (select count(*) from public.fiscal_year_closings where fiscal_year_id = y and status = 'cancelled') = 2,
                          'two withdrawn requests stay as history');
    -- one request in flight per year, enforced by the index as well (a second 'requested' row, and one next to a closed one)
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by)
        values (%s, %s, 0, 0, 0, 0, %L)', pg_temp.org_id('dept-a'), y, pg_temp.u(1)), '23505%');
    -- a decided request never changes (even for the owner)
    perform pg_temp.fails(format('update public.fiscal_year_closings set closing_note = ''x'' where id = %s', close1), 'P0001: 마감 요청은 한 번만%');
    perform pg_temp.fails(format('update public.fiscal_year_closings set status = ''requested'', cancelled_by = null, cancelled_at = null where id = %s', close1),
                          'P0001: 마감 요청은 한 번만%');
    perform pg_temp.fails(format('update public.fiscal_year_closings set closing_note = ''x'' where id = %s', id3), 'P0001: 마감 요청은 한 번만%');
    -- deciding a request may not rewrite what was asked
    perform pg_temp.fails(format('update public.fiscal_year_closings set status = ''cancelled'', cancelled_by = %L, cancelled_at = now(),
        closing_balance_krw = 1 where id = %s', pg_temp.u(1), id3), 'P0001: 마감 요청의 내용은 바꿀 수 없습니다');
    perform pg_temp.fails('delete from public.fiscal_year_closings', 'P0001: fiscal_year_closings 기록은 수정하거나 삭제할 수 없습니다');
    perform pg_temp.fails('truncate public.fiscal_year_closings cascade', 'P0001: fiscal_year_closings 기록은 수정하거나 삭제할 수 없습니다');
end $$;

-- 7. Approval (dept-a): the 학회장 seat, not the requester, closes the year for good ---------------------------------
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    id3 bigint := pg_temp.get('close3');
    n int;
    c public.fiscal_year_closings;
begin
    foreach n in array array[2, 3, 8, 4, 6] loop -- 총무 (the requester), a leaver, a stranger, another organization, a 2027 officer
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', id3),
                              'P0001: 마감 요청을 찾을 수 없거나 승인할 권한이 없습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', id3), 'P0001: 마감 요청을 찾을 수 없거나 승인할 권한이 없습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select public.approve_fiscal_year_close(0)', 'P0001: 마감 요청을 찾을 수 없거나 승인할 권한이 없습니다');
    reset role;
    perform pg_temp.check((select status from public.fiscal_years where id = y) = 'open', 'refusals closed nothing');

    perform pg_temp.as_user(1);
    perform public.approve_fiscal_year_close(id3);
    reset role;
    select * into c from public.fiscal_year_closings where id = id3;
    perform pg_temp.check(c.status = 'closed' and c.approved_by = pg_temp.u(1) and c.approved_at is not null, 'closed by the 학회장');
    perform pg_temp.check((select status from public.fiscal_years where id = y) = 'closed'
                          and (select closed_at from public.fiscal_years where id = y) is not null, 'the year is closed');
    -- for good
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', id3), 'P0001: 진행 중인 마감 요청만 승인할 수 있습니다');
    perform pg_temp.fails(format('select public.cancel_fiscal_year_close(%s)', id3), 'P0001: 진행 중인 마감 요청만 철회할 수 있습니다');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 열려 있는 연도만 마감을 요청할 수 있습니다');
    perform pg_temp.fails('select pg_temp.draft(''dept-a'', ''expense'', 1)', 'P0001: 이 연도 장부에 기록할 권한이 없습니다');
    reset role;
    perform pg_temp.fails(format('update public.fiscal_year_closings set status = ''cancelled'', cancelled_by = %L, cancelled_at = now() where id = %s',
                                 pg_temp.u(1), id3), 'P0001: 마감 요청은 한 번만%');
    -- and the index keeps a second request out of a closed year
    perform pg_temp.fails(format('insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw,
        missing_evidence_count, duplicate_suspect_count, unlinked_bank_row_count, requested_by)
        values (%s, %s, 0, 0, 0, 0, %L)', pg_temp.org_id('dept-a'), y, pg_temp.u(1)), '23505%');
end $$;

-- 8. The next year (dept-a): prepare, open, automatic carryover ------------------------------------------------------
do $$
declare
    o bigint := pg_temp.org_id('dept-a');
    y26 bigint := pg_temp.year_id('dept-a', 2026);
    y27 bigint := pg_temp.year_id('dept-a', 2027);
    n int;
    t bigint;
    r public.transactions;
begin
    -- prepare: the 학회장 seat of the latest year (2026, closed); the 2027 row exists, so the same id comes back
    foreach n in array array[2, 3, 6, 8, 4] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.prepare_next_fiscal_year(%s)', o), 'P0001: 다음 연도는 학회장이 준비할 수 있습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.prepare_next_fiscal_year(%s)', o), 'P0001: 다음 연도는 학회장이 준비할 수 있습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select public.prepare_next_fiscal_year(0)', 'P0001: 다음 연도는 학회장이 준비할 수 있습니다');
    perform pg_temp.check(public.prepare_next_fiscal_year(o) = y27, 'prepare again: the same year');
    reset role;
    perform pg_temp.check((select count(*) from public.fiscal_years where org_id = o) = 3, 'no extra year');

    -- open: the 학회장 seat of the closed year
    foreach n in array array[2, 6, 8, 4] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y27), 'P0001: 다음 연도는 마감된 연도의 학회장이 열 수 있습니다');
    end loop;
    perform pg_temp.no_session();
    perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y27), 'P0001: 다음 연도는 마감된 연도의 학회장이 열 수 있습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select public.open_next_fiscal_year(0)', 'P0001: 다음 연도는 마감된 연도의 학회장이 열 수 있습니다');
    perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y26), 'P0001: 다음 연도는 마감된 연도의 학회장이 열 수 있습니다'); -- 2025 has no 학회장
    t := public.open_next_fiscal_year(y27);
    reset role;
    perform pg_temp.check((select status from public.fiscal_years where id = y27) = 'open', '2027 is open');
    select * into r from public.transactions where id = t;
    perform pg_temp.check(r.kind = 'carryover' and r.amount = 300000 and r.status = 'approved' and r.action = 'record'
                          and r.occurred_on = '2027-01-01' and r.fiscal_year_id = y27 and r.category_id is null
                          and r.author_id = pg_temp.u(1) and r.decided_at is not null, 'the carryover: ' || r::text);
    perform pg_temp.check((select count(*) from public.transaction_signoffs where transaction_id = t and step = 'approve'
                           and user_id = pg_temp.u(1) and reason = '자동 이월') = 1, 'one automatic sign-off');
    perform pg_temp.check((select coalesce(sum(case when kind = 'expense' then -amount else amount end), 0)
                           from public.ledger_entries where fiscal_year_id = y27) = 300000, 'the ledger of 2027 starts at 300,000');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y27), 'P0001: 준비 중인 연도만 열 수 있습니다');
    -- the new officers write; the old year stays shut
    perform pg_temp.as_user(6);
    perform public.save_draft(null, y27, null, 'income', pg_temp.cat('dept-a', 'income', '학생회비'), '2027-02-01', 1000, '새 연도');
    perform pg_temp.fails(format('select public.save_draft(null, %s, null, ''income'', %s, ''2027-02-01'', 1000, ''두 번째 이월'', '''', '''', false)',
                                 y27, 'null'), '%');
    reset role;
end $$;

-- 9. dept-b: creating the next year, extra documents, the 1억 limit, one person in two seats, checking again --------------
do $$
declare
    o bigint := pg_temp.org_id('dept-b');
    y bigint := pg_temp.year_id('dept-b', 2026);
    y27 bigint;
    r bigint;
    cl bigint;
    t bigint;
    n int;
    nxt public.fiscal_years;
begin
    -- prepare makes the pending year (a full year after the last day), idempotent; only the 학회장 seat
    foreach n in array array[5, 7, 8, 1] loop -- 총무, the 부학회장 while the 학회장 seat is held, a stranger, another organization
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.prepare_next_fiscal_year(%s)', o), 'P0001: 다음 연도는 학회장이 준비할 수 있습니다');
    end loop;
    perform pg_temp.as_user(4);
    y27 := public.prepare_next_fiscal_year(o);
    perform pg_temp.check(public.prepare_next_fiscal_year(o) = y27, 'prepare twice: one year');
    reset role;
    select * into nxt from public.fiscal_years where id = y27;
    perform pg_temp.check(nxt.year = 2027 and nxt.status = 'pending' and nxt.starts_on = '2027-01-01' and nxt.ends_on = '2027-12-31'
                          and nxt.org_id = o, 'the pending 2027');
    perform pg_temp.check((select count(*) from public.fiscal_years where org_id = o) = 2, 'one new year');
    -- not before the last year is closed
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y27), 'P0001: 앞 연도의 마감이 확정되어야 다음 연도를 열 수 있습니다');
    reset role;

    -- CHK-03 with extra documents: an expense with a file, and a refund with / without an extra document
    perform pg_temp.approved('dept-b', 'income', 1000000, 5, 4);
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, author_id, status)
    values (o, y, 'expense', pg_temp.cat('dept-b', 'expense', '환불'), '2026-04-01', 1000, '환불', pg_temp.u(5), 'approved'),
           (o, y, 'expense', pg_temp.cat('dept-b', 'expense', '식비'), '2026-04-02', 500, '식비', pg_temp.u(5), 'approved'),
           (o, y, 'income', pg_temp.cat('dept-b', 'income', '학생회비'), '2026-04-03', 700, '입금', pg_temp.u(5), 'approved');
    r := (select id from public.transactions where fiscal_year_id = y and summary = '환불');
    t := (select id from public.transactions where fiscal_year_id = y and summary = '식비');
    perform pg_temp.check((pg_temp.ready(4, 'dept-b') ->> 'chk03_missing_evidence')::int = 2, 'a refund and an expense without evidence');
    update public.transactions set evidence_path = pg_temp.u(5)::text || '/evidence/f.jpg' where id = t;
    perform pg_temp.check((pg_temp.ready(4, 'dept-b') ->> 'chk03_missing_evidence')::int = 1, 'a file clears the expense');
    insert into public.transaction_evidences (org_id, transaction_id, path, file_hash) values (o, r, pg_temp.u(5)::text || '/evidence/g.pdf', 'h');
    perform pg_temp.check((pg_temp.ready(4, 'dept-b') ->> 'chk03_missing_evidence')::int = 0, 'an extra document clears the refund');

    -- CHK-06 above 100,000,000
    perform pg_temp.approved('dept-b', 'income', 100000000, 5, 4);
    perform pg_temp.check((pg_temp.ready(4, 'dept-b') ->> 'closing_balance_krw')::bigint = 100999200, 'balance 100,999,200');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y),
                          'P0001: 마감 잔액은 0원 이상 100,000,000원 이하여야 합니다');
    reset role;
    t := pg_temp.approved('dept-b', 'expense', 1999200, 5, 4);
    update public.transactions set evidence_path = pg_temp.u(5)::text || '/evidence/h.jpg' where id = t;
    perform pg_temp.check((pg_temp.ready(4, 'dept-b') ->> 'closing_balance_krw')::bigint = 99000000, 'balance 99,000,000');

    -- one person in both seats: 5 is 총무 and takes over the 학회장 seat (4 steps down)
    perform pg_temp.revoke_member(4, 'dept-b', '학회장');
    perform pg_temp.add_member('dept-b', 2026, '학회장', 5);
    perform pg_temp.as_user(5);
    cl := public.request_fiscal_year_close(y, '통장 입금 1건 미연결');
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', cl), 'P0001: 마감을 요청한 사람은 직접 승인할 수 없습니다');
    perform public.cancel_fiscal_year_close(cl);
    reset role;
    -- 4 comes back as 학회장 (the seat is 5's no more)
    perform pg_temp.revoke_member(5, 'dept-b', '학회장');
    perform pg_temp.add_member('dept-b', 2026, '학회장', 4);

    -- checked again at approval: something new in the flow, then a changed balance
    perform pg_temp.as_user(5);
    cl := public.request_fiscal_year_close(y, '통장 입금 1건 미연결');
    reset role;
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, author_id, status)
    values (o, y, 'income', pg_temp.cat('dept-b', 'income', '학생회비'), '2026-05-01', 5, '끼어든 거래', pg_temp.u(5), 'confirming');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', cl), 'P0001: 요청 뒤에 처리할 항목이 생겼습니다%');
    reset role;
    update public.transactions set status = 'cancelled' where summary = '끼어든 거래';
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, author_id, status)
    values (o, y, 'income', pg_temp.cat('dept-b', 'income', '학생회비'), '2026-05-02', 10, '바뀐 잔액', pg_temp.u(5), 'approved');
    perform pg_temp.as_user(4);
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', cl), 'P0001: 요청 뒤에 마감 잔액이 달라졌습니다%');
    perform pg_temp.as_user(5);
    perform public.cancel_fiscal_year_close(cl);
    cl := public.request_fiscal_year_close(y, '통장 입금 1건 미연결');
    perform pg_temp.as_user(4);
    perform public.approve_fiscal_year_close(cl);
    reset role;
    perform pg_temp.check((select closing_balance_krw from public.fiscal_year_closings where id = cl) = 99000010, 'the new balance is the one closed');
    -- opened by the 학회장 of the closed year: the carryover is that balance
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.open_next_fiscal_year(%s)', y27), 'P0001: 다음 연도는 마감된 연도의 학회장이 열 수 있습니다');
    perform pg_temp.as_user(4);
    t := public.open_next_fiscal_year(y27);
    reset role;
    perform pg_temp.check((select amount from public.transactions where id = t) = 99000010, 'carryover = the closing balance');
end $$;

-- 10. dept-c: no 학회장 (the 부학회장 holds the seat), no 총무, an empty year, the last second of the year -------------------
do $$
declare
    o bigint := pg_temp.org_id('dept-c');
    y bigint := pg_temp.year_id('dept-c', 2026);
    y27 bigint;
    cl bigint;
    t bigint;
    c public.fiscal_year_closings;
begin
    -- the first section of dept-c: no bank rows at all means no bank balance and no difference
    perform pg_temp.check((pg_temp.ready(5, 'dept-c') ->> 'bank_ending_balance_krw') is null
                          and (pg_temp.ready(5, 'dept-c') ->> 'balance_diff_krw') is null
                          and (pg_temp.ready(5, 'dept-c') ->> 'bank_row_count')::int = 0, 'no bank rows: no bank balance, no difference');
    -- nobody asks without a 총무 (the 부학회장 is not a stand-in for the request)
    perform pg_temp.revoke_member(5, 'dept-c', '총무');
    perform pg_temp.as_user(9);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 연도 마감은 총무만 요청할 수 있습니다');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, ''메모'')', y), 'P0001: 연도 마감은 총무만 요청할 수 있습니다');
    reset role;
    perform pg_temp.add_member('dept-c', 2026, '총무', 5);

    -- the last second of the year is the year, the first second after it is not (Korean time)
    insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by) values
        (o, '2026-12-31 23:59:59+09', 0, 777, 777, pg_temp.u(5)),
        (o, '2027-01-01 00:00:00+09', 0, 111, 888, pg_temp.u(5));
    perform pg_temp.check((pg_temp.ready(5, 'dept-c') ->> 'bank_ending_balance_krw')::bigint = 777
                          and (pg_temp.ready(5, 'dept-c') ->> 'chk04_unlinked_bank_rows')::int = 1
                          and (pg_temp.ready(5, 'dept-c') ->> 'balance_diff_krw')::bigint = -777, 'the year ends with the last second of the 31st');
    -- a balance of 0 (100 in, 100 out with a file) and the 31st's row linked: no counter is left, only the difference
    insert into public.transactions (org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, author_id, status, evidence_path)
    values (o, y, 'income', pg_temp.cat('dept-c', 'income', '학생회비'), '2026-02-01', 100, '입금', pg_temp.u(5), 'approved', ''),
           (o, y, 'expense', pg_temp.cat('dept-c', 'expense', '식비'), '2026-02-02', 100, '지출', pg_temp.u(5), 'approved',
            pg_temp.u(5)::text || '/evidence/z.jpg');
    update public.bank_rows set transaction_id = (select id from public.transactions where fiscal_year_id = y and summary = '입금')
    where org_id = o and balance = 777;
    perform pg_temp.check((pg_temp.ready(5, 'dept-c') ->> 'chk03_missing_evidence')::int = 0
                          and (pg_temp.ready(5, 'dept-c') ->> 'chk04_unlinked_bank_rows')::int = 0
                          and (pg_temp.ready(5, 'dept-c') ->> 'closing_balance_krw')::bigint = 0
                          and (pg_temp.ready(5, 'dept-c') ->> 'note_required')::boolean, 'the bank difference alone asks for a note');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.request_fiscal_year_close(%s, '''')', y), 'P0001: 경고 항목이 있어 마감 메모(소명)를 적어야 합니다');
    cl := public.request_fiscal_year_close(y, '통장에 입금 1건이 더 있음');
    reset role;
    select * into c from public.fiscal_year_closings where id = cl;
    perform pg_temp.check(c.closing_balance_krw = 0 and c.balance_diff_krw = -777 and c.reported_bank_balance_krw is null
                          and c.unlinked_bank_row_count = 0, 'snapshot of dept-c');
    -- the requester leaves: no longer an officer, so cannot withdraw (the 학회장 seat still can)
    perform pg_temp.revoke_member(5, 'dept-c', '총무');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.cancel_fiscal_year_close(%s)', cl), 'P0001: 마감 요청을 찾을 수 없거나 철회할 권한이 없습니다');
    -- the 부학회장 holds the 학회장 seat, so approves (and the requester, 5, is someone else)
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format('select public.approve_fiscal_year_close(%s)', cl), 'P0001: 마감 요청을 찾을 수 없거나 승인할 권한이 없습니다');
    perform pg_temp.as_user(9);
    perform public.approve_fiscal_year_close(cl);
    y27 := public.prepare_next_fiscal_year(o);
    t := public.open_next_fiscal_year(y27);
    reset role;
    perform pg_temp.check((select amount from public.transactions where id = t) = 0 and (select status from public.transactions where id = t) = 'approved',
                          'a carryover of 0 won is allowed');
    perform pg_temp.check((select status from public.fiscal_years where id = y27) = 'open', '2027 of dept-c is open');
end $$;

-- 11. Who reads the closings and their log ---------------------------------------------------------------------------
do $$
declare
    o_a bigint := pg_temp.org_id('dept-a');
begin
    -- dept-a 2026: 1 closed, 2 withdrawn
    perform pg_temp.check(pg_temp.count_as(1, 'select count(*) from public.fiscal_year_closings
        where org_id = ' || o_a) = 3, 'an officer reads the requests of the year (withdrawn ones too)');
    perform pg_temp.check(pg_temp.count_as(2, 'select count(*) from public.fiscal_year_closings
        where org_id = ' || o_a) = 3, '총무 reads them');
    perform pg_temp.check(pg_temp.count_as(6, 'select count(*) from public.fiscal_year_closings
        where org_id = ' || o_a) = 3, 'a later year''s officer reads the earlier year''s close');
    perform pg_temp.check(pg_temp.count_as(4, 'select count(*) from public.fiscal_year_closings
        where org_id = ' || o_a) = 0, 'another organization reads none');
    perform pg_temp.check(pg_temp.count_as(8, 'select count(*) from public.fiscal_year_closings') = 0, 'a stranger reads none');
    perform pg_temp.check(pg_temp.count_as(4, 'select count(*) from public.fiscal_year_closings') = 3,
                          'dept-b: two withdrawn, one closed (and nothing of dept-a or dept-c)');
    perform pg_temp.check(pg_temp.count_as(9, 'select count(*) from public.fiscal_year_closings') = 1, 'dept-c: its one close');

    -- the log of a request follows the row: the year's officers read it, other organizations and strangers do not
    perform pg_temp.check(pg_temp.count_as(1, 'select count(*) from public.audit_log where table_name = ''fiscal_year_closings''
        and (new_row ->> ''org_id'')::bigint = ' || o_a) = 6, 'dept-a: three requests, each inserted and then decided');
    perform pg_temp.check(pg_temp.count_as(4, 'select count(*) from public.audit_log where table_name = ''fiscal_year_closings''
        and (new_row ->> ''org_id'')::bigint = ' || o_a) = 0, 'another organization reads none of it');
    perform pg_temp.check(pg_temp.count_as(8, 'select count(*) from public.audit_log where table_name = ''fiscal_year_closings''') = 0,
                          'a stranger reads none of it');
    perform pg_temp.check(pg_temp.count_as(6, 'select count(*) from public.audit_log where table_name = ''fiscal_year_closings''
        and (new_row ->> ''org_id'')::bigint = ' || o_a) = 6, 'a later year''s officer reads the earlier year''s log');
    -- the approval is in the log with who did it
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'fiscal_year_closings' and op = 'UPDATE'
                           and (new_row ->> 'status') = 'closed' and actor = pg_temp.u(1) and (new_row ->> 'approved_by') = pg_temp.u(1)::text) = 1,
                          'the approval is logged with its actor');
end $$;

select 'fiscal_year_close_test: all checks passed' as result;
