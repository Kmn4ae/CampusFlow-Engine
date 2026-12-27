-- Security baseline (step 2.5): what the per-RPC tests leave implicit.
--   1. anon cannot run any function in public or private (actually invoked, not only the catalog check), except the one
--      published on purpose: get_public_settlement(text) (20261224), which is then called by anon and checked on its own
--   2. A signed-in role with no user (auth.uid() null) is refused by every write RPC (43), with arguments that would succeed
--      for the right officer, and nothing is written. 2b: a year with a requested close refuses the 27 ledger write RPCs
--      (20261223 freeze; the invite, membership and handover RPCs have their own rules, officer_invites_test,
--      membership_governance_test and handover_acknowledgements_test), and the same calls work again after the request is withdrawn
--   3. audit_log follows the source row: other organizations see none of it (transactions, categories, events), a
--      draft's history stays the author's until submitted, then the year's officers read all of it (intended)
--   9. the set helpers behind the RLS policies (20261221) equal the scalar helpers for every user, and the guarded tables
--      show the same rows as the old rules
--   10. the old receipt tables (20261233): signed-in users read their own rows and write none, service_role still writes
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261219, or after
-- the stubs + schema.sql + 20261215_evidence_storage.sql:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f ../migrations/20261217_bank_rows.sql -f ../migrations/20261218_event_fees.sql -f ../migrations/20261219_refund_engine.sql \
--        -f ../migrations/20261220_pre_step6_hardening.sql -f ../migrations/20261221_rls_initplan_and_indexes.sql \
--        -f ../migrations/20261223_fiscal_year_close_and_handover.sql -f ../migrations/20261224_settlement_public_view.sql \
--        -f ../migrations/20261225_budgets.sql -f ../migrations/20261226_org_scoped_catalog.sql \
--        -f ../migrations/20261227_officer_invites.sql -f ../migrations/20261228_db_concurrency_and_freeze_messages.sql \
--        -f ../migrations/20261229_membership_governance.sql -f ../migrations/20261230_handover_acknowledgements.sql \
--        -f ../migrations/20261231_closing_diff_bank_minus_ledger.sql -f ../migrations/20261232_invite_manager_rpc.sql \
--        -f ../migrations/20261233_receipts_read_only.sql -f ../migrations/20261234_storage_upload_officers.sql \
--        -f security_baseline_test.sql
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
        (select string_agg(x::text, ',' order by x.id) from public.transaction_evidences x),
        (select string_agg(x::text, ',' order by x.id) from public.fiscal_year_closings x),
        (select string_agg(x::text, ',' order by x.seq) from public.public_settlement_snapshots x),
        (select string_agg(x::text, ',' order by x.id) from public.budgets x),
        (select string_agg(x::text, ',' order by x.id) from public.budget_lines x),
        (select string_agg(x::text, ',' order by x.id) from public.officer_invites x),
        (select string_agg(x::text, ',' order by x.id) from public.handover_acknowledgements x),
        (select string_agg(x::text, ',' order by x.id) from public.memberships x),
        (select string_agg(x::text, ',' order by x.id) from public.membership_removals x),
        (select string_agg(x::text, ',' order by x.user_id) from public.profiles x),
        (select string_agg(x::text, ',' order by x.id) from public.fiscal_years x),
        (select string_agg(x::text, ',' order by x.id) from public.organizations x),
        (select string_agg(x::text, ',' order by x.id) from public.org_roles x)))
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
          and p.oid <> 'public.get_public_settlement(text)'::regprocedure -- the one public function, below
    loop
        reset role;
        set local role anon;
        perform pg_temp.fails(f.call, '42501%');
        n := n + 1;
    end loop;
    reset role;
    perform pg_temp.check(n >= 42, format('anon tried every function (%s; 42 = the ledger migrations alone)', n));
    -- the exception is exactly one function, and it runs for anon (an unknown slug answers NULL)
    perform pg_temp.check((select count(*) from pg_proc p join pg_namespace s on s.oid = p.pronamespace
                           where s.nspname in ('public', 'private') and has_function_privilege('anon', p.oid, 'execute')) = 1
                          and has_function_privilege('anon', 'public.get_public_settlement(text)'::regprocedure, 'execute'),
                          'anon may execute get_public_settlement and nothing else');
    set local role anon;
    perform pg_temp.check(public.get_public_settlement('0123456789abcdef0123456789abcdef') is null
                          and public.get_public_settlement(null) is null, 'anon calls get_public_settlement: NULL for no snapshot');
    reset role;
