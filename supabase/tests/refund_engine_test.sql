-- Step 5-2: refunds of the 학생회비 and several documents on one transaction (20261219_refund_engine.sql).
--   1. 환불 category: flagged student_refund, one per organization, cannot be hidden
--   2. students: entry_type by change request (roster readers only), 전출 status, import sweep leaves it alone
--   3. fee_policies: change request 'fee_policy' (shape checks), versions only grow, never changed or removed
--   4. set_refund_link: author's draft/rejected 환불 expense, input checks, balance limit, NULL / JSON null remove
--   5. save_draft drops the link when the row stops being a 환불 expense
--   6. submit needs a link, a document and a fitting amount; void rows are exempt
--   7. sign checks the balance again (two refunds that each fit, only one can be approved); a correction does not
--      count the refund it replaces
--   8. transaction_evidences: add / remove rules, 10 files, carry-over to a correction, Storage helpers
--   9. Visibility, direct writes, immutability, audit (no free text in the log)
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261219:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql ... \
--        -f ../migrations/20261219_refund_engine.sql -f refund_engine_test.sql
-- Same fixture as event_fees_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; 2027 pending: 6 총무;
-- dept-b 2026 open: 4, 5, 7; 8 has no membership; 9: 총무 of dept-a's closed 2025 only). Names are made up.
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

insert into public.students (org_id, student_no, name, status, cohort)
select pg_temp.org(v.slug), v.no, v.name, 'enrolled', 2024
from (values ('dept-a', '2024000001', '가나다'), ('dept-a', '2024000002', '라마바'), ('dept-b', '2024000009', '사아자'))
     v(slug, no, name);

-- helpers of this test
create function pg_temp.refund_cat() returns bigint language sql as $$ select pg_temp.cat('dept-a', 'expense', '환불') $$;
create function pg_temp.rdraft(p_amount bigint, p_replaces bigint default null) returns bigint language sql as $$
    select public.save_draft(null, pg_temp.year_id('dept-a', 2026), p_replaces, 'expense', pg_temp.refund_cat(),
        '2026-03-02', p_amount, '학생 환불')
$$;
-- A link as the screen builds it; p_calc = the calculated amount, p_note = the reason of an adjustment
create function pg_temp.lnk(p_student bigint, p_calc bigint, p_note text default null, p_extra jsonb default '{}')
returns jsonb language sql as $$
    select jsonb_build_object('student_id', p_student, 'reason', 'withdrawn', 'consumed_semesters', 2,
        'deducted_items', jsonb_build_array(jsonb_build_object('name', '과잠', 'qty', 1, 'unit_cost', 50000)),
        'applied_rate', 0.5, 'calculated_amount', p_calc,
        'applied_rule_snapshot', jsonb_build_object('rates', jsonb_build_array(1, 0.7, 0.5), 'entry_type', 'regular')
            || case when p_note is null then '{}'::jsonb else jsonb_build_object('reason', p_note) end) || p_extra
$$;
create function pg_temp.rlink(p_tx bigint, p_link jsonb) returns void language sql as
$$ select public.set_refund_link(p_tx, p_link) $$;
create function pg_temp.n_refunds(p_tx bigint) returns bigint language sql security definer as
$$ select count(*) from public.student_refunds where transaction_id = p_tx $$;
create function pg_temp.net(p_student bigint, p_exclude bigint default null) returns bigint language sql security definer as
$$ select private.student_net_paid(p_student, p_exclude) $$;
create function pg_temp.status(p_tx bigint) returns text language sql security definer as
$$ select status from public.transactions where id = p_tx $$;
create function pg_temp.epath(n int, f text) returns text language sql immutable as
$$ select pg_temp.u(n)::text || '/evidence/' || f $$;
create function pg_temp.evid(p_tx bigint, p_user int default 2, p_name text default null) returns bigint language sql as
$$ select public.add_transaction_evidence(p_tx, pg_temp.epath(p_user, coalesce(p_name, 'doc' || p_tx || '.pdf')), 'h' || p_tx, '학적변동확인서') $$;
-- Past payments are approved change requests (legacy rows), as in the product
create function pg_temp.legacy(p_student bigint, p_amount bigint) returns void language plpgsql as $$
declare r bigint;
begin
    perform pg_temp.as_user(2);
    r := pg_temp.req('dept-a', 'legacy_payments', jsonb_build_object('note', '시험', 'rows',
        jsonb_build_array(jsonb_build_object('student_id', p_student, 'amount', p_amount, 'basis', 'excel'))));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r);
    reset role;
end $$;
create function pg_temp.evs_of(p_tx bigint) returns table (id bigint) language sql security definer as
$$ select e.id from public.transaction_evidences e where e.transaction_id = p_tx $$;
-- A refund through the whole flow: draft (총무) → link → document → submit → 학회장 approves
create function pg_temp.approved_refund_as(p_author int, p_student bigint, p_amount bigint) returns bigint language plpgsql as $$
declare t bigint;
begin
    perform pg_temp.as_user(p_author);
    t := pg_temp.rdraft(p_amount);
    perform pg_temp.rlink(t, pg_temp.lnk(p_student, p_amount));
    perform pg_temp.evid(t);
    perform public.submit_transaction(t);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(t);
    return t;
end $$;
create function pg_temp.approved_refund(p_student bigint, p_amount bigint) returns bigint language plpgsql as $$
declare t bigint;
begin
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(p_amount);
    perform pg_temp.rlink(t, pg_temp.lnk(p_student, p_amount));
    perform pg_temp.evid(t);
    perform public.submit_transaction(t);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(t);
    reset role;
    return t;
end $$;

-- 1. The 환불 category
do $$
declare
    r bigint;
begin
    perform pg_temp.check((select count(*) from public.categories where student_refund) = 3
        and (select bool_and(kind = 'expense' and name = '환불') from public.categories where student_refund),
        'every organization has exactly the 환불 expense flagged');
    perform pg_temp.fails($q$update public.categories set student_refund = true where name = '식비' and org_id = pg_temp.org('dept-a')$q$,
        '%duplicate key%');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''category_hide'', jsonb_build_object(''id'', %s))', pg_temp.refund_cat()),
        '%학생 환불 항목은 숨길 수 없습니다%');
    r := pg_temp.req('dept-a', 'category_hide', jsonb_build_object('id', pg_temp.cat('dept-a', 'expense', '수수료')));
    perform pg_temp.check(r is not null, 'other categories can still be hidden');
    -- a new organization's seed
    reset role;
    insert into public.organizations (slug, name) values ('dept-new', '학과 N');
    perform private.seed_default_categories((select id from public.organizations where slug = 'dept-new'));
    perform pg_temp.check((select count(*) from public.categories c join public.organizations o on o.id = c.org_id
                           where o.slug = 'dept-new' and c.student_refund and c.name = '환불') = 1, 'the seed flags 환불');
