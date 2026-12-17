-- Step 5-1: event participation fees (20261218_event_fees.sql).
--   1. event_fee change request: amounts per fee kind (0 = 면제), input checks, checked again on approval
--   2. add_event_participants: open-year officers, roster students or a name, repeats skipped, line-numbered errors
--   3. Visibility: participants and links follow the roster; fees are for members; direct writes refused
--   4. set_event_payments: author's draft/rejected 참가비 deposit split among participants of that event; save_draft
--      and submit keep every link and the sum valid; frozen after submit
--   5. Paid = link amounts of approved entries; a void row takes none
--   6. remove_event_participant: refused while a live transaction is linked
--   7. Audit: participant names never logged, history follows roster visibility
--   8. 행사 참가비 cannot be hidden, one per organization; rows protected from every role
--   9. Participants and links follow the roster once the year closes
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261218:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql ... \
--        -f ../migrations/20261218_event_fees.sql -f event_fees_test.sql
-- Same fixture as students_fees_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; 2027 pending: 6 총무;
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
create function pg_temp.save(p_id bigint, p_kind text, p_cat bigint, p_amount bigint) returns bigint language sql as $$
    select public.save_draft(p_id, pg_temp.year_id('dept-a', 2026), null, p_kind, p_cat, '2026-03-02', p_amount, '적요')
$$;

insert into public.events (org_id, fiscal_year_id, name)
select pg_temp.org(v.slug), pg_temp.year_id(v.slug, v.yr), v.name
from (values ('dept-a', 2026, 'MT'), ('dept-a', 2026, '체육대회'), ('dept-a', 2026, '숨긴행사'),
             ('dept-a', 2027, '내년행사'), ('dept-b', 2026, 'MT')) v(slug, yr, name);
update public.events set hidden = true where name = '숨긴행사';
insert into public.students (org_id, student_no, name, status, cohort)
select pg_temp.org(v.slug), v.no, v.name, 'enrolled', 2024
from (values ('dept-a', '2024000001', '가나다'), ('dept-a', '2024000002', '라마바'), ('dept-b', '2024000009', '사아자'))
     v(slug, no, name);

create function pg_temp.ev(p_slug text, p_name text, p_year int default 2026) returns bigint language sql security definer as
$$ select e.id from public.events e where e.fiscal_year_id = pg_temp.year_id(p_slug, p_year) and e.name = p_name $$;
create function pg_temp.fee(p_event bigint, p_kind text, p_amount text) returns bigint language sql as
$$ select pg_temp.req('dept-a', 'event_fee', jsonb_build_object('event_id', p_event, 'kind', p_kind, 'amount', p_amount::jsonb)) $$;
create function pg_temp.fee_of(p_event bigint, p_kind text) returns bigint language sql security definer as
$$ select amount from public.event_fees where event_id = p_event and participant_kind = p_kind $$;
create function pg_temp.stu_row(p_slug text, p_no text) returns jsonb language sql as
$$ select jsonb_build_object('kind', 'student', 'student_id', pg_temp.stu(p_slug, p_no)) $$;
create function pg_temp.named(p_kind text, p_name text) returns jsonb language sql as
$$ select jsonb_build_object('kind', p_kind, 'name', p_name) $$;
create function pg_temp.part(p_event bigint, p_name text) returns bigint language sql security definer as $$
    select p.id from public.event_participants p left join public.students s on s.id = p.student_id
    where p.event_id = p_event and coalesce(p.name, s.name) = p_name
$$;
create function pg_temp.n_parts(p_event bigint) returns bigint language sql security definer as
$$ select count(*) from public.event_participants where event_id = p_event $$;
create function pg_temp.fee_draft(p_event bigint, p_amount bigint default 15000) returns bigint language sql as $$
    select public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'income', pg_temp.cat('dept-a', 'income', '행사 참가비'),
        '2026-03-02', p_amount, '행사 참가비 (1명)', '', '', false, p_event)