end $$;

-- 2. Signed-in role, no user: the 30 write RPCs, each with arguments that work for the right officer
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
-- Year-end close fixtures in two organizations of their own (dept-y: a requested close, 10 = 학회장, 11 = 총무; dept-z: 2025 closed
-- with a 5,000 won close, 2026 pending, 12 = 학회장 of both and 13 = 총무 of 2025), so nothing else in this file is frozen or opened
do $$
begin
    reset role;
    insert into auth.users (id) select pg_temp.u(n) from generate_series(10, 13) n;
    insert into public.organizations (slug, name) values ('dept-y', '학과 Y'), ('dept-z', '학과 Z');
    insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
    select o.id, r.name, r.ord, r.ap, r.px, r.cf
    from public.organizations o
    cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false),
                       ('총무', 3, false, false, true)) r(name, ord, ap, px, cf)
    where o.slug in ('dept-y', 'dept-z');
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
    select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
           case when y.status = 'closed' then now() end
    from public.organizations o
    join (values ('dept-y', 2026, 'open'), ('dept-z', 2025, 'closed'), ('dept-z', 2026, 'pending')) y(slug, year, status)
      on y.slug = o.slug;
    perform pg_temp.add_member('dept-y', 2026, '학회장', 10);
    perform pg_temp.add_member('dept-y', 2026, '총무', 11);
    perform pg_temp.add_member('dept-z', 2025, '학회장', 12);
    perform pg_temp.add_member('dept-z', 2025, '총무', 13);
    perform pg_temp.add_member('dept-z', 2026, '학회장', 12);
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(11) from public.fiscal_years where id = pg_temp.year_id('dept-y', 2026);
    perform pg_temp.put('closing', (select max(id) from public.fiscal_year_closings));
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, status, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by, approved_by, approved_at)
    select org_id, id, 'closed', 5000, 0, 0, 0, pg_temp.u(13), pg_temp.u(12), now()
    from public.fiscal_years where id = pg_temp.year_id('dept-z', 2025);
end $$;
-- A snapshot of dept-a 2026 for the withdrawal call (made by 총무, who may)
do $$
begin
    perform pg_temp.as_user(2);
    perform public.publish_settlement_snapshot(pg_temp.year_id('dept-a', 2026), '2026-01-01', '2026-12-31', '세션 없는 결산');
    reset role;
end $$;
-- A draft budget of dept-a 2026 with one line for the approval call (made by 총무, who may)
do $$
begin
    perform pg_temp.as_user(2);
    perform public.upsert_budget_draft(pg_temp.year_id('dept-a', 2026), '세션 없는 예산', '',
        jsonb_build_array(jsonb_build_object('category_id', (select c.id from public.categories c join public.organizations o on o.id = c.org_id
                                                              where o.slug = 'dept-a' and c.name = '식비'), 'planned_amount_krw', 1)));
    reset role;
end $$;
-- A pending invite (dept-a 2027 학회장, to user 8) for the cancel and accept calls (made by the 2026 학회장, who may)
update auth.users set email = 'u8@test.local', email_confirmed_at = now() where id = pg_temp.u(8);
create temp table invite (id bigint, token text);
do $$
declare
    r jsonb;
begin
    perform pg_temp.as_user(1);
    r := public.create_officer_invite(pg_temp.year_id('dept-a', 2027),
        (select id from public.org_roles where org_id = (select org_id from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026))
         and name = '학회장'), 'u8@test.local');
    reset role;
    insert into invite values ((r->>'id')::bigint, r->>'token');
