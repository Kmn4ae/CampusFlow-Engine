-- Security baseline (step 2.5): what the per-RPC tests leave implicit.
--   1. anon cannot run any function in public or private (actually invoked, not only the catalog check)
--   2. A signed-in role with no user (auth.uid() null) is refused by every write RPC (25), with arguments that would succeed
--      for the right officer, and nothing is written
--   3. audit_log follows the source row: other organizations see none of it (transactions, categories, events), a
--      draft's history stays the author's until submitted, then the year's officers read all of it (intended)
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261219, or after
-- the stubs + schema.sql + 20261215_evidence_storage.sql:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql -f ../migrations/20261218_event_fees.sql -f ../migrations/20261219_refund_engine.sql -f security_baseline_test.sql
-- Same fixture as evidence_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; dept-b 2026 open: 4, 5, 7;
-- 8 has no membership).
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

create function pg_temp.no_session() returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', '', true);
    set local role authenticated;
end $$;
-- Control: the same call made by the right officer succeeds; then it is rolled back (the subtransaction undoes the
-- writes and the role switch)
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
create function pg_temp.path(n int, f text) returns text language sql immutable as
$$ select pg_temp.u(n)::text || '/evidence/' || f $$;
-- Hash of everything a write RPC can touch (rows are never printed)
create function pg_temp.footprint() returns text language sql security definer as $$
    select md5(concat_ws('|',
        (select string_agg(t::text, ',' order by t.id) from public.transactions t),
        (select string_agg(r::text, ',' order by r.id) from public.change_requests r),
        (select count(*) from public.transaction_signoffs), (select count(*) from public.request_signoffs),
        (select count(*) from public.audit_log), (select count(*) from public.events),
        (select string_agg(c.id || ':' || c.sort_order || ':' || c.hidden, ',' order by c.id) from public.categories c),
        (select string_agg(x::text, ',' order by x.id) from public.students x),
        (select string_agg(x::text, ',' order by x.id) from public.student_payments x),
        (select string_agg(x::text, ',' order by x.id) from public.cohort_fees x),
        (select string_agg(x::text, ',' order by x.id) from public.bank_rows x),
        (select string_agg(x::text, ',' order by x.id) from public.event_fees x),
        (select string_agg(x::text, ',' order by x.id) from public.event_participants x),
        (select string_agg(x::text, ',' order by x.id) from public.event_payments x),
        (select string_agg(x::text, ',' order by x.id) from public.fee_policies x),
        (select string_agg(x::text, ',' order by x.id) from public.student_refunds x),
        (select string_agg(x::text, ',' order by x.id) from public.transaction_evidences x)))
$$;

-- 1. anon: every function in public and private is refused by the privilege check (trigger functions cannot be
--    called at all). Calls with typed nulls: the check comes before the body.
do $$
declare
    f record;
    n int := 0;
begin
    for f in
        select format('select %s(%s)', p.oid::regproc,
                      (select string_agg('null::' || format_type(t, null), ', ') from unnest(p.proargtypes) t)) as call
        from pg_proc p join pg_namespace s on s.oid = p.pronamespace
        where s.nspname in ('public', 'private') and p.prorettype <> 'trigger'::regtype
    loop
        reset role;
        set local role anon;
        perform pg_temp.fails(f.call, '42501%');
        n := n + 1;
    end loop;
    reset role;
    perform pg_temp.check(n >= 42, format('anon tried every function (%s; 42 = the ledger migrations alone)', n));
end $$;

-- 2. Signed-in role, no user: the 25 write RPCs, each with arguments that work for the right officer
do $$
declare
    d bigint;
    w bigint;
    a bigint;