$$;
create function pg_temp.resave(p_id bigint, p_category text, p_event bigint, p_amount bigint default 15000)
returns bigint language sql as $$
    select public.save_draft(p_id, pg_temp.year_id('dept-a', 2026), null, 'income', pg_temp.cat('dept-a', 'income', p_category),
        '2026-03-02', p_amount, '적요', '', '', false, p_event)
$$;
-- The whole split of a transaction: 'participant:amount,…' ('' = none)
create function pg_temp.linked(p_tx bigint) returns text language sql security definer as $$
    select coalesce(string_agg(participant_id || ':' || amount, ',' order by participant_id), '')
    from public.event_payments where transaction_id = p_tx
$$;
create function pg_temp.pl(p_participant bigint, p_amount bigint) returns jsonb language sql as
$$ select jsonb_build_object('participant_id', p_participant, 'amount', p_amount) $$;
create function pg_temp.split(p_tx bigint, variadic p_links jsonb[]) returns void language sql as
$$ select public.set_event_payments(p_tx, to_jsonb(p_links)) $$;

-- 1. event_fee requests
do $$
declare
    mt bigint := pg_temp.ev('dept-a', 'MT');
    r bigint;
begin
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '-1')$q$, mt), '%0원 이상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '100000001')$q$, mt), '%0원 이상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '1.5')$q$, mt), '%0원 이상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', 'null')$q$, mt), '%0원 이상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'guest', '1000')$q$, mt), '%참가 대상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student', '1000')$q$, mt), '%참가 대상%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '1000')$q$, pg_temp.ev('dept-a', '숨긴행사')), '%행사를 고르세요%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '1000')$q$, pg_temp.ev('dept-a', '내년행사', 2027)), '%행사를 고르세요%');
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '1000')$q$, pg_temp.ev('dept-b', 'MT')), '%행사를 고르세요%');
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'event_fee', '{"event_id": %s, "kind": "student_paid", "amount": 1, "name": "x"}')$q$, mt),
                          '%필요 없는 값%');
    r := pg_temp.fee(mt, 'student_paid', '15000');
    perform pg_temp.put('fee_student', r);
    perform pg_temp.put('fee_external', pg_temp.fee(mt, 'external', '20000'));
    perform pg_temp.put('fee_faculty', pg_temp.fee(mt, 'faculty', '0'));
    perform pg_temp.put('fee_unpaid', pg_temp.fee(mt, 'student_unpaid', '18000'));
    perform pg_temp.check(pg_temp.fee_of(mt, 'student_paid') is null, 'a requested fee is not applied before approval');
    perform pg_temp.as_user(2);
    perform pg_temp.rsign(pg_temp.get('fee_student'));
    perform pg_temp.rsign(pg_temp.get('fee_external'));
    perform pg_temp.rsign(pg_temp.get('fee_faculty'));
    perform pg_temp.rsign(pg_temp.get('fee_unpaid'));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(pg_temp.get('fee_student'));
    perform pg_temp.rsign(pg_temp.get('fee_external'));
    perform pg_temp.rsign(pg_temp.get('fee_faculty'));
    perform pg_temp.rsign(pg_temp.get('fee_unpaid'));
    perform pg_temp.check(pg_temp.fee_of(mt, 'student_unpaid') = 18000 and pg_temp.fee_of(mt, 'student_paid') = 15000 and pg_temp.fee_of(mt, 'external') = 20000
                          and pg_temp.fee_of(mt, 'faculty') = 0, 'approved fees are stored, 0 included');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format($q$select pg_temp.fee(%s, 'student_paid', '15000')$q$, mt), '%같은 값%');
    perform pg_temp.put('fee_again', pg_temp.fee(mt, 'student_paid', '17000'));
    perform pg_temp.as_user(2);
    perform pg_temp.rsign(pg_temp.get('fee_again'));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(pg_temp.get('fee_again'));
    perform pg_temp.check(pg_temp.fee_of(mt, 'student_paid') = 17000, 'a later request replaces the fee');

    -- Checked again on approval: the event was hidden meanwhile
    perform pg_temp.as_user(3);
    perform pg_temp.put('fee_late', pg_temp.fee(pg_temp.ev('dept-a', '체육대회'), 'student_paid', '5000'));
    perform pg_temp.as_user(2);
    perform pg_temp.rsign(pg_temp.get('fee_late'));
    reset role;
    update public.events set hidden = true where id = pg_temp.ev('dept-a', '체육대회');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format($q$select pg_temp.rsign(%s)$q$, pg_temp.get('fee_late')), '%행사를 고르세요%');
    reset role;
    update public.events set hidden = false where id = pg_temp.ev('dept-a', '체육대회');