end $$;

-- 2. entry_type, 전출
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    sb bigint := pg_temp.stu('dept-b', '2024000009');
    r bigint;
    q text := 'select pg_temp.req(''dept-a'', ''student_entry_type'', %L)';
begin
    perform pg_temp.check((select entry_type from public.students where id = s1) = 'regular', 'default entry type is regular');
    perform pg_temp.fails($q$update public.students set entry_type = 'x' where id = pg_temp.stu('dept-a', '2024000001')$q$, '%check%');
    perform pg_temp.fails($q$update public.students set status = 'dropped' where id = pg_temp.stu('dept-a', '2024000001')$q$, '%check%');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', s1, 'entry_type', 'guest')), '%입학 구분%');
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', s1, 'entry_type', 'regular')), '%지금과 같은 값%');
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', sb, 'entry_type', 'transfer')), '%이 조직의 학생%');
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', -1, 'entry_type', 'transfer')), '%이 조직의 학생%');
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', s1, 'entry_type', 'transfer', 'name', '가나다')), '%필요 없는 값%');
    r := pg_temp.req('dept-a', 'student_entry_type', jsonb_build_object('student_id', s1, 'entry_type', 'transfer'));
    perform pg_temp.check((select entry_type from public.students where id = s1) = 'regular', 'not applied before approval');
    -- roster readers only: 9 (closed 2025 officer) never sees this kind
    perform pg_temp.check(pg_temp.seen(9, 'select count(*) from public.change_requests where kind = ''student_entry_type''') = 0,
        'past officers do not read student_entry_type requests');
    perform pg_temp.check(pg_temp.seen(3, 'select count(*) from public.change_requests where kind = ''student_entry_type''') = 1,
        'current officers do');
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r);
    perform pg_temp.check((select entry_type from public.students where id = s1) = 'transfer', 'approved: changed');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, jsonb_build_object('student_id', s1, 'entry_type', 'transfer')), '%지금과 같은 값%');
    -- 전출 is a status of its own; the roster sweep leaves it alone
    perform public.update_student(s1, '가나다', 'transferred_out', (pg_temp.st(s1)).updated_at);
    perform pg_temp.check((pg_temp.st(s1)).status = 'transferred_out', 'update_student takes transferred_out');
    perform pg_temp.fails(format('select public.update_student(%s, ''가나다'', ''dropped'', %L)', s1, (pg_temp.st(s1)).updated_at), '%학적 상태%');
    perform pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2024000002', '라마바')), 4);
    perform pg_temp.check((pg_temp.st(s1)).status = 'transferred_out', 'import_roster does not turn 전출 into unknown');
    perform pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2024000002', '라마바'), pg_temp.r('2024000001', '가나다', 'transferred_out')), 4);
    perform pg_temp.check((pg_temp.st(s1)).status = 'transferred_out', 'import_roster takes transferred_out');
    perform public.update_student(s1, '가나다', 'enrolled', (pg_temp.st(s1)).updated_at);
    reset role;
end $$;

-- 3. fee_policies
create function pg_temp.policy(p_patch jsonb default '{}', p_remove text default null) returns jsonb language sql as $$
    select (jsonb_build_object(
        'regular', jsonb_build_object('rates', jsonb_build_array(1, 0.7, 0.5, 0.35, 0.2, 0.1, 0)),
        'transfer', jsonb_build_object('rates', jsonb_build_array(1, 0.7, 0.4, 0.15, 0)),
        'early_days', 14, 'rounding_unit', 1000,
        'personal_items', jsonb_build_array(jsonb_build_object('name', '과잠', 'unit_cost', 50000)))
        || p_patch) - coalesce(p_remove, '')
$$;
create function pg_temp.cur(p_year bigint) returns bigint language sql security definer as
$$ select private.current_fee_policy(pg_temp.org('dept-a'), p_year) $$;
create function pg_temp.preq(p_policy jsonb) returns bigint language sql as
$$ select pg_temp.req('dept-a', 'fee_policy', jsonb_build_object('policy', p_policy)) $$;
-- The guard of fee_policies alone: without the sibling trigger and with the referencing table in the statement, so neither
-- the other trigger nor the foreign key can be what refuses it (the subtransaction undoes the dropped trigger)
create function pg_temp.truncate_guard() returns void language plpgsql as $$
begin
    begin
        drop trigger student_refunds_no_truncate on public.student_refunds;
        truncate public.fee_policies, public.student_refunds;
        raise exception 'FAIL: truncate went through';
    exception when others then
        if sqlerrm not like 'fee_policies 기록은 수정하거나 삭제할 수 없습니다%' then
            raise exception 'FAIL: truncate raised "%"', sqlerrm;
        end if;
    end;
end $$;
do $$
declare
    q text := 'select pg_temp.preq(%L)';
    r1 bigint;
    r2 bigint;
    many jsonb;