end $$;
-- An open request to remove dept-a's 부학회장 (3), made by its 총무 (2), for the withdraw and approve calls
create function pg_temp.seat_of(n int) returns bigint language sql security definer as
$$ select id from public.memberships where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and user_id = pg_temp.u(n) and status = 'active' $$;
do $$
begin
    perform pg_temp.as_user(2);
    perform pg_temp.put('removal', public.request_membership_removal(pg_temp.seat_of(3), '사유'));
    reset role;
end $$;
-- User 9 is an operator (20261236). The new organization's approver is user 8, whose address is confirmed above
insert into private.operators (user_id) values (pg_temp.u(9));
create temp table calls (who int, sql text, refused text);
insert into calls
select v.who, v.sql, v.refused
from (select pg_temp.year_id('dept-a', 2026) as y, pg_temp.cat('dept-a', 'expense', '식비') as food,
             pg_temp.get('draft') as d, pg_temp.get('waiting') as w, pg_temp.get('approved') as a,
             pg_temp.get('request') as r, pg_temp.get('deposit') as f, pg_temp.get('student') as st, pg_temp.get('bankrow') as br,
             pg_temp.get('event') as ev, pg_temp.get('participant') as pt, pg_temp.get('fee_deposit') as ed,
             pg_temp.get('refund') as rf, pg_temp.get('extra') as ex, pg_temp.get('closing') as cl,
             pg_temp.year_id('dept-c', 2026) as yc, (select org_id from public.fiscal_years where id = pg_temp.year_id('dept-b', 2026)) as ob,
             pg_temp.year_id('dept-z', 2026) as zn, (select id from invite) as iv, (select token from invite) as tk,
             pg_temp.year_id('dept-a', 2027) as yn,
             (select r.id from public.org_roles r join public.organizations o on o.id = r.org_id
              where o.slug = 'dept-a' and r.name = '부학회장') as vice) k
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
    (2, format('select public.remove_transaction_evidence(%s)', k.ex), '거래를 찾을 수 없습니다'),
    -- 20261223: year-end close (each in an organization where the call is the right officer's valid one)
    (5, format('select public.request_fiscal_year_close(%s, ''메모'')', k.yc), '연도 마감은 총무만 요청할 수 있습니다'),
    (11, format('select public.cancel_fiscal_year_close(%s)', k.cl), '마감 요청을 찾을 수 없거나 철회할 권한이 없습니다'),
    (10, format('select public.approve_fiscal_year_close(%s)', k.cl), '마감 요청을 찾을 수 없거나 승인할 권한이 없습니다'),
    (4, format('select public.prepare_next_fiscal_year(%s)', k.ob), '다음 연도는 학회장이 준비할 수 있습니다'),
    (12, format('select public.open_next_fiscal_year(%s)', k.zn), '다음 연도는 마감된 연도의 학회장이 열 수 있습니다'),
    -- 20261224: public settlement snapshots
    (2, format('select public.publish_settlement_snapshot(%s, ''2026-01-01'', ''2026-12-31'', ''공개'')', k.y),
        '결산 공개는 총무·학회장·부학회장만 할 수 있습니다'),
    (2, format('select public.revoke_settlement_snapshot(%L)', (select s.id from public.public_settlement_snapshots s limit 1)),
        '이 공개 결산을 폐기할 권한이 없습니다'),
    -- 20261225: budgets (the reading RPC get_budget_execution writes nothing and is not in this list)
    (2, format('select public.upsert_budget_draft(%s, ''예산'', '''', ''[]'')', k.y), '예산 편성은 총무·학회장·부학회장만 할 수 있습니다'),
    (1, format('select public.approve_budget(%s)', (select b.id from public.budgets b limit 1)), '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다'),
    -- 20261227: officer invites (preview_officer_invite and get_year_invite_manager write nothing and are not in this list)
    (1, format('select public.create_officer_invite(%s, %s, ''a@b.co'')', k.yn, k.vice), '이 연도의 임원을 초대할 권한이 없습니다'),
    (1, format('select public.cancel_officer_invite(%s)', k.iv), '취소할 수 있는 초대가 없습니다'),
    (8, format('select public.accept_officer_invite(%L, ''이름'')', k.tk), '사용할 수 없는 초대입니다'),
    -- 20261229: officers who leave
    (3, format('select public.resign_membership(%s, ''사유'')', pg_temp.seat_of(3)), '사직할 수 있는 내 직책이 없습니다'),
    (3, format('select public.request_membership_removal(%s, ''사유'')', pg_temp.seat_of(2)), '이 연도의 임원만 할 수 있습니다'),
    (2, format('select public.cancel_membership_removal(%s)', pg_temp.get('removal')), '철회할 수 있는 해임 요청이 없습니다'),
    (1, format('select public.approve_membership_removal(%s)', pg_temp.get('removal')), '이 연도의 임원만 할 수 있습니다'),
    -- 20261230: handover
    (12, format('select public.acknowledge_handover(%s)', (select x.id from public.fiscal_year_closings x where x.status = 'closed')),
        '다음 연도의 임원만 인계를 확인할 수 있습니다'),
    -- 20261236: operators (operator_organizations writes nothing and is not in this list)
    (9, format('select public.create_organization(''조직'', ''org-new'', %s, 1, ''회장'', ''부회장'', ''회계'', ''u8@test.local'', ''이름'')',
               extract(year from now() at time zone 'Asia/Seoul')), '조직을 추가할 권한이 없습니다')
) v(who, sql, refused);
do $$
declare
    c record;
    before text := pg_temp.footprint();
    y bigint := pg_temp.year_id('dept-a', 2027);
begin
    perform pg_temp.check((select count(distinct substring(sql from 'public\.([a-z_]+)\(')) from calls) = 43,
                          'all 43 write RPCs are called');
    for c in select * from calls loop
        perform pg_temp.no_session();
        perform pg_temp.fails(c.sql, 'P0001: ' || c.refused);
        reset role;
        perform pg_temp.succeeds_then_undo(c.who, c.sql);
    end loop;
    -- 20261232 reads: without a user it answers NULL, and names the manager to the right officer
    perform pg_temp.no_session();
    perform pg_temp.check(public.get_year_invite_manager(y) is null, 'no user: not told who manages the invites');
    perform pg_temp.as_user(1);
    perform pg_temp.check(public.get_year_invite_manager(y) = pg_temp.u(1), 'the 학회장 of the year before is told');
    reset role;
    -- 20261236 reads: without a user it answers NULL, and lists every organization to an operator
    perform pg_temp.no_session();
    perform pg_temp.check(public.operator_organizations() is null, 'no user: not told which organizations there are');
    perform pg_temp.as_user(9);
    perform pg_temp.check(jsonb_array_length(public.operator_organizations()) > 0, 'an operator is told');
    reset role;
    perform pg_temp.check(pg_temp.footprint() = before, 'refused and undone calls leave every table as it was');
end $$;

-- 2b. The freeze (20261223): while dept-a 2026 has a requested close, each of the 27 ledger write RPCs is refused,
--     says that the freeze is the reason (20261228) and writes nothing. Only the year's active officers are told: anyone
--     else gets the refusal they get in any other year. The same calls work before (2) and after the request is withdrawn (the loop below), so the
--     refusal comes from the freeze alone.
do $$
declare
    c record;
    v_close bigint;
    v_frozen text;
    v_said text;
    n int := 0;
begin
    reset role;
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(2) from public.fiscal_years where id = pg_temp.year_id('dept-a', 2026)
    returning id into v_close;
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via, status, revoked_at, revoked_reason)
    select org_id, fiscal_year_id, role_id, pg_temp.u(9), 'operator', 'revoked', now(), '테스트' from public.memberships
    where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and user_id = pg_temp.u(3);
    v_frozen := pg_temp.footprint();
    for c in select * from calls where sql !~ 'fiscal_year|settlement_snapshot|officer_invite|membership|handover|create_organization' loop
        perform pg_temp.as_user(c.who);
        perform pg_temp.fails(c.sql, case when c.sql ~ 'budget' then 'P0001: 이 연도 예산은 지금 %(열려 있고 마감 요청이 없는 연도만)'
                                          else 'P0001: 마감 요청 중에는 장부를 바꿀 수 없습니다' end);
        reset role;
        n := n + 1;
    end loop;
    perform pg_temp.check(n = 28, format('the freeze was tried on every ledger call: 27 RPCs, save_draft twice (%s)', n));
    -- another organization (4; 11: one that is frozen too), next year's officer (6), no membership (8), removed officer (9)
    for c in select k.sql, u.n as who from calls k, unnest(array[4, 6, 8, 9, 11]) u(n)
             where k.sql !~ 'fiscal_year|settlement_snapshot|officer_invite|membership|handover|create_organization' loop
        perform pg_temp.as_user(c.who);
        v_said := null;
        begin
            execute c.sql;
        exception when others then
            v_said := sqlerrm;
        end;
        reset role;
        perform pg_temp.check(v_said ~ '(권한이 없습니다|찾을 수 없습니다|할 수 있습니다)$',
                              format('user %s is not told about the freeze: [%s] said "%s"', c.who, c.sql, v_said));
    end loop;
    perform pg_temp.check(pg_temp.footprint() = v_frozen, 'a frozen year: refused calls write nothing');
    -- publishing and withdrawing a public settlement are not ledger writes: they stay open during the freeze (by design)
    for c in select * from calls where sql ~ 'settlement_snapshot' loop
        perform pg_temp.succeeds_then_undo(c.who, c.sql);
    end loop;
    -- the 학회장 seat withdraws; the same transaction thaws the year
    perform pg_temp.as_user(1);
    perform public.cancel_fiscal_year_close(v_close);
    reset role;
    perform pg_temp.check((select status from public.fiscal_year_closings where id = v_close) = 'cancelled', 'withdrawn');
    for c in select * from calls where sql !~ 'fiscal_year' and sql !~ 'settlement_snapshot' loop
        perform pg_temp.succeeds_then_undo(c.who, c.sql);
    end loop;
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

-- 9. 20261221: the argument-free set helpers behind the RLS policies are the SET form of the scalar helpers, and
--    the policies that use them show the same rows as the scalar rule. Run last: it changes memberships and years.
--    9a. anon is refused; a signed-in role without a user gets empty sets
do $$
declare
    f text;
begin
    foreach f in array array['my_org_ids', 'my_readable_year_ids', 'my_roster_org_ids', 'my_handover_year_ids'] loop
        reset role;
        set local role anon;
        perform pg_temp.fails(format('select * from private.%I()', f), '42501%');
        reset role;
        perform pg_temp.check(not has_function_privilege('anon', format('private.%I()', f), 'execute'), format('anon has no execute privilege on %s', f));
        perform pg_temp.no_session();
        perform pg_temp.check((select count(*) from private.my_org_ids()) = 0, 'no session: my_org_ids is empty');
        perform pg_temp.check((select count(*) from private.my_readable_year_ids()) = 0, 'no session: my_readable_year_ids is empty');
        perform pg_temp.check((select count(*) from private.my_roster_org_ids()) = 0, 'no session: my_roster_org_ids is empty');
        perform pg_temp.check((select count(*) from private.my_handover_year_ids()) = 0, 'no session: my_handover_year_ids is empty');
    end loop;
    reset role;
end $$;

--    9b. For every user (and nobody) each set equals {id : scalar helper(id)}; the scalar helpers are the oracle.
--    Rows the policies guard are compared with the old rule written out again, per table.
create function pg_temp.set_of(p_fn text) returns bigint[] language plpgsql as $$
declare r bigint[];
begin
    execute format('select coalesce(array_agg(x order by x), ''{}'') from private.%I() x', p_fn) into r;
    return r;
end $$;
create function pg_temp.truth(p_what text) returns bigint[] language plpgsql security definer as $$
declare r bigint[];
begin
    execute case p_what
        when 'orgs' then 'select coalesce(array_agg(o.id order by o.id), ''{}'') from public.organizations o where private.is_org_member(o.id)'
        when 'years' then 'select coalesce(array_agg(y.id order by y.id), ''{}'') from public.fiscal_years y where private.can_read_year(y.id)'
        when 'roster' then 'select coalesce(array_agg(o.id order by o.id), ''{}'') from public.organizations o where private.can_read_roster(o.id)'
    end into r;
    return r;
end $$;
-- the old policy rules, evaluated as the owner for the current JWT subject; one row per id they let through
create function pg_temp.old_rule(p_table text) returns bigint[] language plpgsql security definer as $$
declare r bigint[];
begin
    execute format('select coalesce(array_agg(id order by id), ''{}'') from %s', case p_table
        when 'organizations' then 'public.organizations where private.is_org_member(id)'
        when 'org_roles' then 'public.org_roles where private.is_org_member(org_id)'
        when 'fiscal_years' then 'public.fiscal_years where private.can_read_year(id)'
        when 'memberships' then 'public.memberships where private.can_read_year(fiscal_year_id)'
        when 'categories' then 'public.categories where private.is_org_member(org_id)'
        when 'transactions' then 'public.transactions where private.can_read_year(fiscal_year_id) and (submitted_at is not null or author_id = auth.uid())'
        when 'events' then 'public.events where private.can_read_year(fiscal_year_id)'
        when 'change_requests' then 'public.change_requests where private.can_read_year(fiscal_year_id) and (kind not in (''student_cohort'', ''legacy_payments'', ''student_entry_type'') or private.can_read_roster(org_id))'
        when 'students' then 'public.students where private.can_read_roster(org_id)'
        when 'cohort_fees' then 'public.cohort_fees where private.is_org_member(org_id)'
    end) into r;
    return r;
end $$;
create function pg_temp.visible(p_table text) returns bigint[] language plpgsql as $$
declare r bigint[];
begin
    execute format('select coalesce(array_agg(id order by id), ''{}'') from public.%I', p_table) into r;
    return r;
end $$;

-- rows in the tables the roster rules guard (owner insert; the write RPCs are tested elsewhere)
insert into public.students (org_id, student_no, name, status, cohort)
select o.id, '2026000001', '가나다', 'enrolled', 2026 from public.organizations o
on conflict (org_id, student_no) do nothing;
insert into public.cohort_fees (org_id, cohort, amount) select o.id, 2026, 100000 from public.organizations o
on conflict (org_id, cohort) do nothing;

create function pg_temp.compare_all(p_label text) returns void language plpgsql as $$
declare
    n int;
    t text;
begin
    for n in 0..9 loop
        if n = 0 then perform pg_temp.no_session(); else perform pg_temp.as_user(n); end if;
        perform pg_temp.check(pg_temp.set_of('my_org_ids') = pg_temp.truth('orgs'), format('%s: my_org_ids = is_org_member (user %s)', p_label, n));
        perform pg_temp.check(pg_temp.set_of('my_readable_year_ids') = pg_temp.truth('years'), format('%s: my_readable_year_ids = can_read_year (user %s)', p_label, n));
        perform pg_temp.check(pg_temp.set_of('my_roster_org_ids') = pg_temp.truth('roster'), format('%s: my_roster_org_ids = can_read_roster (user %s)', p_label, n));
        foreach t in array array['organizations', 'org_roles', 'fiscal_years', 'memberships', 'categories', 'transactions',
                                 'events', 'change_requests', 'students', 'cohort_fees'] loop
            perform pg_temp.check(pg_temp.visible(t) = pg_temp.old_rule(t), format('%s: %s shows what the old rule showed (user %s)', p_label, t, n));
        end loop;
    end loop;
    reset role;
end $$;
select pg_temp.compare_all('fixture');

-- Known answers, so the comparison cannot pass by both sides being empty
do $$
begin
    perform pg_temp.as_user(6); -- 2027 (pending) officer of dept-a: reads 2025, 2026 and 2027, and the roster
    perform pg_temp.check(cardinality(pg_temp.set_of('my_readable_year_ids')) = 3, '2027 officer reads three years');
    perform pg_temp.check(cardinality(pg_temp.set_of('my_roster_org_ids')) = 1, '2027 (pending) officer reads the roster');
    perform pg_temp.as_user(1); -- 2026 officer: not the pending 2027 year
    perform pg_temp.check(cardinality(pg_temp.set_of('my_readable_year_ids')) = 2, '2026 officer reads 2025 and 2026 only');
    perform pg_temp.as_user(8); -- no membership
    perform pg_temp.check(cardinality(pg_temp.set_of('my_org_ids')) = 0, 'no membership: no organization');
    reset role;
end $$;

-- A revoked officer, an officer of a closed year only, and an organization whose year was closed
select pg_temp.revoke_member(6, '총무');
select pg_temp.add_member('dept-a', 2025, '총무', 9);
update public.fiscal_years set status = 'closed', closed_at = now()
where org_id = (select id from public.organizations where slug = 'dept-c') and year = 2026;
select pg_temp.compare_all('after changes');
do $$
begin
    perform pg_temp.as_user(6); -- revoked: nothing
    perform pg_temp.check(cardinality(pg_temp.set_of('my_org_ids')) = 0 and cardinality(pg_temp.set_of('my_readable_year_ids')) = 0,
                          'a revoked officer reads nothing');
    perform pg_temp.as_user(9); -- closed 2025 only: the organization and that year, no roster
    perform pg_temp.check(cardinality(pg_temp.set_of('my_org_ids')) = 1 and cardinality(pg_temp.set_of('my_readable_year_ids')) = 1
                          and cardinality(pg_temp.set_of('my_roster_org_ids')) = 0, 'closed-year officer: year yes, roster no');
    perform pg_temp.as_user(5); -- dept-b open, dept-c closed: roster of dept-b only
    perform pg_temp.check(cardinality(pg_temp.set_of('my_roster_org_ids')) = 1, 'closed organization drops out of the roster set');
    reset role;
end $$;

--    9c. audit_log.transaction_id is set for the four link tables only, from the new row or else the old row
do $$
declare
    first_id bigint := (select coalesce(max(id), 0) from public.audit_log);
    r record;
begin
    begin
        insert into public.audit_log (table_name, row_id, op, old_row, new_row) values
            ('student_payments', 1, 'INSERT', null, '{"org_id": 1, "transaction_id": 41}'),
            ('event_payments', 2, 'DELETE', '{"org_id": 1, "transaction_id": 42}', null),
            ('student_refunds', 3, 'UPDATE', '{"transaction_id": 43}', '{"transaction_id": 44}'),
            ('transaction_evidences', 4, 'INSERT', null, '{"transaction_id": 45}'),
            ('student_payments', 5, 'INSERT', null, '{"org_id": 1}'),
            ('transactions', 6, 'UPDATE', null, '{"transaction_id": 46}'),
            ('bank_rows', 7, 'INSERT', null, '{"transaction_id": 47}');
        for r in select row_id, transaction_id from public.audit_log where id > first_id loop
            perform pg_temp.check(r.transaction_id is not distinct from case r.row_id when 1 then 41 when 2 then 42 when 3 then 44 when 4 then 45 end,
                                  format('audit_log.transaction_id of row %s is %s', r.row_id, r.transaction_id));
        end loop;
        perform pg_temp.check((select count(*) from public.audit_log where id > first_id) = 7, 'seven rows were logged');
        raise exception 'undo';
    exception when others then
        if sqlerrm <> 'undo' then raise; end if;
    end;
end $$;

--    9d. The four link tables' history follows the transaction it hangs on: a roster officer who is not the author does not
--        read the history of an unsubmitted draft's links, and reads it once the draft is submitted (as for the transaction)
do $$
declare
    first_id bigint := (select coalesce(max(id), 0) from public.audit_log);
    org bigint := (select id from public.organizations where slug = 'dept-a');
    draft bigint := pg_temp.get('draft');       -- user 2's draft, never submitted
    sent bigint := pg_temp.get('waiting');      -- submitted
    tn text;
    n int;
begin
    begin
        foreach tn in array array['student_payments', 'event_payments', 'student_refunds', 'transaction_evidences'] loop
            insert into public.audit_log (table_name, row_id, op, new_row)
            values (tn, 900, 'INSERT', jsonb_build_object('org_id', org, 'transaction_id', draft)),
                   (tn, 901, 'INSERT', jsonb_build_object('org_id', org, 'transaction_id', sent));
        end loop;
        perform pg_temp.as_user(3); -- roster officer of the year, not the author
        n := (select count(*) from public.audit_log where id > first_id and row_id = 900);
        perform pg_temp.check(n = 0, format('another officer reads %s link logs of an unsubmitted draft', n));
        n := (select count(*) from public.audit_log where id > first_id and row_id = 901);
        perform pg_temp.check(n = 4, format('a submitted transaction''s link logs are read (%s of 4)', n));
        perform pg_temp.as_user(2); -- the author
        n := (select count(*) from public.audit_log where id > first_id and row_id = 900);
        perform pg_temp.check(n = 4, format('the author reads the logs of their own draft (%s of 4)', n));
        perform pg_temp.as_user(4); -- another organization
        n := (select count(*) from public.audit_log where id > first_id and row_id in (900, 901));
        perform pg_temp.check(n = 0, 'another organization reads none of them');
        perform pg_temp.as_user(9); -- closed-year officer: not on the roster
        n := (select count(*) from public.audit_log where id > first_id and row_id in (900, 901));
        perform pg_temp.check(n = 0, 'an officer of a closed year only does not read the link logs');
        reset role;
        raise exception 'undo';
    exception when others then
        if sqlerrm <> 'undo' then raise; end if;
        reset role;
    end;
end $$;

-- 10. The old receipt tables (20261233): a signed-in user reads their own rows and writes none, neither directly nor through
--     the two receipt functions; the desktop tool (service_role) still writes. Only schema.sql has these tables. The earlier
--     grants come back first, so that the migration itself is tested and not only schema.sql
select to_regclass('public.receipts') is not null as has_receipts \gset
\if :has_receipts
grant insert, update, delete on public.receipts, public.receipt_items to authenticated;
\ir ../migrations/20261233_receipts_read_only.sql
do $$
declare
    head jsonb := jsonb_build_object('user_id', pg_temp.u(2), 'source_filename', '', 'file_hash', '', 'receipt_fingerprint', '',
        'image_path', '', 'merchant_name', '가게', 'business_number', '', 'representative', '', 'approval_number', '',
        'transaction_date', '', 'items_sum', 0, 'is_balanced', false, 'warnings', '[]'::jsonb, 'updated_at', now());
    items jsonb := '[{"line_order": 1, "name": "x", "barcode": "", "quantity": 1, "amount": 0, "confidence": 1, "raw_line": ""}]';
    r bigint;
    q text;
begin
    set local role service_role;
    r := public.save_receipt_with_items(head, items);
    perform public.update_receipt_with_items(r, '{"merchant_name": "새 이름"}', items);
    perform pg_temp.as_user(3);
    perform pg_temp.check(not exists (select 1 from public.receipts) and not exists (select 1 from public.receipt_items), 'another user reads neither');
    perform pg_temp.as_user(2);
    perform pg_temp.check((select merchant_name from public.receipts) = '새 이름' and (select count(*) from public.receipt_items) = 1,
                          'the owner still reads the receipt service_role wrote');
    foreach q in array array[
        format('insert into public.receipts (user_id) values (%L)', pg_temp.u(2)),
        'update public.receipts set merchant_name = ''x''',
        'delete from public.receipts',
        format('insert into public.receipt_items (receipt_id, name) values (%s, ''x'')', r),
        'update public.receipt_items set name = ''x''',
        'delete from public.receipt_items',
        format('select public.save_receipt_with_items(%L, %L)', head, items),
        format('select public.update_receipt_with_items(%s, ''{}'', %L)', r, items)
    ] loop
        perform pg_temp.fails(q, '42501%');
    end loop;
    reset role;
end $$;
\endif

select 'security_baseline_test: all checks passed' as result;
