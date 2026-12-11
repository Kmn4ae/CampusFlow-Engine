-- Run on a fresh scratch database after the stubs and both ledger migrations:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ledger_approval_test.sql
-- dept-a: 2025 closed, 2026 open (1 학회장, 2 총무, 3 부학회장), 2027 pending (6 incoming).
-- dept-b: first year 2026 open (4 학회장, 5 총무, 7 부학회장). 8 has no membership.
-- dept-c: first year 2026 open, 5 alone as 총무 at first.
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

-- Helpers moved out of the exposed schema
do $$ begin
    perform pg_temp.check(to_regprocedure('public.can_read_year(bigint)') is null, 'public.can_read_year still exists');
    perform pg_temp.check(to_regprocedure('public.is_org_member(bigint)') is null, 'public.is_org_member still exists');
    perform pg_temp.check(to_regprocedure('public.shares_org_with(uuid)') is null, 'public.shares_org_with still exists');
    perform pg_temp.check(to_regprocedure('public.sign_transaction(bigint)') is null, 'old sign overload left');
    perform pg_temp.check(to_regprocedure('public.reject_transaction(bigint,text)') is null, 'old reject overload left');
    perform pg_temp.check((select count(*) from public.categories) = 36, 'default categories for three orgs');
end $$;

-- 1. Normal flow: 부학회장 writes, 총무 confirms, 학회장 approves; the draft is private until submitted
do $$
declare v bigint; w bigint;
begin
    perform pg_temp.as_user(3);
    w := pg_temp.draft('dept-a', 'expense', 999);
    perform public.cancel_transaction(w);
    v := pg_temp.put('t1', pg_temp.draft('dept-a', 'expense', 30000));
    perform pg_temp.as_user(1);
    perform pg_temp.check(not exists (select 1 from public.transactions where id = w), 'draft cancelled unsubmitted visible');
    perform pg_temp.check(not exists (select 1 from public.audit_log where table_name = 'transactions' and row_id = w),
                          'history of a draft cancelled unsubmitted visible');
    perform pg_temp.check(not exists (select 1 from public.transactions where id = v), 'draft visible to others');
    perform pg_temp.check(not exists (select 1 from public.audit_log where table_name = 'transactions' and row_id = v),
                          'draft history visible to others');
    perform pg_temp.fails(format('select public.submit_transaction(%s)', v), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', 'submit -> confirming');
    perform pg_temp.check(public.allowed_actions(v) = array['cancel'], 'author actions while confirming');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.check(v in (select id from public.my_inbox(pg_temp.year_id('dept-a', 2026))), '총무 inbox');
    perform pg_temp.check(public.allowed_actions(v) = array['confirm', 'reject'], '총무 actions');
    perform pg_temp.check(pg_temp.sign(v) = 'approving', 'confirm -> approving');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', 'approve -> approved');
    perform pg_temp.check(pg_temp.balance('dept-a') = -30000, 'balance after first expense');
    perform pg_temp.check((select count(*) from public.transaction_signoffs where transaction_id = v) = 2, 'two sign-offs');
    perform pg_temp.check(public.allowed_actions(v) = '{}', '학회장 cannot revise another author''s row');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.allowed_actions(v) = array['revise', 'void'], 'author may revise');
end $$;

-- 2. Skips: the 학회장's own row ends at the 총무; the 총무's own row goes straight to the 학회장
do $$
declare v bigint;
begin
    perform pg_temp.as_user(1);
    v := pg_temp.draft('dept-a', 'income', 50000);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', '학회장 row -> confirming');
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '학회장 row approved by 총무 confirm');

    perform pg_temp.as_user(2);
    v := pg_temp.put('t2', pg_temp.draft('dept-a', 'expense', 10000));
    perform pg_temp.check(public.submit_transaction(v) = 'approving', '총무 row skips confirm');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '총무 row approved');
    perform pg_temp.check(pg_temp.balance('dept-a') = 10000, 'balance -30000 + 50000 - 10000');
end $$;