end $$;

-- 2. add_event_participants
do $$
declare
    mt bigint := pg_temp.ev('dept-a', 'MT');
    q text := 'select public.add_event_participants(%s, %L)';
    rows jsonb;
    n int;
begin
    perform pg_temp.as_user(2);
    rows := jsonb_build_array(pg_temp.stu_row('dept-a', '2024000001'), pg_temp.named('faculty', ' 김교수 '),
                              pg_temp.named('external', '외부인'));
    n := public.add_event_participants(mt, rows);
    perform pg_temp.check(n = 3, 'three added: ' || n);
    perform pg_temp.check(pg_temp.part(mt, '김교수') is not null, 'the name is trimmed');
    n := public.add_event_participants(mt, rows || jsonb_build_array(pg_temp.stu_row('dept-a', '2024000002')));
    perform pg_temp.check(n = 1 and pg_temp.n_parts(mt) = 4, 'someone already registered is skipped: ' || n);
    perform pg_temp.fails(format(q, mt, '[]'), '%1~500명%');
    perform pg_temp.fails(format(q, mt, '{}'), '%1~500명%');
    perform pg_temp.fails(format(q, mt, (select jsonb_agg(pg_temp.named('external', 'x' || g)) from generate_series(1, 501) g)), '%1~500명%');
    perform pg_temp.fails(format(q, mt, jsonb_build_array(pg_temp.named('faculty', '박교수'), pg_temp.named('faculty', '  '))), '%2번째 줄%');
    perform pg_temp.fails(format(q, mt, jsonb_build_array(pg_temp.named('external', repeat('a', 51)))), '%1번째 줄%');
    perform pg_temp.fails(format(q, mt, jsonb_build_array(pg_temp.named('guest', '박'))), '%1번째 줄%');
    perform pg_temp.fails(format(q, mt, '[{"kind": "student"}]'), '%1번째 줄%');
    perform pg_temp.fails(format(q, mt, jsonb_build_array(pg_temp.stu_row('dept-b', '2024000009'))), '%1번째 줄%');
    perform pg_temp.fails(format(q, mt, '[{"kind": "faculty", "name": 3}]'), '%1번째 줄%');
    perform pg_temp.check(pg_temp.n_parts(mt) = 4, 'a refused list adds nothing');
    perform pg_temp.fails(format(q, pg_temp.ev('dept-a', '숨긴행사'), rows), '%숨긴 행사%');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format(q, mt, rows), '%권한이 없습니다%');
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format(q, mt, rows), '%권한이 없습니다%');
    perform pg_temp.as_user(9);
    perform pg_temp.fails(format(q, mt, rows), '%권한이 없습니다%');
    perform pg_temp.as_user(8);
    perform pg_temp.fails(format(q, mt, rows), '%권한이 없습니다%');
end $$;

-- 3. Visibility and direct writes
do $$
declare
    p text := 'select count(*) from public.event_participants';
    f text := 'select count(*) from public.event_fees';