begin
    perform pg_temp.as_user(2);
    -- shape: every message names the problem, never a value
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''fee_policy'', %L)', '{"policy": {}, "x": 1}'), '%필요 없는 값%');
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''fee_policy'', %L)', '{}'), '%세칙에는%');
    perform pg_temp.fails(format(q, pg_temp.policy('{}', 'regular')), '%세칙에는%');
    perform pg_temp.fails(format(q, pg_temp.policy('{}', 'personal_items')), '%세칙에는%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"extra": 1}')), '%세칙에는%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1, 0.5], "x": 1}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [0.5, 0.7]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1.1, 0.7]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1, -0.1]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1, 0.1234]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {"rates": [1, "0.5"]}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"transfer": {"rates": "x"}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"transfer": 5}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": {}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"transfer": {}}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"regular": []}')), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy(jsonb_build_object('regular', jsonb_build_object('rates', (select jsonb_agg(0) from generate_series(1, 22)))))), '%요율표%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"early_days": -1}')), '%신청 기한%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"early_days": 366}')), '%신청 기한%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"early_days": 1.5}')), '%신청 기한%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"early_days": "14"}')), '%신청 기한%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"rounding_unit": 0}')), '%반올림 단위%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"rounding_unit": 1000001}')), '%반올림 단위%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": "x"}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "", "unit_cost": 1}]}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy(jsonb_build_object('personal_items', jsonb_build_array(jsonb_build_object('name', repeat('가', 31), 'unit_cost', 1))))), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "a", "unit_cost": -1}]}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "a", "unit_cost": 10000001}]}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "a", "unit_cost": 1, "x": 1}]}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "a"}]}')), '%개인 물품%');
    perform pg_temp.fails(format(q, pg_temp.policy('{"personal_items": [{"name": "a", "unit_cost": 1}, {"name": "a", "unit_cost": 2}]}')), '%두 번%');
    many := (select jsonb_agg(jsonb_build_object('name', 'i' || n, 'unit_cost', 1)) from generate_series(1, 21) n);
    perform pg_temp.fails(format(q, pg_temp.policy(jsonb_build_object('personal_items', many))), '%개인 물품%');
    perform pg_temp.check(pg_temp.seen(2, 'select count(*) from public.fee_policies') = 0, 'nothing before approval');
    -- the department's rules are accepted; versions grow
    r1 := pg_temp.preq(pg_temp.policy());
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r1);
    perform pg_temp.check((select version = 1 and request_id = r1 and policy = pg_temp.policy() from public.fee_policies
                           where org_id = pg_temp.org('dept-a')), 'version 1 holds the approved policy and its request');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, pg_temp.policy()), '%지금과 같은 값%');
    r2 := pg_temp.preq(pg_temp.policy('{"early_days": 30}'));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r2);
    perform pg_temp.check((select array_agg(version order by version) = array[1, 2] from public.fee_policies
                           where org_id = pg_temp.org('dept-a')), 'a changed policy is version 2, version 1 stays');
    perform pg_temp.check(pg_temp.cur(pg_temp.year_id('dept-a', 2026))
        = (select id from public.fee_policies where version = 2), 'the newest version is in force');
    perform pg_temp.check(pg_temp.cur(pg_temp.year_id('dept-a', 2025)) is null,
        'a year before the first policy has none');
    perform pg_temp.check(pg_temp.cur(pg_temp.year_id('dept-a', 2027))
        = (select id from public.fee_policies where version = 2), 'a later year uses the latest policy up to it');
    -- never changed or removed, not even by the owner
    reset role;
    perform pg_temp.fails($q$update public.fee_policies set policy = '{}'$q$, '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.fee_policies', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.fee_policies', '%');
    perform pg_temp.truncate_guard();
    perform pg_temp.as_user(1);
    perform pg_temp.fails($q$insert into public.fee_policies (org_id, fiscal_year_id, version, policy) values (1, 1, 9, '{}')$q$, '42501:%');
    perform pg_temp.fails('update public.fee_policies set version = 9', '42501:%');
    -- members of the organization read it; others do not
    perform pg_temp.check(pg_temp.seen(3, 'select count(*) from public.fee_policies') = 2, 'members read policies');
    perform pg_temp.check(pg_temp.seen(9, 'select count(*) from public.fee_policies') = 2, 'also a past officer (not personal)');
    perform pg_temp.check(pg_temp.seen(4, 'select count(*) from public.fee_policies') = 0, 'not another organization');
    perform pg_temp.check(pg_temp.seen(8, 'select count(*) from public.fee_policies') = 0, 'not a user without membership');
    reset role;
end $$;

-- 4. set_refund_link
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    s2 bigint := pg_temp.stu('dept-a', '2024000002');
    sb bigint := pg_temp.stu('dept-b', '2024000009');
    pol bigint := pg_temp.cur(pg_temp.year_id('dept-a', 2026));
    t bigint;
    inc bigint;
    ex bigint;
    other bigint;
    q text := 'select pg_temp.rlink(%s, %L)';
    long_ text := repeat('가', 201);
begin
    perform pg_temp.legacy(s1, 100000);
    perform pg_temp.check(pg_temp.net(s1) = 100000 and pg_temp.net(s2) = 0, 'net balance = past payments');
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(50000);
    perform pg_temp.put('r', t);
    -- who and what
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000)), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(2);
    ex := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', 50000, 's');
    inc := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'income', pg_temp.cat('dept-a', 'income', '학생회비'), '2026-03-02', 50000, 's');
    perform pg_temp.fails(format(q, ex, pg_temp.lnk(s1, 50000)), '%학생 환불 항목의 지출%');
    perform pg_temp.fails(format(q, inc, pg_temp.lnk(s1, 50000)), '%학생 환불 항목의 지출%');
    -- shape
    perform pg_temp.fails(format(q, t, '[]'::jsonb), '%항목이 올바르지 않습니다%');
    perform pg_temp.fails(format(q, t, '{}'::jsonb), '%항목이 올바르지 않습니다%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"extra": 1}')), '%항목이 올바르지 않습니다%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000) - 'reason'), '%항목이 올바르지 않습니다%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"student_id": "7"}')), '%학생을 고르세요%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"reason": "fun"}')), '%환불 사유%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"consumed_semesters": 21}')), '%학기 수%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"consumed_semesters": 1.5}')), '%학기 수%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rate": 1.5}')), '%환불율%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rate": 0.1234}')), '%환불율%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"calculated_amount": -1}')), '%환불 금액%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"calculated_amount": 100000001}')), '%환불 금액%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"deducted_items": [{"name": "과잠", "qty": 0, "unit_cost": 1}]}')), '%공제 항목%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"deducted_items": [{"name": "과잠", "qty": 1, "unit_cost": 1, "x": 1}]}')), '%공제 항목%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"deducted_items": [{"name": " ", "qty": 1, "unit_cost": 1}]}')), '%공제 항목%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"deducted_items": "x"}')), '%공제 항목%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('deducted_items', (select jsonb_agg(jsonb_build_object('name', 'a', 'qty', 1, 'unit_cost', 1)) from generate_series(1, 21))))), '%공제 항목%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": {"홍길동": 1}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": {"memo": "홍길동"}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": {"nested": {"a": 1}}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": {"entry_type": "x"}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 60000, null, '{"applied_rule_snapshot": {"reason": false}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 60000, null, '{"applied_rule_snapshot": {"reason": 1}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": {"rates": [1, 2]}}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"applied_rule_snapshot": []}')), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, long_)), '%계산 기록%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('applied_rule_snapshot',
        (select jsonb_object_agg('k' || chr(96 + n), 1) from generate_series(1, 21) n)))), '%계산 기록%');
    -- a different amount than calculated needs a reason
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 60000)), '%사유를 적어 주세요%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 60000, '   ')), '%사유를 적어 주세요%');
    -- who the student is
    perform pg_temp.fails(format(q, t, pg_temp.lnk(sb, 50000)), '%이 조직의 학생%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(-5, 50000)), '%학생을 고르세요%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(999999, 50000)), '%이 조직의 학생%');
    -- policy: the one in force, or none
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('policy_id', pol + 100))), '%세칙%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('policy_id', (select min(id) from public.fee_policies)))), '%세칙%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000, null, '{"policy_id": 1.5}')), '%세칙%');
    -- balance: 100000 paid
    perform pg_temp.fails(format(q, pg_temp.rdraft(100001), pg_temp.lnk(s1, 100001)), '%순납부액%');
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s2, 50000)), '%순납부액%');
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'nothing stored by the failures');
    -- the good link, with the policy in force, then a replacement
    -- whole numbers written with a fraction of zeros are still whole numbers
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('policy_id', pol::numeric(12, 1), 'calculated_amount', 50000.0, 'consumed_semesters', 2.0)));
    perform pg_temp.check(pg_temp.n_refunds(t) = 1, 'x.0 numbers are accepted');
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000, null, jsonb_build_object('policy_id', pol)));
    perform pg_temp.check((select r.student_id = s1 and r.policy_id = pol and r.reason = 'withdrawn' and r.applied_rate = 0.5
                                  and r.calculated_amount = 50000 and r.org_id = pg_temp.org('dept-a')
                           from public.student_refunds r where r.transaction_id = t), 'link stored');
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 60000, '학과 사정으로 1만원 더'));
    perform pg_temp.check(pg_temp.n_refunds(t) = 1 and (select calculated_amount = 60000 and policy_id is null
                          from public.student_refunds where transaction_id = t), 'a new link replaces the old one');
    perform pg_temp.check(pg_temp.n_refunds(t) = 1, 'one refund per transaction');
    -- NULL and JSON null remove
    perform pg_temp.rlink(t, null);
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'NULL removes the link');
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000));
    perform public.set_refund_link(t, 'null'::jsonb);
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'JSON null removes the link');
    perform pg_temp.rlink(t, null);
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'removing nothing is fine');
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000));
    -- one student's open drafts do not reduce the balance: two drafts of 100000 both link
    other := pg_temp.rdraft(100000);
    perform pg_temp.rlink(other, pg_temp.lnk(s1, 100000));
    perform pg_temp.check(pg_temp.n_refunds(other) = 1, 'only approved refunds reduce the balance');
    perform pg_temp.rlink(other, null);
    perform public.cancel_transaction(other);
    -- frozen after submit
    perform pg_temp.evid(t);
    perform public.submit_transaction(t);
    perform pg_temp.fails(format(q, t, pg_temp.lnk(s1, 50000)), '%작성자가 제출 전%');
    perform pg_temp.fails(format(q, t, 'null'), '%작성자가 제출 전%');
    perform pg_temp.check(pg_temp.n_refunds(t) = 1, 'the link stays');
    reset role;
    perform pg_temp.fails(format('delete from public.student_refunds where transaction_id = %s', t), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails(format('update public.student_refunds set reason = ''overpayment'' where transaction_id = %s', t), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.student_refunds', '%');
    -- rejected: the author may change the link again
    perform pg_temp.as_user(1);
    perform pg_temp.reject(t, '서류 보완');
    perform pg_temp.as_user(2);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000));
    perform pg_temp.check(pg_temp.status(t) = 'rejected' and pg_temp.n_refunds(t) = 1, 'rejected rows can be relinked');
    reset role;