-- 3. Reject needs a reason, returns to the author, and the fixed row restarts the flow
do $$
declare v bigint; v_seen timestamptz;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.draft('dept-a', 'expense', 7000);
    perform public.submit_transaction(v);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.reject(%s, %L)', v, ' '), '%반려 사유%');
    perform pg_temp.fails(format('select pg_temp.reject(%s, %L)', v, E'\n\t'), '%반려 사유%');
    perform pg_temp.reject(v, '영수증 금액과 다름');
    perform pg_temp.check((pg_temp.tx(v)).status = 'rejected', 'rejected');
    perform pg_temp.fails(format('select public.save_draft(%s, null, null, %L, %s, %L, 7700, %L)',
                                 v, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', 'x'),
                          '%작성자가%');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.allowed_actions(v) = array['edit', 'submit', 'cancel'], 'author actions when rejected');
    perform public.save_draft(v, null, null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', 7700, '고침');
    perform pg_temp.put('t3', v);
end $$;
-- A later request (new now()): the 총무's screen still shows the row as it was before the resubmit
do $$
declare v bigint := pg_temp.get('t3'); v_seen timestamptz := (pg_temp.tx(pg_temp.get('t3'))).updated_at;
begin
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', 'resubmit starts again at confirm');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.sign_transaction(%s, %L)', v, v_seen), '%거래 내용이 변경되었습니다%');
    perform pg_temp.fails(format('select public.reject_transaction(%s, %L, %L)', v, 'x', v_seen),
                          '%거래 내용이 변경되었습니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.check((pg_temp.tx(v)).rejected_reason = '', 'reason cleared on resubmit');
    perform public.cancel_transaction(v);
    perform pg_temp.check((pg_temp.tx(v)).status = 'cancelled', 'author cancels');
    perform pg_temp.fails('delete from public.transactions', '42501%');
end $$;

-- 4. Field rules: amounts, category kind, dates, corrections, carryover outside the first year
do $$ begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 0)$q$, '%transactions_amount_range%');
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 100000001)$q$, '%transactions_amount_range%');
    perform pg_temp.fails(format('select public.save_draft(null, %s, null, %L, %s, %L, 100, %L)',
                                 pg_temp.year_id('dept-a', 2026), 'expense', pg_temp.cat('dept-a', 'income', '학생회비'),
                                 '2026-03-02', 'x'), '%항목%');
    perform pg_temp.fails(format('select public.save_draft(null, %s, null, %L, %s, %L, 100, %L)',
                                 pg_temp.year_id('dept-a', 2026), 'expense', pg_temp.cat('dept-b', 'expense', '식비'),
                                 '2026-03-02', 'x'), '%항목%');
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 100, '2025-12-31')$q$, '%연도 기간 밖%');
    perform pg_temp.check(pg_temp.draft('dept-a', 'expense', 100, '2025-06-01', null, true) is not null,
                          'correction dated in the closed previous year');
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 100, '2024-06-01', null, true)$q$, '%전년도 정정%');
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'carryover', 100)$q$, '%첫 해%');
    perform pg_temp.as_user(5);
    perform pg_temp.fails($q$select pg_temp.draft('dept-b', 'expense', 100, '2025-06-01', null, true)$q$, '%전년도 정정%');
end $$;

-- 5. Carryover: 총무 only, first year only, 0 allowed, once per year, and its correction is not blocked
do $$
declare v bigint; r bigint;
begin
    perform pg_temp.as_user(4);
    perform pg_temp.fails($q$select pg_temp.draft('dept-b', 'carryover', 1000)$q$, '%총무만%');
    perform pg_temp.as_user(5);
    v := pg_temp.draft('dept-b', 'carryover', 0, '2026-05-05');
    perform pg_temp.check((pg_temp.tx(v)).occurred_on = '2026-01-01', 'carryover dated at the year start');
    perform pg_temp.check(public.submit_transaction(v) = 'approving', 'carryover skips 총무 confirm');
    perform pg_temp.fails($q$select pg_temp.draft('dept-b', 'carryover', 5)$q$, '%transactions_one_carryover_per_year%');
    perform pg_temp.as_user(4);
    perform pg_temp.sign(v);
    perform pg_temp.as_user(5);
    r := pg_temp.draft('dept-b', 'carryover', 1250000, '2026-01-01', v);
    perform public.submit_transaction(r);
    perform pg_temp.as_user(4);
    perform pg_temp.sign(r);
    perform pg_temp.check((pg_temp.tx(v)).status = 'replaced', 'old carryover replaced');
    perform pg_temp.as_user(5);
    perform pg_temp.check(public.allowed_actions(r) = array['revise'], 'carryover can be corrected, not voided');
    perform pg_temp.fails(format('select public.request_void(%s, %L)', r, 'x'), '%이월금은 취소할 수 없습니다%');
    perform pg_temp.check(pg_temp.balance('dept-b') = 1250000, 'balance uses corrected carryover');