begin
    perform pg_temp.as_user(2);
    d := pg_temp.put('draft', pg_temp.draft('dept-a', 'expense', 1000));
    w := pg_temp.put('waiting', pg_temp.draft('dept-a', 'expense', 2000));
    perform pg_temp.check(public.submit_transaction(w) = 'approving', 'setup: 총무 skips confirm');
    a := pg_temp.put('approved', pg_temp.draft('dept-a', 'expense', 3000));
    perform public.submit_transaction(a);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(a) = 'approved', 'setup: approved row');
    perform pg_temp.as_user(2);
    perform pg_temp.put('request', pg_temp.req('dept-a', 'event_add', '{"name": "세션 없는 행사"}'));
    perform pg_temp.put('deposit', pg_temp.draft('dept-a', 'income', 1000));
    reset role;
    insert into public.students (org_id, student_no, name, status, cohort)
    select org_id, '2026000001', '세션', 'enrolled', 2026 from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.put('student', (select max(id) from public.students));
    insert into public.bank_rows (org_id, occurred_at, out_amount, in_amount, balance, imported_by)
    select org_id, '2026-03-01 00:00:00+09', 2000, 0, 8000, pg_temp.u(2) from public.fiscal_years
    where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.put('bankrow', (select max(id) from public.bank_rows));
    update public.transactions set duplicate_suspect = true where id = d; -- so clear_duplicate has work to do
    -- an event with one participant and a 참가비 draft of 총무's
    insert into public.events (org_id, fiscal_year_id, name)
    select org_id, id, '참가비 행사' from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.put('event', (select max(id) from public.events));
    insert into public.event_participants (org_id, fiscal_year_id, event_id, kind, name)
    select org_id, fiscal_year_id, id, 'external', '세션' from public.events where id = pg_temp.get('event');
    perform pg_temp.put('participant', (select max(id) from public.event_participants));
    perform pg_temp.as_user(2);
    perform pg_temp.put('fee_deposit', public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'income',
        pg_temp.cat('dept-a', 'income', '행사 참가비'), '2026-03-02', 1000, 's', '', '', false, pg_temp.get('event')));
    -- a 환불 draft of 총무's with one extra document, for a student who has paid 5,000 in the past
    perform pg_temp.put('refund', public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'expense',
        pg_temp.cat('dept-a', 'expense', '환불'), '2026-03-02', 1000, 's'));
    reset role;
    insert into public.student_payments (org_id, student_id, source, amount, basis, request_id)
    select org_id, pg_temp.get('student'), 'legacy', 5000, 'none', pg_temp.get('request')
    from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026);
    insert into public.transaction_evidences (org_id, transaction_id, path, file_hash)
    select org_id, id, pg_temp.path(2, 'extra.pdf'), 'h' from public.transactions where id = pg_temp.get('refund');
    perform pg_temp.put('extra', (select max(id) from public.transaction_evidences));
end $$;
create temp table calls (who int, sql text, refused text);
insert into calls
select v.who, v.sql, v.refused
from (select pg_temp.year_id('dept-a', 2026) as y, pg_temp.cat('dept-a', 'expense', '식비') as food,
             pg_temp.get('draft') as d, pg_temp.get('waiting') as w, pg_temp.get('approved') as a,
             pg_temp.get('request') as r, pg_temp.get('deposit') as f, pg_temp.get('student') as st, pg_temp.get('bankrow') as br,
             pg_temp.get('event') as ev, pg_temp.get('participant') as pt, pg_temp.get('fee_deposit') as ed,
             pg_temp.get('refund') as rf, pg_temp.get('extra') as ex) k