begin
    perform pg_temp.check(pg_temp.seen(1, p) = 4 and pg_temp.seen(3, p) = 4 and pg_temp.seen(6, p) = 4,
                          'officers of the open and pending year read participants');
    perform pg_temp.check(pg_temp.seen(9, p) = 0, 'a past officer does not');
    perform pg_temp.check(pg_temp.seen(4, p) = 0 and pg_temp.seen(8, p) = 0, 'nor another organization or an outsider');
    perform pg_temp.check(pg_temp.seen(9, f) = 4 and pg_temp.seen(4, f) = 0, 'fees are for members of the organization');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('insert into public.event_participants (org_id, fiscal_year_id, event_id, kind, name) values (1, 1, 1, ''faculty'', ''x'')', '42501%');
    perform pg_temp.fails('delete from public.event_participants', '42501%');
    perform pg_temp.fails('update public.event_fees set amount = 1', '42501%');
    perform pg_temp.fails('insert into public.event_payments (org_id, participant_id, transaction_id, amount) values (1, 1, 1, 1)', '42501%');
    perform pg_temp.fails('delete from public.event_payments', '42501%');
end $$;

-- 4. set_event_payments
do $$
declare
    mt bigint := pg_temp.ev('dept-a', 'MT');
    sports bigint := pg_temp.ev('dept-a', '체육대회');
    s1 bigint;
    s2 bigint;
    prof bigint;
    other bigint;
    t bigint;
    u bigint;
    both_ text;
    q text := 'select public.set_event_payments(%s, %L)';
    one jsonb;
    links text := 'select count(*) from public.event_payments';
    logs text := 'select count(*) from public.audit_log where table_name = ''event_payments'' and new_row->>''transaction_id'' = ''%s''';