end $$;

-- 5b. A lone officer is not offered submit; a departed 총무's rejected opening balance frees the slot
do $$
declare v bigint;
begin
    perform pg_temp.as_user(5);
    v := pg_temp.put('c_carry', public.save_draft(null, pg_temp.year_id('dept-c', 2026), null, 'carryover', null,
                                                  '2026-01-01', 1000, '이월금'));
    perform pg_temp.check(public.allowed_actions(v) = array['edit', 'cancel'], 'no submit for a lone officer');
    perform pg_temp.fails(format('select public.submit_transaction(%s)', v), '%확인할 임원이 없습니다%');
end $$;
select pg_temp.add_member('dept-c', 2026, '학회장', 4);
do $$ begin
    perform pg_temp.as_user(5);
    perform pg_temp.check(public.submit_transaction(pg_temp.get('c_carry')) = 'approving', 'submit once a 학회장 exists');
    perform pg_temp.as_user(4);
    perform pg_temp.reject(pg_temp.get('c_carry'), '통장 잔액과 다름');
end $$;
update public.memberships m set status = 'revoked', revoked_at = now(), revoked_reason = '사직'
from public.organizations o where o.id = m.org_id and o.slug = 'dept-c' and m.user_id = pg_temp.u(5);
select pg_temp.add_member('dept-c', 2026, '총무', 9);
do $$
declare v bigint;
begin
    perform pg_temp.as_user(9);
    v := public.save_draft(null, pg_temp.year_id('dept-c', 2026), null, 'carryover', null, '2026-01-01', 1200, '이월금');
    perform pg_temp.check((pg_temp.tx(pg_temp.get('c_carry'))).status = 'cancelled', 'departed 총무''s carryover cleared');
    perform pg_temp.check((pg_temp.tx(v)).status = 'draft', 'successor carryover created');
end $$;

-- 6. Corrections: author only (while active), one open at a time, replaced on approval
do $$
declare v bigint := pg_temp.get('t1'); r bigint;
begin
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.draft(%L, %L, 100, %L, %s)', 'dept-a', 'expense', '2026-03-02', v),
                          '%작성자%');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.draft(%L, %L, 100, %L, %s)', 'dept-a', 'income', '2026-03-02', v),
                          '%같은 종류%');
    r := pg_temp.draft('dept-a', 'expense', 35000, '2026-03-02', v);
    perform pg_temp.fails(format('select pg_temp.draft(%L, %L, 100, %L, %s)', 'dept-a', 'expense', '2026-03-02', v),
                          '%transactions_one_open_revision%');
    perform pg_temp.check(public.allowed_actions(v) = '{}', 'no second correction while one is open');
    perform public.submit_transaction(r);
    perform pg_temp.check(pg_temp.balance('dept-a') = 10000, 'ledger keeps the original until approval');
    perform pg_temp.as_user(2);
    perform pg_temp.sign(r);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(r);
    perform pg_temp.check((pg_temp.tx(v)).status = 'replaced', 'original replaced');
    perform pg_temp.check(pg_temp.balance('dept-a') = 5000, 'balance uses the correction');
    perform pg_temp.put('t1r', r);
end $$;

-- 7. Void: the original becomes voided and the void row itself never counts
do $$
declare v bigint := pg_temp.get('t1r'); r bigint;
begin
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.request_void(%s, %L)', v, E'\r\n'), '%취소 사유%');
    r := public.request_void(v, '중복 기록');
    perform pg_temp.check((pg_temp.tx(r)).status = 'confirming', 'void request submitted at once');
    perform pg_temp.check(public.allowed_actions(r) = array['cancel'], 'void row cannot be edited');
    perform pg_temp.as_user(2);
    perform pg_temp.sign(r);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(r);
    perform pg_temp.check((pg_temp.tx(v)).status = 'voided', 'original voided');
    perform pg_temp.check((pg_temp.tx(r)).status = 'approved' and (pg_temp.tx(r)).action = 'void', 'void row approved');
    perform pg_temp.check(not exists (select 1 from public.ledger_entries where id in (v, r)), 'neither row in ledger');
    perform pg_temp.check(pg_temp.balance('dept-a') = 40000, 'balance without the voided expense');
end $$;