end $$;

-- 4b. Rows everyone can read but only the author may change: a rejected refund, a rejected 취소 요청
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    r bigint := pg_temp.get('r');
    b bigint;
    vb bigint;
    ev bigint;
begin
    perform pg_temp.check(pg_temp.status(r) = 'rejected', 'setup: a rejected refund');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', r, pg_temp.lnk(s1, 50000)), '%작성자가 제출 전%');
    perform pg_temp.fails(format('select pg_temp.rlink(%s, null)', r), '%작성자가 제출 전%');
    perform pg_temp.fails(format('select public.add_transaction_evidence(%s, %L, ''h'')', r, pg_temp.epath(3, 'x.pdf')), '%작성자가 제출 전%');
    ev := (select id from pg_temp.evs_of(r) limit 1);
    perform pg_temp.fails(format('select public.remove_transaction_evidence(%s)', ev), '%작성자가 제출 전%');
    perform pg_temp.check(pg_temp.n_refunds(r) = 1, 'nothing changed');
    -- a draft deposit's link is not paid yet
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', pg_temp.rdraft(1000), pg_temp.lnk(pg_temp.stu('dept-a', '2024000002'), 1000)), '%순납부액%');
    b := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'income', pg_temp.cat('dept-a', 'income', '학생회비'), '2026-03-02', 5000, '납부');
    perform pg_temp.links(b, jsonb_build_array(pg_temp.link('dept-a', '2024000002', 5000)));
    perform pg_temp.check(pg_temp.net(pg_temp.stu('dept-a', '2024000002')) = 0, 'an unapproved deposit link is not paid');
    perform public.submit_transaction(b);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(b);
    perform pg_temp.check(pg_temp.net(pg_temp.stu('dept-a', '2024000002')) = 5000, 'once approved it is');
    -- a rejected 취소 요청 row takes no refund link
    perform pg_temp.as_user(2);
    b := pg_temp.approved_refund_as(2, pg_temp.stu('dept-a', '2024000002'), 1000);
    perform pg_temp.as_user(2);
    vb := public.request_void(b, '잘못');
    perform pg_temp.as_user(1);
    perform pg_temp.reject(vb, '다시');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', vb, pg_temp.lnk(pg_temp.stu('dept-a', '2024000002'), 1000)), '%학생 환불 항목의 지출%');
    perform public.cancel_transaction(vb);
    reset role;
end $$;