begin
    perform pg_temp.as_user(2);
    perform public.add_event_participants(sports, jsonb_build_array(pg_temp.stu_row('dept-a', '2024000001')));
    other := pg_temp.part(sports, '가나다');
    perform pg_temp.put('other', other);
    s1 := pg_temp.part(mt, '가나다');
    s2 := pg_temp.part(mt, '라마바');
    prof := pg_temp.part(mt, '김교수');
    one := jsonb_build_array(pg_temp.pl(s1, 15000));
    both_ := s1 || ':15000,' || s2 || ':15000';
    perform pg_temp.as_user(3);
    t := pg_temp.fee_draft(mt, 30000);
    perform pg_temp.put('t', t);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, t, one), '%거래를 찾을 수 없습니다%'); -- another officer's unsubmitted draft
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(other, 1000))), '%행사에 등록된 참가자%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(999999, 1000))), '%등록된 참가자%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(s1, 1000), pg_temp.pl(other, 1000))), '%등록된 참가자%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(s1, 1000), pg_temp.pl(s1, 1000))), '%두 번%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(s1, 0))), '%참가자별 금액%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(s1, -1))), '%참가자별 금액%');
    perform pg_temp.fails(format(q, t, '[{"participant_id": 1, "amount": 1.5}]'), '%참가자별 금액%');
    perform pg_temp.fails(format(q, t, '[{"amount": 1000}]'), '%참가자별 금액%');
    perform pg_temp.fails(format(q, t, '[1]'), '%참가자별 금액%');
    perform pg_temp.fails(format(q, t, '{}'), '%100명%');
    perform pg_temp.fails(format('select public.set_event_payments(%s, null)', t), '%100명%');
    perform pg_temp.fails(format(q, t, (select jsonb_agg(pg_temp.pl(g, 1)) from generate_series(1, 101) g)), '%100명%');
    perform pg_temp.fails(format(q, t, jsonb_build_array(pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15001))), '%합이 거래 금액%');
    perform pg_temp.check(pg_temp.linked(t) = '', 'a refused list links nobody');

    perform pg_temp.split(t, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15000));
    perform pg_temp.check(pg_temp.linked(t) = both_, 'one transfer, two participants: ' || pg_temp.linked(t));
    perform pg_temp.split(t, pg_temp.pl(prof, 1000));
    perform pg_temp.check(pg_temp.linked(t) = prof || ':1000', 'the list is replaced; less than the amount is allowed');
    perform public.set_event_payments(t, '[]');
    perform pg_temp.check(pg_temp.linked(t) = '', '[] removes the links');

    -- save_draft drops the links once the row is no longer this event's 참가비
    perform pg_temp.split(t, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15000));
    perform pg_temp.resave(t, '행사 참가비', mt, 30000);
    perform pg_temp.check(pg_temp.linked(t) = both_, 'saving the same event and category keeps them');
    perform pg_temp.resave(t, '행사 참가비', sports, 30000);
    perform pg_temp.check(pg_temp.linked(t) = '', 'another event drops them');
    perform pg_temp.resave(t, '행사 참가비', mt, 30000);
    perform pg_temp.split(t, pg_temp.pl(s1, 15000));
    perform pg_temp.resave(t, '후원·기타', mt, 30000);
    perform pg_temp.check(pg_temp.linked(t) = '', 'another category drops them');
    perform pg_temp.fails(format(q, t, one), '%행사 참가비 항목의 수입%');
    perform public.set_event_payments(t, '[]'); -- clearing needs no category
    perform pg_temp.resave(t, '행사 참가비', null, 30000);
    perform pg_temp.fails(format(q, t, one), '%등록된 참가자%'); -- no event on the row
    perform pg_temp.resave(t, '행사 참가비', mt, 30000);
    perform pg_temp.split(t, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15000));

    -- the amount may be lowered below the split; submit refuses it
    perform pg_temp.resave(t, '행사 참가비', mt, 29999);
    perform pg_temp.fails(format($q$select public.submit_transaction(%s)$q$, t), '%합이 거래 금액%');
    perform pg_temp.resave(t, '행사 참가비', mt, 30000);

    -- submit re-checks every link, not just one of them
    reset role;
    insert into public.event_payments (org_id, participant_id, transaction_id, amount) values (pg_temp.org('dept-a'), other, t, 1);
    update public.transactions set amount = 30001 where id = t;
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format($q$select public.submit_transaction(%s)$q$, t), '%그 행사의 참가자%');
    perform pg_temp.split(t, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15000));
    reset role;
    update public.transactions set event_id = sports, amount = 30000 where id = t;
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format($q$select public.submit_transaction(%s)$q$, t), '%그 행사의 참가자%');
    reset role;
    update public.transactions set event_id = mt where id = t;
    perform pg_temp.as_user(3);
    perform public.submit_transaction(t);
    -- frozen until a decision: neither the split nor the amount can change under the approvers
    perform pg_temp.fails(format(q, t, one), '%제출 전%');
    perform pg_temp.fails(format(q, t, '[]'), '%제출 전%');
    perform pg_temp.fails(format($q$select pg_temp.resave(%s, '행사 참가비', %s, 1000)$q$, t, mt), '%고칠 수 있습니다%');

    -- an expense takes none
    u := public.save_draft(null, pg_temp.year_id('dept-a', 2026), null, 'expense', pg_temp.cat('dept-a', 'expense', '식비'),
                           '2026-03-02', 15000, '간식', '', '', false, mt);
    perform pg_temp.fails(format(q, u, one), '%행사 참가비 항목의 수입%');
    perform public.cancel_transaction(u);

    -- rejected: the author may change it again
    perform pg_temp.as_user(2);
    perform pg_temp.reject(t, '금액 확인');
    perform pg_temp.as_user(3);
    perform pg_temp.split(t, pg_temp.pl(prof, 30000));
    perform pg_temp.split(t, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 15000));
    reset role;
    perform pg_temp.check(pg_temp.linked(t) = both_, 'linked again before submit');
    perform pg_temp.check(pg_temp.seen(3, links) = 2, 'the author sees the links of a rejected row');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, t, one), '%작성자가 제출 전%'); -- a readable rejected row of someone else
    perform pg_temp.as_user(3);
    perform public.submit_transaction(t);
    perform pg_temp.check(pg_temp.seen(1, links) = 2 and pg_temp.seen(6, links) = 2, 'officers see the links once submitted');
    perform pg_temp.check(pg_temp.seen(9, links) = 0 and pg_temp.seen(4, links) = 0 and pg_temp.seen(8, links) = 0,
                          'past officers, other organizations and outsiders do not');

    -- the link of an unsubmitted draft stays with its author, the row and its history
    perform pg_temp.as_user(3);
    u := pg_temp.fee_draft(mt);
    perform pg_temp.split(u, pg_temp.pl(prof, 15000));
    perform pg_temp.put('hidden_draft', u);
    perform pg_temp.check(pg_temp.seen(3, links) = 3 and pg_temp.seen(1, links) = 2, 'a draft link is hidden from others');
    perform pg_temp.check(
        pg_temp.seen(3, format(logs, u)) = 1 and pg_temp.seen(1, format(logs, u)) = 0, 'so is its history');
    perform pg_temp.as_user(3);
    perform public.cancel_transaction(u);