-- 8. Overdue: 총무 and 부학회장 audit, the first audit warns the 학회장 once, the 학회장 can still act
do $$
declare v bigint; w bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.draft('dept-a', 'expense', 2000);
    perform public.submit_transaction(v);
    perform pg_temp.as_user(2);
    perform pg_temp.sign(v);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    reset role;
    update public.transactions set stage_entered_at = now() - interval '72 hours' where id = v;
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(v) = array['audit', 'reject'], '총무 may audit when overdue');
    perform pg_temp.check(pg_temp.sign(v) = 'approving', 'first audit keeps waiting');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', 'second audit approves');
    perform pg_temp.check((select count(*) from public.officer_warnings where transaction_id = v) = 1, 'one warning');
    perform pg_temp.check((select m.user_id from public.officer_warnings w2 join public.memberships m on m.id = w2.membership_id
                           where w2.transaction_id = v) = pg_temp.u(1), 'warning on the 학회장');

    perform pg_temp.as_user(2);
    w := pg_temp.draft('dept-a', 'expense', 3000);
    perform public.submit_transaction(w);
    reset role;
    update public.transactions set stage_entered_at = now() - interval '5 days' where id = w;
    perform pg_temp.as_user(3);
    perform pg_temp.sign(w);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(w) = 'approved', '학회장 approves mid-audit');
    perform pg_temp.check((select count(*) from public.officer_warnings where transaction_id = w) = 1, 'warning stays');
end $$;

-- 9. Read-only years, outsiders and direct writes
do $$ begin
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format('select public.save_draft(null, %s, null, %L, %s, %L, 100, %L)',
                                 pg_temp.year_id('dept-a', 2027), 'expense', pg_temp.cat('dept-a', 'expense', '식비'),
                                 '2027-03-02', 'x'), '%권한이 없습니다%');
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 100)$q$, '%권한이 없습니다%');
    perform pg_temp.check((select count(*) from public.transactions where status = 'draft') = 0, 'incoming sees no drafts');
    perform pg_temp.check(exists (select 1 from public.ledger_entries), 'incoming officer reads the previous ledger');
    perform pg_temp.check(public.allowed_actions(pg_temp.get('t2')) = '{}', 'no actions for a read-only reader');
    perform pg_temp.as_user(8);
    perform pg_temp.fails($q$select pg_temp.draft('dept-a', 'expense', 100)$q$, '%권한이 없습니다%');
    perform pg_temp.check(not exists (select 1 from public.transactions), 'outsider reads nothing');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', pg_temp.get('t2')), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(4);
    perform pg_temp.check(not exists (select 1 from public.transactions
                                      where fiscal_year_id = pg_temp.year_id('dept-a', 2026)), 'other org rows hidden');
    perform pg_temp.as_user(1);
    perform pg_temp.fails($q$insert into public.categories (org_id, kind, name) values (1, 'expense', 'x')$q$,
                          '42501%');
    perform pg_temp.fails('update public.transactions set amount = 1', '42501%');
    perform pg_temp.fails('insert into public.audit_log (table_name, row_id, op) values (''x'', 1, ''INSERT'')',
                          '42501%');
    perform pg_temp.fails('select private.lock_transaction(1)', '42501%');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'transactions'), 'history readable');
end $$;

-- Even the owner cannot delete ledger rows or rewrite history
do $$ begin
    perform pg_temp.fails('delete from public.transactions', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('update public.audit_log set actor = null', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.transaction_signoffs', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.officer_warnings', '%수정하거나 삭제할 수 없습니다%');
end $$;

-- anon reaches nothing
begin;
set local role anon;
do $$ begin
    perform pg_temp.fails('select 1 from public.transactions', '42501%');
    perform pg_temp.fails('select private.can_read_year(1)', '42501%');
    perform pg_temp.fails('select public.submit_transaction(1)', '42501%');
end $$;
rollback;

-- 10. Vacancies (run last: they change seats). 학회장 seat empty: the 부학회장 acts as 학회장.
do $$ begin
    perform pg_temp.as_user(3);
    perform pg_temp.put('stuck', pg_temp.draft('dept-a', 'expense', 100));
    perform public.submit_transaction(pg_temp.get('stuck'));
    perform pg_temp.as_user(2);
    perform pg_temp.sign(pg_temp.get('stuck'));
end $$;
select pg_temp.put('chair1', id) from public.memberships
where user_id = pg_temp.u(1) and status = 'active' and role_id in (select id from public.org_roles where name = '학회장');
select pg_temp.revoke_member(1, '학회장');
do $$
declare v bigint;
begin
    -- The 학회장 left after the 총무 confirmed a 부학회장 row: the 총무 finishes it instead of leaving it stuck
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(pg_temp.get('stuck')) = array['confirm', 'reject'], 'stuck row actionable');
    perform pg_temp.check(pg_temp.sign(pg_temp.get('stuck')) = 'approved', 'stuck row finished by the 총무');
    perform pg_temp.as_user(3);
    v := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', 'acting 학회장 row -> confirming');
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', 'acting 학회장 row ends at the 총무');

    v := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.check(public.submit_transaction(v) = 'approving', '총무 row -> approving');
    reset role;
    update public.transactions set stage_entered_at = now() - interval '10 days' where id = v;
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.allowed_actions(v) = array['cancel'], 'no overdue audit while the 학회장 seat is empty');
    perform pg_temp.as_user(3);
    perform pg_temp.check(public.allowed_actions(v) = array['approve', 'reject'], '부학회장 holds the approve step');
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '부학회장 approves for the empty seat');
end $$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1);