-- 5. save_draft keeps the link only while the row is a 환불 expense
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    t bigint;
    y bigint := pg_temp.year_id('dept-a', 2026);
begin
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(30000);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 30000));
    t := public.save_draft(t, y, null, 'expense', pg_temp.refund_cat(), '2026-03-03', 31000, '고침', '', '', false);
    perform pg_temp.check(pg_temp.n_refunds(t) = 1, 'editing amount and date keeps the link');
    t := public.save_draft(t, y, null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-03', 31000, '식비로');
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'another category drops the link');
    t := pg_temp.rdraft(30000);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 30000));
    t := public.save_draft(t, y, null, 'income', pg_temp.cat('dept-a', 'income', '후원·기타'), '2026-03-03', 30000, '수입으로');
    perform pg_temp.check(pg_temp.n_refunds(t) = 0, 'income drops the link');
    reset role;
end $$;

-- 6. submit
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    t bigint;
    t2 bigint;
begin
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(40000);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', t), '%학생을 연결%');
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 40000));
    perform pg_temp.fails(format('select public.submit_transaction(%s)', t), '%증빙%');
    -- the general evidence is readable by every officer of the year, so a refund takes no file there (20261220)
    perform pg_temp.fails(format('select public.attach_evidence(%s, %L, %L, %L, null)', t, pg_temp.epath(2, 'receipt.pdf'), 'hx', ''),
                          '%추가 증빙으로만%');
    perform pg_temp.evid(t);
    perform pg_temp.check(public.submit_transaction(t) in ('approving', 'confirming'), 'submitted with a link and an extra document');
    -- more documents alone count too
    t2 := pg_temp.rdraft(40000);
    perform pg_temp.rlink(t2, pg_temp.lnk(s1, 40000));
    perform pg_temp.evid(t2);
    perform pg_temp.check(public.submit_transaction(t2) in ('approving', 'confirming'), 'submitted with an extra document only');
    perform pg_temp.as_user(2);
    perform public.cancel_transaction(t);
    perform public.cancel_transaction(t2);
    -- amount above the balance is refused at submit (the link was set when it fit; the amount changed after)
    t := pg_temp.rdraft(40000);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 40000));
    perform pg_temp.evid(t);
    -- the amount changed after the link: the difference from the calculation needs its reason, also at submit
    t := public.save_draft(t, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.refund_cat(), '2026-03-02', 100001, '늘림', '', '', false);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', t), '%사유를 적어 주세요%');
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', t, pg_temp.lnk(s1, 40000, '   ')), '%사유를 적어 주세요%');
    t := public.save_draft(t, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.refund_cat(), '2026-03-02', 40000, '줄임', '', '', false);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 50000, '조정'));
    t := public.save_draft(t, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.refund_cat(), '2026-03-02', 100001, '늘림', '', '', false);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', t), '%순납부액%');
    perform public.cancel_transaction(t);
    -- a link on a row that is not a 환불 expense cannot sneak through (only by direct insert as owner)
    reset role;
    perform pg_temp.as_user(2);
    t := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', 1000, 's');
    reset role;
    insert into public.student_refunds (org_id, fiscal_year_id, student_id, transaction_id, reason, applied_rate, calculated_amount, applied_rule_snapshot)
    select org_id, fiscal_year_id, s1, id, 'withdrawn', 0.5, 1000, '{}' from public.transactions where id = t;
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', t), '%학생 환불 항목의 지출%');
    reset role;
    delete from public.student_refunds where transaction_id = t;
end $$;

-- 7. sign: the balance is looked at again; corrections; void rows
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    a bigint;
    b bigint;
    c bigint;
    rev bigint;
    v bigint;
begin
    -- balance 100000: A and B (70000 each) both fit when submitted, only one can be approved
    perform pg_temp.as_user(2);
    a := pg_temp.rdraft(70000);
    perform pg_temp.rlink(a, pg_temp.lnk(s1, 70000));
    perform pg_temp.evid(a);
    b := pg_temp.rdraft(70000);
    perform pg_temp.rlink(b, pg_temp.lnk(s1, 70000));
    perform pg_temp.evid(b);
    perform public.submit_transaction(a);
    perform public.submit_transaction(b);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(a) = 'approved', 'A approved');
    perform pg_temp.fails(format('select pg_temp.sign(%s)', b), '%순납부액%');
    perform pg_temp.check(pg_temp.status(b) = 'approving', 'B stays waiting');
    perform pg_temp.check(pg_temp.net(s1) = 30000, 'net balance after A = 30000');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', pg_temp.rdraft(30001), pg_temp.lnk(s1, 30001)), '%순납부액%');
    -- B is rejected, lowered, approved
    perform pg_temp.as_user(1);
    perform pg_temp.reject(b, '금액 확인');
    perform pg_temp.as_user(2);
    b := public.save_draft(b, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.refund_cat(), '2026-03-02', 30000, '줄임', '', '', false);
    perform pg_temp.rlink(b, pg_temp.lnk(s1, 30000));
    perform public.submit_transaction(b);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(b) = 'approved', 'B approved at 30000');
    perform pg_temp.check(pg_temp.net(s1) = 0, 'net balance 0');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', pg_temp.rdraft(1), pg_temp.lnk(s1, 1)), '%순납부액%');
    -- a correction of A does not count A itself: 70000 fits, 70001 does not
    c := pg_temp.rdraft(70001, a);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', c, pg_temp.lnk(s1, 70001)), '%순납부액%');
    perform public.cancel_transaction(c);
    rev := pg_temp.rdraft(70000, a);
    perform pg_temp.rlink(rev, pg_temp.lnk(s1, 70000));
    perform pg_temp.check(pg_temp.n_refunds(rev) = 1, 'a correction counts without the refund it replaces');
    perform pg_temp.evid(rev, 2, 'rev.pdf');
    perform public.submit_transaction(rev);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(rev) = 'approved', 'the correction is approved');
    perform pg_temp.check(pg_temp.status(a) = 'replaced' and pg_temp.net(s1) = 0, 'A replaced, net still 0');
    -- the correction itself, as the replaced original, is excluded the same way at submit and sign
    perform pg_temp.as_user(2);
    c := pg_temp.rdraft(70001, rev);
    perform pg_temp.fails(format('select pg_temp.rlink(%s, %L)', c, pg_temp.lnk(s1, 70001)), '%순납부액%');
    perform public.cancel_transaction(c);
    -- a void row (취소 요청) has no link and is not asked for one
    v := public.request_void(rev, '잘못 환불');
    perform pg_temp.check(pg_temp.n_refunds(v) = 0 and pg_temp.status(v) in ('approving', 'confirming', 'approved'), 'void request needs no link');
    perform pg_temp.as_user(1);
    if pg_temp.status(v) <> 'approved' then perform pg_temp.sign(v); end if;
    perform pg_temp.check(pg_temp.status(v) = 'approved' and pg_temp.status(rev) = 'voided', 'void approved');
    perform pg_temp.check(pg_temp.net(s1) = 70000, 'the voided refund counts no more (only B, 30000, is refunded)');
    perform pg_temp.put('s1_refund_b', b);
    reset role;