cross join lateral (values
    (2, format('select public.save_draft(null, %s, null, ''expense'', %s, ''2026-03-02'', 1, ''s'')', k.y, k.food),
        '이 연도 장부에 기록할 권한이 없습니다'),
    (2, format('select public.save_draft(%s, %s, null, ''expense'', %s, ''2026-03-02'', 1, ''s'')', k.d, k.y, k.food),
        '거래를 찾을 수 없습니다'),
    (2, format('select public.submit_transaction(%s)', k.d), '거래를 찾을 수 없습니다'),
    (1, format('select public.sign_transaction(%s, %L)', k.w, (pg_temp.tx(k.w)).updated_at), '거래를 찾을 수 없습니다'),
    (1, format('select public.reject_transaction(%s, ''사유'', %L)', k.w, (pg_temp.tx(k.w)).updated_at),
        '거래를 찾을 수 없습니다'),
    (2, format('select public.cancel_transaction(%s)', k.d), '거래를 찾을 수 없습니다'),
    (2, format('select public.request_void(%s, ''사유'')', k.a),
        '승인된 거래의 작성자(또는 작성자가 물러난 경우 그 연도 임원)만 수정·취소를 요청할 수 있습니다'),
    (2, format('select public.request_change(%s, ''event_add'', ''{"name": "다른 행사"}'')', k.y),
        '이 연도 장부에 기록할 권한이 없습니다'),
    (1, format('select public.sign_request(%s, %L)', k.r, (pg_temp.cr(k.r)).updated_at), '변경 요청을 찾을 수 없습니다'),
    (1, format('select public.reject_request(%s, ''사유'', %L)', k.r, (pg_temp.cr(k.r)).updated_at),
        '변경 요청을 찾을 수 없습니다'),
    (2, format('select public.cancel_request(%s)', k.r), '변경 요청을 찾을 수 없습니다'),
    (3, format('select public.reorder_categories(%s, ''expense'', %L)', k.y,
               (select array_agg(c.id order by c.sort_order desc) from public.categories c
                join public.fiscal_years fy on fy.org_id = c.org_id where fy.id = k.y and c.kind = 'expense')),
        '이 연도 장부에 기록할 권한이 없습니다'),
    (2, format('select public.attach_evidence(%s, %L, ''h'', '''', null, false)', k.d, pg_temp.path(2, 'x.jpg')),
        '거래를 찾을 수 없습니다'),
    (2, format('select public.clear_duplicate(%s, %L)', k.d, (pg_temp.tx(k.d)).updated_at), '거래를 찾을 수 없습니다'),
    (2, format('select public.import_roster(%s, %L, 4)', (select org_id from public.fiscal_years where id = k.y),
               '[{"student_no": "2026000002", "name": "명단", "status": "enrolled"}]'), '학생 명단을 고칠 권한이 없습니다'),
    (3, format('select public.update_student(%s, ''이름'', ''leave'', %L)', k.st,
               (select updated_at from public.students where id = k.st)), '학생을 찾을 수 없습니다'),
    (2, format('select public.set_payment_links(%s, %L)', k.f, jsonb_build_array(jsonb_build_object('student_id', k.st, 'amount', 1))),
        '거래를 찾을 수 없습니다'),
    -- the row continues the stored balance (8,000 before this row), so the import is the right officer's valid call
    (2, format('select public.import_bank_rows(%s, %L)', (select org_id from public.fiscal_years where id = k.y),
               '[{"occurred_at": "2026-03-02 09:00:00", "out_amount": 100, "in_amount": 0, "balance": 7900}]'),
        '은행 거래내역을 가져올 권한이 없습니다'),
    (2, format('select public.link_bank_row(%s, %s)', k.br, k.w), '은행 내역을 찾을 수 없습니다'),
    (2, format('select public.unlink_bank_row(%s)', k.br), '은행 내역을 찾을 수 없습니다'),
    (3, format('select public.add_event_participants(%s, %L)', k.ev, '[{"kind": "faculty", "name": "교수"}]'),
        '행사 참가자를 고칠 권한이 없습니다'),
    (3, format('select public.remove_event_participant(%s)', k.pt), '행사 참가자를 고칠 권한이 없습니다'),
    (2, format('select public.set_event_payments(%s, %L)', k.ed,
               jsonb_build_array(jsonb_build_object('participant_id', k.pt, 'amount', 1000))), '거래를 찾을 수 없습니다'),
    (2, format('select public.set_refund_link(%s, %L)', k.rf, jsonb_build_object('student_id', k.st, 'reason', 'withdrawn',
               'consumed_semesters', 1, 'deducted_items', '[]'::jsonb, 'applied_rate', 0.7, 'calculated_amount', 1000,
               'applied_rule_snapshot', '{}'::jsonb)), '거래를 찾을 수 없습니다'),
    (2, format('select public.add_transaction_evidence(%s, %L, ''h2'')', k.rf, pg_temp.path(2, 'more.pdf')), '거래를 찾을 수 없습니다'),
    (2, format('select public.remove_transaction_evidence(%s)', k.ex), '거래를 찾을 수 없습니다')
) v(who, sql, refused);
do $$
declare
    c record;
    before text := pg_temp.footprint();
begin
    perform pg_temp.check((select count(distinct substring(sql from 'public\.([a-z_]+)\(')) from calls) = 25,
                          'all 25 write RPCs are called');
    for c in select * from calls loop
        perform pg_temp.no_session();
        perform pg_temp.fails(c.sql, 'P0001: ' || c.refused);
        reset role;
        perform pg_temp.succeeds_then_undo(c.who, c.sql);
    end loop;
    perform pg_temp.check(pg_temp.footprint() = before, 'refused and undone calls leave every table as it was');
end $$;

-- 3. audit_log follows the source row's own read rules
create function pg_temp.org_of(p_table text, p_row bigint) returns text language sql security definer as $$
    select o.slug from public.organizations o
    where o.id = case p_table
        when 'transactions' then (select t.org_id from public.transactions t where t.id = p_row)
        when 'categories' then (select c.org_id from public.categories c where c.id = p_row)
        when 'events' then (select e.org_id from public.events e where e.id = p_row) end
$$;
-- History rows of one organization's table as user n sees them (counted, never printed)
create function pg_temp.logs_of_org(n int, p_slug text, p_table text) returns bigint language plpgsql as $$
declare v bigint;
begin
    perform pg_temp.as_user(n);
    select count(*) into v from public.audit_log a
    where a.table_name = p_table and pg_temp.org_of(a.table_name, a.row_id) = p_slug;
    reset role;
    return v;
end $$;
-- History rows of one transaction as user n sees them; draft_era = updates made before it was submitted
create function pg_temp.logs_of_tx(n int, p_id bigint, p_draft_era boolean default false) returns bigint
language plpgsql as $$
declare v bigint;
begin
    if n = 0 then reset role; else perform pg_temp.as_user(n); end if;
    select count(*) into v from public.audit_log a
    where a.table_name = 'transactions' and a.row_id = p_id
      and (not p_draft_era or (a.old_row is not null and a.old_row ->> 'submitted_at' is null));
    reset role;
    return v;
end $$;
do $$
declare
    r bigint;
    tbl text;
begin
    -- dept-a gets an event through an approved request (categories were seeded, transactions written in 2)
    perform pg_temp.as_user(2);
    r := pg_temp.req('dept-a', 'event_add', '{"name": "기록 행사"}');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.rsign(r) = 'approved', 'setup: event added');
    reset role;
    foreach tbl in array array['transactions', 'categories', 'events'] loop
        perform pg_temp.check(pg_temp.logs_of_org(3, 'dept-a', tbl) > 0, tbl || ': the year''s officer reads its history');
        perform pg_temp.check(pg_temp.logs_of_org(4, 'dept-a', tbl) = 0, tbl || ': another organization reads none');
        perform pg_temp.check(pg_temp.logs_of_org(8, 'dept-a', tbl) = 0, tbl || ': no membership reads none');
    end loop;
    perform pg_temp.check(pg_temp.logs_of_org(4, 'dept-b', 'categories') > 0, 'dept-b reads its own history');
end $$;
-- A draft's history is the author's until it is submitted; then the year's officers read all of it, the draft-era
-- edits (old_row included) too. Intended: the approvers see how the row reached them (documented in SECURITY.md).
do $$
declare
    d bigint;
    k bigint;
begin
    perform pg_temp.as_user(2);
    d := pg_temp.draft('dept-a', 'expense', 4000);
    perform public.save_draft(d, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'),
                              '2026-03-02', 4500, '적요');
    reset role;
    k := pg_temp.logs_of_tx(0, d);
    perform pg_temp.check(pg_temp.logs_of_tx(0, d, true) > 0, 'setup: a draft-era edit is logged');
    perform pg_temp.check(pg_temp.logs_of_tx(2, d) = k, 'the author reads the draft history');
    perform pg_temp.check(pg_temp.logs_of_tx(3, d) = 0, 'another officer reads none of it before submit');
    perform pg_temp.as_user(2);
    perform public.submit_transaction(d);
    reset role;
    perform pg_temp.check(pg_temp.logs_of_tx(3, d) = pg_temp.logs_of_tx(0, d), 'after submit the officer reads all of it');
    perform pg_temp.check(pg_temp.logs_of_tx(3, d, true) = pg_temp.logs_of_tx(0, d, true), '... the draft-era edits too');
    perform pg_temp.check(pg_temp.logs_of_tx(4, d) = 0, 'another organization still reads none');
end $$;

-- 4. Authority boundaries no earlier test refused (see SECURITY.md): each call comes from an officer of the same year
--    who can read the row, so only the author or turn rule stops it
do $$
declare
    g bigint;
    j bigint;
begin
    perform pg_temp.as_user(2);
    g := pg_temp.draft('dept-a', 'expense', 5000);
    perform public.submit_transaction(g); -- approving: the 학회장's turn
    j := pg_temp.draft('dept-a', 'expense', 6000);
    perform public.submit_transaction(j);
    perform pg_temp.as_user(1);
    perform pg_temp.reject(j, '다시');
    perform pg_temp.check((pg_temp.tx(j)).status = 'rejected', 'setup: rejected row');
    perform pg_temp.as_user(3); -- 부학회장: an officer of the year, neither author nor the one whose turn it is
    perform pg_temp.fails(format('select public.cancel_transaction(%s)', g), '%작성자가 승인 전에만 취소할 수 있습니다%');
    perform pg_temp.fails(format('select public.submit_transaction(%s)', j), '%작성자가 임시저장·반려 상태에서만 제출할 수 있습니다%');
    perform pg_temp.fails(format('select pg_temp.reject(%s, ''사유'')', g), '%지금 이 거래를 반려할 차례가 아닙니다%');
    perform pg_temp.fails(format('select pg_temp.rreject(%s, ''사유'')', pg_temp.get('request')),
                          '%지금 이 요청을 반려할 차례가 아닙니다%');
    perform pg_temp.fails(format('select public.request_void(%s, ''사유'')', pg_temp.get('approved')),
                          '%작성자(또는 작성자가 물러난 경우 그 연도 임원)만%');
    perform pg_temp.as_user(1); -- whose turn it is, from a stale screen
    perform pg_temp.fails(format('select public.reject_request(%s, ''사유'', %L)', pg_temp.get('request'), '2000-01-01'::timestamptz),
                          '%변경 요청이 바뀌었습니다%');
    perform pg_temp.as_user(2); -- the author, once approved
    perform pg_temp.fails(format('select public.cancel_transaction(%s)', pg_temp.get('approved')),
                          '%작성자가 승인 전에만 취소할 수 있습니다%');
    reset role;
end $$;

select 'security_baseline_test: all checks passed' as result;