-- 총무 seat empty: the 부학회장 confirms; the 총무's approved row may now be corrected by another officer
do $$ begin
    -- The 총무's correction is rejected (visible to everyone), then the 총무 leaves without fixing it
    perform pg_temp.as_user(2);
    perform pg_temp.put('t2abandoned', pg_temp.draft('dept-a', 'expense', 11000, '2026-03-02', pg_temp.get('t2')));
    perform public.submit_transaction(pg_temp.get('t2abandoned'));
    perform pg_temp.as_user(1);
    perform pg_temp.reject(pg_temp.get('t2abandoned'), '금액 확인 필요');
end $$;
select pg_temp.revoke_member(2, '총무');
do $$
declare v bigint;
begin
    perform pg_temp.as_user(1);
    v := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', '학회장 row -> confirming');
    perform pg_temp.as_user(3);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '부학회장 confirms for the empty 총무 seat');

    perform pg_temp.as_user(3);
    v := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.check(public.submit_transaction(v) = 'approving', '부학회장 row skips the confirm it would do');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '학회장 approves');

    perform pg_temp.check(public.allowed_actions(pg_temp.get('t2')) = array['revise', 'void'],
                          'officer may correct a row whose author left');
    perform pg_temp.check(pg_temp.draft('dept-a', 'expense', 12000, '2026-03-02', pg_temp.get('t2')) is not null,
                          'successor corrects despite the abandoned draft');
    perform pg_temp.check((pg_temp.tx(pg_temp.get('t2abandoned'))).status = 'cancelled', 'abandoned draft cancelled');
end $$;

-- Concurrent office: the 학회장 also holds 총무, so their own row needs another officer's check
select pg_temp.add_member('dept-a', 2026, '총무', 1);
do $$
declare v bigint;
begin
    perform pg_temp.as_user(1);
    v := pg_temp.draft('dept-a', 'expense', 100);
    perform pg_temp.check(public.submit_transaction(v) = 'confirming', 'all steps were the author -> check');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', v), '%차례가 아닙니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', 'another officer checks it');

end $$;

-- A replaced 총무's audit does not let the new 총무 stand in for the 부학회장
select pg_temp.revoke_member(1, '총무'), pg_temp.add_member('dept-a', 2026, '총무', 2);
do $$
declare v bigint;
begin
    perform pg_temp.as_user(3);
    v := pg_temp.put('swap', pg_temp.draft('dept-a', 'expense', 100));
    perform public.submit_transaction(v);
    perform pg_temp.as_user(2);
    perform pg_temp.sign(v);
    reset role;
    -- Deadline 28 hours ago: the chair then was u1's first appointment, revoked since and reappointed
    update public.transactions set stage_entered_at = now() - interval '100 hours' where id = v;
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(v) = 'approving', 'old 총무 audits');
end $$;
select pg_temp.revoke_member(2, '총무'), pg_temp.add_member('dept-a', 2026, '총무', 8);
do $$
declare v bigint := pg_temp.get('swap');
begin
    perform pg_temp.as_user(8);
    perform pg_temp.check(pg_temp.sign(v) = 'approving', 'new 총무 audit alone is not enough');
    perform pg_temp.as_user(3);
    perform pg_temp.check(pg_temp.sign(v) = 'approved', '부학회장 audit completes it');
    perform pg_temp.check((select w.membership_id from public.officer_warnings w where w.transaction_id = v)
                          = pg_temp.get('chair1'), 'warning on the membership that held the chair at the deadline');
end $$;

select 'ledger_approval_test: all checks passed' as result;