end $$;

-- 7b. Only the final approval is refused for lack of balance; a confirmation step before it passes
do $$
declare
    s2 bigint := pg_temp.stu('dept-a', '2024000002');
    a bigint;
    c bigint;
begin
    perform pg_temp.check(pg_temp.net(s2) = 4000, 'setup: 4,000 left');
    perform pg_temp.as_user(3);
    c := pg_temp.rdraft(3000);
    perform pg_temp.rlink(c, pg_temp.lnk(s2, 3000));
    perform pg_temp.evid(c, 3);
    perform pg_temp.check(public.submit_transaction(c) = 'confirming', 'a 부학회장 row waits for 총무 first');
    a := pg_temp.approved_refund_as(2, s2, 3000);
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sign(c) = 'approving', 'the confirmation step does not look at the balance');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', c), '%순납부액%');
    perform pg_temp.check(pg_temp.status(a) = 'approved' and pg_temp.status(c) = 'approving', 'only the first refund was approved');
    reset role;
end $$;

-- 7c. A refund that was waiting for approval before this migration has no student: it cannot be approved
do $$
declare
    s2 bigint := pg_temp.stu('dept-a', '2024000002');
    t bigint;
begin
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(500);
    perform pg_temp.rlink(t, pg_temp.lnk(s2, 500));
    perform pg_temp.evid(t);
    perform public.submit_transaction(t);
    reset role;
    alter table public.student_refunds disable trigger student_refunds_guard;
    delete from public.student_refunds where transaction_id = t;
    alter table public.student_refunds enable trigger student_refunds_guard;
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.sign(%s)', t), '%학생이 연결되지 않은 환불%');
    perform pg_temp.check(pg_temp.status(t) = 'approving', 'it stays waiting');
    perform pg_temp.reject(t, '학생 연결');
    perform pg_temp.as_user(2);
    perform pg_temp.rlink(t, pg_temp.lnk(s2, 500));
    perform public.submit_transaction(t);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(t) = 'approved', 'rejected, linked and resubmitted, it is approved');
    reset role;
end $$;

-- 8. transaction_evidences
create function pg_temp.canread(p_name text) returns text language sql as
$$ select case when private.can_read_evidence(p_name) then 'y' else 'n' end $$;
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    t bigint;
    e1 bigint;
    b bigint := pg_temp.get('s1_refund_b');
    rev bigint;
    q text := 'select public.add_transaction_evidence(%s, %L, ''h'', %L)';
    i int;