end $$;

-- 5. Paid = link amounts of approved entries; a void row takes none
do $$
declare
    t bigint := pg_temp.get('t');
    paid text := 'select coalesce(sum(ep.amount), 0) from public.event_payments ep join public.ledger_entries e on e.id = ep.transaction_id';
    v bigint;
    r bigint;
    s1 bigint := pg_temp.part(pg_temp.ev('dept-a', 'MT'), '가나다');
    s2 bigint := pg_temp.part(pg_temp.ev('dept-a', 'MT'), '라마바');
begin
    perform pg_temp.check(pg_temp.seen(1, paid) = 0, 'nothing is paid before approval');
    perform pg_temp.as_user(2);
    perform pg_temp.sign(t);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(t);
    perform pg_temp.check(pg_temp.seen(1, paid) = 30000, 'approved: each link amount counts once');
    -- a correction is a new row: its author links it again (the screen copies the original's whole list)
    perform pg_temp.as_user(3);
    r := public.save_draft(null, pg_temp.year_id('dept-a', 2026), t, 'income', pg_temp.cat('dept-a', 'income', '행사 참가비'),
                           '2026-03-02', 30000, '적요 수정', '', '', false, pg_temp.ev('dept-a', 'MT'));
    perform pg_temp.split(r, pg_temp.pl(s1, 15000), pg_temp.pl(s2, 14000));
    perform public.submit_transaction(r);
    perform pg_temp.check(pg_temp.seen(1, paid) = 30000, 'an open correction changes nothing');
    perform pg_temp.as_user(2);
    perform pg_temp.sign(r);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(r);
    perform pg_temp.check(pg_temp.seen(1, paid) = 29000, 'approved correction: the new row''s links, not both: ' || pg_temp.seen(1, paid));
    t := pg_temp.put('t', r);
    perform pg_temp.as_user(3);
    v := public.request_void(t, '잘못 입력');
    perform pg_temp.as_user(2);
    perform pg_temp.reject(v, '확인');
    -- the void row keeps the category and event, but takes no participant, on link or on submit
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.set_event_payments(%s, %L)', v, jsonb_build_array(pg_temp.pl(s1, 1000))),
                          '%행사 참가비 항목의 수입%');
    reset role;
    insert into public.event_payments (org_id, participant_id, transaction_id, amount) values (pg_temp.org('dept-a'), s1, v, 1000);
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', v), '%그 행사의 참가자%');
    perform public.cancel_transaction(v);
end $$;

-- 6. remove_event_participant
do $$
declare
    mt bigint := pg_temp.ev('dept-a', 'MT');
    ext bigint;
    prof bigint;
    d bigint;
    q text := 'select public.remove_event_participant(%s)';