begin
    perform pg_temp.as_user(2);
    t := pg_temp.rdraft(1000);
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format(q, t, pg_temp.epath(3, 'a.pdf'), ''), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, t, '', ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, 'a.pdf', ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, pg_temp.epath(1, 'a.pdf'), ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, pg_temp.u(2)::text || '/a.jpg', ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, pg_temp.u(2)::text || '/evidence/', ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, pg_temp.u(2)::text || '/evidence/../' || pg_temp.u(1)::text || '/x.pdf', ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, t, pg_temp.epath(2, 'a.pdf'), repeat('가', 51)), '%50자%');
    perform pg_temp.fails(format('select public.add_transaction_evidence(%s, %L, '''', ''x'')', t, pg_temp.epath(2, 'a.pdf')), '%해시%');
    perform pg_temp.fails(format('select public.add_transaction_evidence(%s, %L, %L, ''x'')', t, pg_temp.epath(2, 'a.pdf'), repeat('h', 129)), '%해시%');
    e1 := public.add_transaction_evidence(t, pg_temp.epath(2, 'a.pdf'), '  h1 ', '  통장사본  ');
    perform pg_temp.check((select label = '통장사본' and file_hash = 'h1' and org_id = pg_temp.org('dept-a') from public.transaction_evidences where id = e1),
        'stored trimmed');
    perform pg_temp.fails(format(q, t, pg_temp.epath(2, 'a.pdf'), ''), '%이미 붙인%');
    -- the same file may be on two different transactions (unique per transaction)
    -- max 10
    for i in 2..10 loop
        perform public.add_transaction_evidence(t, pg_temp.epath(2, 'f' || i || '.pdf'), 'h' || i);
    end loop;
    perform pg_temp.fails(format(q, t, pg_temp.epath(2, 'f11.pdf'), ''), '%10개%');
    -- remove
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.remove_transaction_evidence(%s)', e1), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(2);
    perform public.remove_transaction_evidence(e1);
    perform pg_temp.fails(format('select public.remove_transaction_evidence(%s)', e1), '%증빙을 찾을 수 없습니다%');
    perform public.add_transaction_evidence(t, pg_temp.epath(2, 'f11.pdf'), 'h11');
    reset role;
    -- storage helpers: the author reads own draft documents; others only after submit and only roster readers
    perform pg_temp.check(pg_temp.seen(2, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 1, 'author reads own draft document');
    perform pg_temp.check(pg_temp.seen(1, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 0, 'not others while unsubmitted');
    perform pg_temp.check(pg_temp.seen(2, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'nope.pdf'))) = 0, 'unknown paths unreadable');
    perform pg_temp.check(private.is_attached_evidence(pg_temp.epath(2, 'f11.pdf')) and not private.is_attached_evidence(pg_temp.epath(2, 'nope.pdf')),
        'attached documents are protected from overwrite and delete');
    perform pg_temp.as_user(2);
    perform pg_temp.rlink(t, pg_temp.lnk(s1, 1000));
    perform public.submit_transaction(t);
    perform pg_temp.fails(format(q, t, pg_temp.epath(2, 'late.pdf'), ''), '%작성자가 제출 전%');
    perform pg_temp.fails(format('select public.remove_transaction_evidence(%s)',
        (select id from public.transaction_evidences where path = pg_temp.epath(2, 'f11.pdf'))), '%작성자가 제출 전%');
    reset role;
    perform pg_temp.check(pg_temp.seen(1, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 1, 'roster reader reads after submit');
    perform pg_temp.check(pg_temp.seen(9, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 0, 'past officer does not (not on the roster list)');
    perform pg_temp.check(pg_temp.seen(4, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 0, 'other organization does not');
    perform pg_temp.check(pg_temp.seen(8, format('select (pg_temp.canread(%L) = ''y'')::int', pg_temp.epath(2, 'f11.pdf'))) = 0, 'no membership does not');
    perform pg_temp.as_user(2);
    perform public.cancel_transaction(t);
    -- carry-over to a correction: files already on the original may be attached again, others of other folders not
    reset role;
    insert into public.transaction_evidences (org_id, transaction_id, path, file_hash)
    values (pg_temp.org('dept-a'), b, pg_temp.epath(1, 'from-officer.pdf'), 'hh');
    perform pg_temp.as_user(2);
    rev := pg_temp.rdraft(30000, b);
    reset role;
    insert into public.transaction_evidences (org_id, transaction_id, path, file_hash)
    values (pg_temp.org('dept-a'), (select min(id) from public.transactions where status = 'approved' and id <> b), pg_temp.epath(1, 'elsewhere.pdf'), 'hh');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, rev, pg_temp.epath(1, 'other.pdf'), ''), '%내가 올린 증빙%');
    perform pg_temp.fails(format(q, rev, pg_temp.epath(1, 'elsewhere.pdf'), ''), '%내가 올린 증빙%');
    perform public.add_transaction_evidence(rev, pg_temp.epath(1, 'from-officer.pdf'), 'hh', '이어받음');
    perform pg_temp.check((select count(*) from public.transaction_evidences where transaction_id = rev) = 1, 'carried over');
    perform public.cancel_transaction(rev);
    reset role;
end $$;

-- 9. Visibility, direct writes, immutability, audit
do $$
declare
    s1 bigint := pg_temp.stu('dept-a', '2024000001');
    b bigint := pg_temp.get('s1_refund_b');
    d bigint;
    d2 bigint;
    refunds text := 'select count(*) from public.student_refunds';
    evs text := 'select count(*) from public.transaction_evidences';
    logs text := 'select count(*) from public.audit_log where table_name = %L';
begin
    perform pg_temp.as_user(2);
    d := pg_temp.rdraft(1000);
    perform pg_temp.rlink(d, pg_temp.lnk(s1, 1000));
    perform pg_temp.evid(d);
    d2 := pg_temp.rdraft(500);
    reset role;
    -- roster readers read approved refunds; unsubmitted drafts stay with their author
    perform pg_temp.check(pg_temp.seen(1, refunds || format(' where transaction_id = %s', b)) = 1, 'roster reader reads an approved refund');
    perform pg_temp.check(pg_temp.seen(1, refunds || format(' where transaction_id = %s', d)) = 0, 'not an unsubmitted draft of another');
    perform pg_temp.check(pg_temp.seen(2, refunds || format(' where transaction_id = %s', d)) = 1, 'the author reads it');
    perform pg_temp.check(pg_temp.seen(1, evs || format(' where transaction_id = %s', d)) = 0 and pg_temp.seen(2, evs || format(' where transaction_id = %s', d)) = 1,
        'the same for documents');
    perform pg_temp.check(pg_temp.seen(1, evs || format(' where transaction_id = %s', b)) > 0, 'documents of an approved refund are read by roster readers');
    perform pg_temp.check(pg_temp.seen(9, refunds) = 0 and pg_temp.seen(9, evs) = 0, 'a past officer reads neither');
    perform pg_temp.check(pg_temp.seen(4, refunds) = 0 and pg_temp.seen(4, evs) = 0 and pg_temp.seen(8, refunds) = 0, 'nor another organization or a stranger');
    -- direct writes from the browser
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('insert into public.student_refunds (org_id, fiscal_year_id, student_id, transaction_id, reason, applied_rate, calculated_amount, applied_rule_snapshot) values (1, 1, %s, %s, ''withdrawn'', 1, 1, ''{}'')', s1, d), '42501:%');
    perform pg_temp.fails('update public.student_refunds set calculated_amount = 1', '42501:%');
    perform pg_temp.fails('delete from public.student_refunds', '42501:%');
    perform pg_temp.fails('insert into public.transaction_evidences (org_id, transaction_id, path, file_hash) values (1, 1, ''x'', ''x'')', '42501:%');
    perform pg_temp.fails('delete from public.transaction_evidences', '42501:%');
    reset role;
    -- immutability: documents and links of a submitted transaction stay, even for the owner of the table
    perform pg_temp.fails(format('delete from public.transaction_evidences where transaction_id = %s', b), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails(format('update public.transaction_evidences set label = ''x'' where transaction_id = %s', d), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.transaction_evidences', '%');
    perform pg_temp.fails($q$insert into public.student_refunds (org_id, fiscal_year_id, student_id, transaction_id, reason, applied_rate, calculated_amount, applied_rule_snapshot)
        select org_id, fiscal_year_id, student_id, transaction_id, 'withdrawn', 1, 1, '{}' from public.student_refunds limit 1$q$, '%duplicate key%');
    perform pg_temp.fails(format('insert into public.student_refunds (org_id, fiscal_year_id, student_id, transaction_id, reason, applied_rate, calculated_amount, applied_rule_snapshot) values (%s, 1, %s, %s, ''withdrawn'', 1, 1, ''{}'')',
        pg_temp.org('dept-b'), s1, d2), '%foreign key%');
    perform pg_temp.fails(format('insert into public.student_refunds (org_id, fiscal_year_id, student_id, transaction_id, reason, applied_rate, calculated_amount, applied_rule_snapshot) values (%s, %s, %s, %s, ''x'', 1, 1, ''{}'')',
        pg_temp.org('dept-a'), pg_temp.year_id('dept-a', 2026), s1, d + 1000), '%check%');
    -- audit: no free text or labels in the log
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'student_refunds') > 0, 'refund links are logged');
    perform pg_temp.check(not exists (select 1 from public.audit_log where table_name = 'student_refunds'
        and (coalesce(new_row, old_row) #> '{applied_rule_snapshot,reason}') is not null), 'the adjustment reason is not logged');
    perform pg_temp.check(not exists (select 1 from public.audit_log where coalesce(new_row, old_row)::text like '%학과 사정%'), 'its text is nowhere in the log');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'student_refunds' and op = 'DELETE')
        and exists (select 1 from public.audit_log where table_name = 'student_refunds' and op = 'INSERT'), 'inserts and removals are logged');
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'transaction_evidences') > 0
        and not exists (select 1 from public.audit_log where table_name = 'transaction_evidences' and coalesce(new_row, old_row) ? 'label')
        and not exists (select 1 from public.audit_log where coalesce(new_row, old_row)::text like '%통장사본%'), 'document labels are not logged');
    perform pg_temp.check((select count(*) from public.audit_log where table_name = 'fee_policies') = 2, 'policies are logged');
    -- who reads the log
    perform pg_temp.check(pg_temp.seen(1, format(logs, 'student_refunds')) > 0 and pg_temp.seen(1, format(logs, 'transaction_evidences')) > 0
        and pg_temp.seen(3, format(logs, 'fee_policies')) = 2, 'officers read the history of what they may read');
    perform pg_temp.check(pg_temp.seen(9, format(logs, 'student_refunds')) = 0 and pg_temp.seen(9, format(logs, 'transaction_evidences')) = 0,
        'a past officer reads neither');
    perform pg_temp.check(pg_temp.seen(4, format(logs, 'student_refunds')) = 0 and pg_temp.seen(4, format(logs, 'fee_policies')) = 0, 'nor another organization');
    perform pg_temp.check(pg_temp.seen(1, format(logs, 'student_refunds') || format(' and (coalesce(new_row, old_row)->>''transaction_id'')::bigint = %s', d)) = 0
        and pg_temp.seen(2, format(logs, 'student_refunds') || format(' and (coalesce(new_row, old_row)->>''transaction_id'')::bigint = %s', d)) > 0,
        'an unsubmitted draft''s link history stays with its author');
    -- no execution for anon or without a session
    perform pg_temp.check(not has_function_privilege('anon', 'public.set_refund_link(bigint, jsonb)', 'execute')
        and not has_function_privilege('anon', 'public.add_transaction_evidence(bigint, text, text, text)', 'execute')
        and not has_function_privilege('anon', 'public.remove_transaction_evidence(bigint)', 'execute')
        and has_function_privilege('authenticated', 'public.set_refund_link(bigint, jsonb)', 'execute'), 'RPC grants');
    perform pg_temp.check(not has_function_privilege('authenticated', 'private.student_net_paid(bigint, bigint)', 'execute')
        and not has_function_privilege('authenticated', 'private.check_refund_balance(public.transactions, bigint)', 'execute')
        and not has_function_privilege('authenticated', 'private.check_fee_policy(jsonb)', 'execute'), 'helpers are not callable by users');
end $$;

-- 10. Once 2026 is closed, its officers still read the ledger but no longer the roster side: refunds, documents,
--     their history and student requests go to 2027's open officers only
do $$
declare
    b bigint := pg_temp.get('s1_refund_b');
    doc text;
begin
    doc := pg_temp.epath(2, 'doc' || b || '.pdf');
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    update public.fiscal_years set status = 'open' where id = pg_temp.year_id('dept-a', 2027);
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.transactions') > 0, 'the closed ledger stays readable');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.student_refunds') = 0, 'closed-year officer: no refunds');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.transaction_evidences') = 0, 'no documents');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.audit_log where table_name in (''student_refunds'', ''transaction_evidences'')') = 0,
        'no history of them');
    perform pg_temp.check(pg_temp.seen(1, format('select (pg_temp.canread(%L) = ''y'')::int', doc)) = 0, 'no Storage access to extra documents');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.change_requests where kind = ''student_entry_type''') = 0
        and pg_temp.seen(1, 'select count(*) from public.change_requests where kind = ''fee_policy''') > 0, 'student requests hidden, policy requests not');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.fee_policies') = 2, 'policies are not personal');
    perform pg_temp.check(pg_temp.seen(6, 'select count(*) from public.student_refunds') > 0
        and pg_temp.seen(6, 'select count(*) from public.transaction_evidences') > 0
        and pg_temp.seen(6, 'select count(*) from public.audit_log where table_name = ''student_refunds''') > 0
        and pg_temp.seen(6, format('select (pg_temp.canread(%L) = ''y'')::int', doc)) = 1
        and pg_temp.seen(6, 'select count(*) from public.change_requests where kind = ''student_entry_type''') > 0, '2027 officers read all of it');
end $$;

-- 9. A refund never holds a general evidence (20261220): it is readable by every officer of the year
do $$
declare
    y bigint := pg_temp.year_id('dept-a', 2026);
    t bigint;
begin
    reset role;
    -- section 8 left 2026 closed and 2027 open: put the year back
    update public.fiscal_years set status = 'pending' where id = pg_temp.year_id('dept-a', 2027);
    update public.fiscal_years set status = 'open', closed_at = null where id = y;
    perform pg_temp.as_user(2);
    t := public.save_draft(null, y, null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'), '2026-03-02', 1000, '식비');
    perform public.attach_evidence(t, pg_temp.epath(2, 'general.pdf'), 'hg', 'fg', 1000);
    reset role;
    perform pg_temp.check((select evidence_path from public.transactions where id = t) <> '', 'setup: an ordinary expense keeps its evidence');
    -- the same row changed into a refund (an API client skipping the screen's clean-up) loses the file
    perform pg_temp.as_user(2);
    t := public.save_draft(t, y, null, 'expense', pg_temp.refund_cat(), '2026-03-02', 1000, '환불로');
    reset role;
    perform pg_temp.check((select evidence_path = '' and evidence_hash = '' and evidence_fingerprint = '' and evidence_total is null
                                  and not duplicate_suspect from public.transactions where id = t),
                          'a draft changed into a refund holds no general evidence');
    -- clearing (an empty path) stays possible on a refund, and attaching a file to it is refused
    perform pg_temp.as_user(2);
    perform public.attach_evidence(t, '', '', '', null);
    perform pg_temp.fails(format('select public.attach_evidence(%s, %L, %L, %L, null)', t, pg_temp.epath(2, 'again.pdf'), 'h2', ''), '%추가 증빙으로만%');
    reset role;
end $$;

select 'refund_engine_test: all checks passed' as result;