begin
    ext := pg_temp.part(mt, '외부인');
    prof := pg_temp.part(mt, '김교수');
    perform pg_temp.as_user(5);
    perform pg_temp.fails(format(q, ext), '%권한이 없습니다%');
    perform pg_temp.as_user(9);
    perform pg_temp.fails(format(q, ext), '%권한이 없습니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format(q, 999999), '%권한이 없습니다%');
    perform pg_temp.fails(format(q, pg_temp.part(mt, '가나다')), '%납부가 연결된%');
    -- linked to a draft: still live
    d := pg_temp.fee_draft(mt);
    perform pg_temp.split(d, pg_temp.pl(ext, 15000));
    perform pg_temp.fails(format(q, ext), '%납부가 연결된%');
    perform public.cancel_transaction(d);
    perform public.remove_event_participant(ext);
    perform pg_temp.check(pg_temp.part(mt, '외부인') is null and pg_temp.linked(d) = '',
                          'after the draft is cancelled the participant and its dead link go');
    perform public.remove_event_participant(prof);
    perform pg_temp.check(pg_temp.n_parts(mt) = 2, 'removed: ' || pg_temp.n_parts(mt));
end $$;

-- 7. Audit
do $$
declare
    n bigint;
    logs text := 'select count(*) from public.audit_log where table_name = ''event_participants''';
    links text := 'select count(*) from public.audit_log where table_name = ''event_payments''';
begin
    reset role;
    select count(*) into n from public.audit_log
    where coalesce(old_row::text, '') || coalesce(new_row::text, '') ~ '(김교수|외부인|가나다|라마바)';
    perform pg_temp.check(n = 0, 'no participant or student name is ever logged');
    select count(*) into n from public.audit_log where table_name = 'event_participants' and op = 'DELETE';
    perform pg_temp.check(n = 2, 'removals are logged: ' || n);
    select count(*) into n from public.audit_log where table_name = 'event_payments' and op = 'DELETE';
    perform pg_temp.check(n > 0, 'removed links are logged');
    perform pg_temp.check(pg_temp.seen(1, logs) > 0 and pg_temp.seen(1, links) > 0, 'officers read the history');
    perform pg_temp.check(pg_temp.seen(9, logs) = 0 and pg_temp.seen(9, links) = 0 and pg_temp.seen(4, logs) = 0,
                          'history follows roster visibility');
end $$;

-- 8. Category and row protection
do $$
declare
    n bigint;
    d bigint;
begin
    -- a link of a draft may be removed, never changed
    perform pg_temp.as_user(3);
    d := pg_temp.fee_draft(pg_temp.ev('dept-a', 'MT'));
    perform pg_temp.split(d, pg_temp.pl(pg_temp.part(pg_temp.ev('dept-a', 'MT'), '라마바'), 15000));
    reset role;
    perform pg_temp.fails(format('update public.event_payments set participant_id = participant_id where transaction_id = %s', d),
                          '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'category_hide', '{"id": %s}')$q$,
                                 pg_temp.cat('dept-a', 'income', '행사 참가비')), '%행사 참가비 항목은 숨길 수 없습니다%');
    reset role;
    select count(*) into n from public.categories where event_fee;
    perform pg_temp.check(n = 3, 'one 참가비 category per organization: ' || n);
    perform pg_temp.fails($q$update public.event_participants set created_at = created_at$q$, '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.event_fees', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails(format('delete from public.event_payments where transaction_id = %s', pg_temp.get('t')), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('update public.event_payments set participant_id = participant_id', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.event_payments', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.event_participants cascade', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.event_fees', '%수정하거나 삭제할 수 없습니다%');
end $$;

-- 9. Once the year is closed its officer still reads its ledger, but not who took part
do $$
declare
    parts text := 'select count(*) from public.event_participants';
    links text := 'select count(*) from public.event_payments';
    link_log text := 'select count(*) from public.audit_log where table_name = ''event_payments''';
    fee_log text := 'select count(*) from public.audit_log where table_name = ''event_fees''';
begin
    perform pg_temp.check(pg_temp.seen(1, links) > 0 and pg_temp.seen(1, link_log) > 0 and pg_temp.seen(1, fee_log) > 0,
                          'setup: a 2026 officer reads links, their history and the fee history');
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    update public.fiscal_years set status = 'open' where id = pg_temp.year_id('dept-a', 2027);
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.transactions') > 0, 'the closed ledger stays readable');
    perform pg_temp.check(pg_temp.seen(1, parts) = 0 and pg_temp.seen(1, links) = 0 and pg_temp.seen(1, link_log) = 0,
                          'participants, links and their history do not');
    perform pg_temp.check(pg_temp.seen(1, fee_log) > 0, 'fee history does');
    perform pg_temp.check(pg_temp.seen(4, fee_log) = 0, 'not for another organization');
end $$;

select 'event_fees_test: all checks passed' as result;
