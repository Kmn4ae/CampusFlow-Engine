-- Step 3: student roster and student fees (20261216_students_fees.sql).
--   1. import_roster: merge by 학번 (add, update, unknown for missing enrolled/on-leave, graduates kept), idempotent,
--      input checks (1~5000 rows, 학번, name, status, cohort 2000~2100, duplicates), open-year officers only
--   2. Roster visibility: officers of the open and pending year; not past officers, other organizations or outsiders
--   3. update_student: open-year officers, stale screen
--   4. Change requests: cohort_fee, student_cohort, legacy_payments (checked again on approval); 학생회비 cannot be hidden
--   5. Payment links: 학생회비 deposits only, same organization, no duplicates, total within the amount (on save and
--      on submit), author's draft/rejected rows only, dropped when the draft stops being a 학생회비 deposit, counted
--      only once approved, frozen after submit, hidden with an unsubmitted draft
--   6. Audit: student names never logged (only '변경됨'), history follows roster visibility, deleted links logged
--   7. Direct writes refused, rows never deleted
--   8. A revoked officer loses the roster
--   9. Requests about students follow the roster once their year closes
-- Run on a fresh scratch database after the stubs and the ledger migrations through 20261216:
--   psql -v ON_ERROR_STOP=1 -f local_supabase_stubs.sql -f ../migrations/20261211_org_year_membership.sql \
--        -f ../migrations/20261212_ledger_approval.sql -f ../migrations/20261213_change_requests.sql \
--        -f ../migrations/20261214_category_reorder.sql -f ../migrations/20261215_evidence.sql \
--        -f ../migrations/20261215_evidence_storage.sql -f ../migrations/20261216_students_fees.sql \
--        -f students_fees_test.sql
-- Same fixture as evidence_test.sql (dept-a 2026 open: 1 학회장, 2 총무, 3 부학회장; 2027 pending: 6 총무;
-- dept-b 2026 open: 4, 5, 7; 8 has no membership) plus 9: 총무 of dept-a's closed 2025 only (a past officer).
-- Student names here are made up.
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

-- 1. import_roster
do $$
declare
    v jsonb;
    n int;
begin
    perform pg_temp.as_user(2);
    v := pg_temp.roster('dept-a', jsonb_build_array(
        pg_temp.r('2021000001', '김가'), pg_temp.r('2022000002', '이나', 'leave'),
        pg_temp.r('2020000003', '박다', 'graduated'), pg_temp.r(' 2023000004 ', ' 최라 ')));
    perform pg_temp.check(v = '{"added": 4, "updated": 0, "unknown": 0}', 'first import adds everyone: ' || v::text);
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-a', '2023000004'))).name = '최라', '학번 and name are trimmed');
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-a', '2021000001'))).cohort = 2021, 'cohort from 4 digits');
    v := pg_temp.roster('dept-a', jsonb_build_array(
        pg_temp.r('2021000001', '김가'), pg_temp.r('2022000002', '이나', 'leave'),
        pg_temp.r('2020000003', '박다', 'graduated'), pg_temp.r('2023000004', '최라')));
    perform pg_temp.check(v = '{"added": 0, "updated": 0, "unknown": 0}', 'the same file again changes nothing: ' || v::text);
    -- 이나 (on leave) and 박다 (graduated) are missing; 김가 is renamed
    v := pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가나'), pg_temp.r('2023000004', '최라')));
    perform pg_temp.check(v = '{"added": 0, "updated": 1, "unknown": 1}', 'merge: one update, one unknown: ' || v::text);
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-a', '2022000002'))).status = 'unknown',
                          'an on-leave student missing from the file becomes unknown');
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-a', '2020000003'))).status = 'graduated',
                          'a graduate missing from the file is left as is');
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-a', '2021000001'))).cohort = 2021, 'import keeps the cohort');
    v := pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가나'), pg_temp.r('2023000004', '최라'),
                                                    pg_temp.r('2022000002', '이나', 'enrolled')));
    perform pg_temp.check(v = '{"added": 0, "updated": 1, "unknown": 0}', 'a returning student is updated back: ' || v::text);

    perform pg_temp.as_user(4);
    v := pg_temp.roster('dept-b', jsonb_build_array(pg_temp.r('24000001', '정마')), 2);
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-b', '24000001'))).cohort = 2024, 'cohort from 2 digits');
    v := pg_temp.roster('dept-b', jsonb_build_array(pg_temp.r('24000001', '정마')), 4);
    perform pg_temp.check((pg_temp.st(pg_temp.stu('dept-b', '24000001'))).cohort = 2024,
                          'a known 학번 is not read for a cohort again (2400 would be out of range)');

    perform pg_temp.as_user(2);
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', '[]')$q$, '%명단은 1~5000명이어야 합니다%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', '{"student_no": "2021000001"}')$q$, '%명단은 1~5000명%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', null)$q$, '%명단은 1~5000명%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', (select jsonb_agg(pg_temp.r((2021000000 + g)::text, '가'))
                                                          from generate_series(1, 5001) g))$q$, '%명단은 1~5000명%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가')), 3)$q$,
                          '%2 또는 4%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가'),
                                                                               pg_temp.r('20a1', '이')))$q$,
                          '%2번째 줄의 학번이 올바르지 않습니다%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가'), '"x"'::jsonb))$q$,
                          '%2번째 줄의 학번%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '  ')))$q$,
                          '%1번째 줄의 이름%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', repeat('가', 51))))$q$,
                          '%1번째 줄의 이름%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(
                                jsonb_build_object('student_no', '2021000001', 'name', jsonb_build_object('first', '가'), 'status', 'enrolled')))$q$,
                          '%1번째 줄의 이름%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가', '재학')))$q$,
                          '%1번째 줄의 학적 상태%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('1999000001', '김가')))$q$,
                          '%1번째 줄의 학번에서 입학년도%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가'),
                                pg_temp.r('2023000004', '최라'), pg_temp.r(' 2021000001', '김가')))$q$,
                          '%3번째 줄의 학번이 앞줄과 겹칩니다%');
    foreach n in array array[6, 8, 9, 4] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가')))$q$,
                              '%학생 명단을 고칠 권한이 없습니다%');
    end loop;
    reset role;
    perform pg_temp.check((select count(*) from public.students) = 5, 'refused imports change nothing');
end $$;

-- 2. Who reads the roster: officers of the open (1, 2, 3) and pending (6) year; not the past officer (9), the other
--    organization (4 sees only its own) or someone without membership (8)
do $$
declare
    q text := format('select count(*) from public.students where org_id = %s', pg_temp.org('dept-a'));
    n int;
begin
    foreach n in array array[1, 2, 3, 6] loop
        perform pg_temp.check(pg_temp.seen(n, q) = 4, format('officer %s of the open or pending year reads the roster', n));
    end loop;
    foreach n in array array[9, 4, 8] loop
        perform pg_temp.check(pg_temp.seen(n, q) = 0, format('user %s does not read dept-a''s roster', n));
    end loop;
    perform pg_temp.check(pg_temp.seen(4, 'select count(*) from public.students') = 1, 'dept-b reads its own roster');
end $$;

-- 3. update_student
do $$
declare
    s bigint := pg_temp.stu('dept-a', '2022000002');
    n int;
begin
    perform pg_temp.as_user(3);
    perform public.update_student(s, ' 이나리 ', 'leave', (pg_temp.st(s)).updated_at);
    perform pg_temp.check((pg_temp.st(s)).name = '이나리' and (pg_temp.st(s)).status = 'leave', 'an officer fixes a student');
    perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, '이나', 'leave', '2000-01-01'::timestamptz),
                          '%학생 정보가 바뀌었습니다%');
    perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, ' ', 'leave', (pg_temp.st(s)).updated_at),
                          '%이름은 1~50자%');
    perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, '이나', 'dropped', (pg_temp.st(s)).updated_at),
                          '%학적 상태가 올바르지 않습니다%');
    perform pg_temp.as_user(6);
    perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, '이나', 'leave', (pg_temp.st(s)).updated_at),
                          '%학생 명단을 고칠 권한이 없습니다%');
    foreach n in array array[9, 4, 8] loop
        perform pg_temp.as_user(n);
        perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, '이나', 'leave', (pg_temp.st(s)).updated_at),
                              '%학생을 찾을 수 없습니다%');
    end loop;
    reset role;
end $$;

-- 4. Fees, cohorts and past payments go through change requests (총무 2 asks: confirm skipped, 학회장 1 approves)
do $$
declare
    a bigint := pg_temp.stu('dept-a', '2021000001');
    d bigint := pg_temp.stu('dept-a', '2023000004');
    b bigint := pg_temp.stu('dept-b', '24000001');
    r1 bigint;
    r2 bigint;
    n bigint;
begin
    perform pg_temp.as_user(2);
    r1 := pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": 300000}');
    r2 := pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": 300000}');
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.rsign(r1) = 'approved', 'cohort fee approved');
    perform pg_temp.check((select amount from public.cohort_fees where cohort = 2021) = 300000, 'cohort fee applied');
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', r2), '%지금과 같은 값입니다%');
    perform pg_temp.as_user(2);
    r1 := pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": 350000}');
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r1);
    perform pg_temp.check((select amount from public.cohort_fees where cohort = 2021) = 350000, 'a new amount replaces it');
    perform pg_temp.as_user(2);
    perform pg_temp.fails($q$select pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": 350000}')$q$,
                          '%지금과 같은 값입니다%');
    perform pg_temp.fails($q$select pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": 0}')$q$, '%회비는 1원 이상%');
    perform pg_temp.fails($q$select pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2021, "amount": "3만"}')$q$, '%회비는 1원 이상%');
    perform pg_temp.fails($q$select pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 1999, "amount": 1}')$q$, '%입학년도는 2000~2100%');
    perform pg_temp.fails($q$select pg_temp.req('dept-a', 'cohort_fee', '{"cohort": 2022, "amount": 1, "memo": "김가"}')$q$,
                          '%필요 없는 값%');

    r1 := pg_temp.req('dept-a', 'student_cohort', jsonb_build_object('student_id', a, 'cohort', 2020));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r1);
    perform pg_temp.check((pg_temp.st(a)).cohort = 2020, 'a student''s cohort changed by request');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'student_cohort', '{"student_id": %s, "cohort": 2020}')$q$, a),
                          '%지금과 같은 값입니다%');
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'student_cohort', '{"student_id": %s, "cohort": 2024}')$q$, b),
                          '%이 조직의 학생을 찾을 수 없습니다%');

    r1 := pg_temp.req('dept-a', 'legacy_payments', jsonb_build_object('note', '2025 장부 엑셀', 'rows', jsonb_build_array(
        jsonb_build_object('student_id', a, 'amount', 300000, 'basis', 'excel'),
        jsonb_build_object('student_id', d, 'amount', -1000, 'basis', 'none'))));
    perform pg_temp.as_user(1);
    perform pg_temp.rsign(r1);
    perform pg_temp.check((select count(*) from public.student_payments where request_id = r1 and source = 'legacy') = 2,
                          'past payments added with their request');
    perform pg_temp.check(pg_temp.paid(a) = 300000 and pg_temp.paid(d) = -1000, 'a correction may be negative');
    perform pg_temp.as_user(2);
    foreach n in array array[0, 1, 2, 3, 4, 5] loop
        perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''legacy_payments'', %L)', case n
            when 0 then jsonb_build_object('rows', jsonb_build_array(jsonb_build_object('student_id', a, 'amount', 0, 'basis', 'excel')))
            when 1 then jsonb_build_object('rows', jsonb_build_array(jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'cash')))
            when 2 then jsonb_build_object('rows', jsonb_build_array(jsonb_build_object('student_id', a, 'amount', 100000001, 'basis', 'bank')))
            when 3 then jsonb_build_object('rows', jsonb_build_array(jsonb_build_object('student_id', b, 'amount', 1, 'basis', 'bank')))
            when 4 then jsonb_build_object('rows', jsonb_build_array(jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'bank'),
                                                                     jsonb_build_object('student_id', a, 'amount', 2, 'basis', 'bank')))
            else jsonb_build_object('rows', '[]'::jsonb) end),
            case n when 3 then '%이 조직의 학생을 찾을 수 없습니다%' when 4 then '%같은 학생이 목록에 두 번%'
                   when 5 then '%1~5000명%' else '%금액(0이 아닌 정수, 1억 원 이하)과 근거%' end);
    end loop;
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''legacy_payments'', %L)',
        jsonb_build_object('names', '김가', 'rows', jsonb_build_array(
            jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'bank')))), '%필요 없는 값%');
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''legacy_payments'', %L)',
        jsonb_build_object('rows', jsonb_build_array(
            jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'bank', 'name', '김가')))), '%금액(0이 아닌 정수, 1억 원 이하)과 근거%');
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'student_cohort', '{"student_id": %s, "cohort": 2022, "name": "김가"}')$q$, a),
                          '%필요 없는 값%');
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''legacy_payments'', %L)',
        jsonb_build_object('note', jsonb_build_object('name', '김가'), 'rows', jsonb_build_array(
            jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'bank')))), '%메모는 200자%');
    perform pg_temp.fails(format('select pg_temp.req(''dept-a'', ''legacy_payments'', %L)',
        jsonb_build_object('note', repeat('메', 201), 'rows', jsonb_build_array(
            jsonb_build_object('student_id', a, 'amount', 1, 'basis', 'bank')))), '%메모는 200자%');

    -- 학생회비 cannot be hidden: refused when asked, and when approving a request made before this rule
    perform pg_temp.fails(format($q$select pg_temp.req('dept-a', 'category_hide', '{"id": %s}')$q$,
                                 pg_temp.cat('dept-a', 'income', '학생회비')), '%학생회비 항목은 숨길 수 없습니다%');
    reset role;
    insert into public.change_requests (org_id, fiscal_year_id, kind, payload, status, author_id)
    values (pg_temp.org('dept-a'), pg_temp.year_id('dept-a', 2026), 'category_hide',
            jsonb_build_object('id', pg_temp.cat('dept-a', 'income', '학생회비')), 'approving', pg_temp.u(2))
    returning id into r1;
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select pg_temp.rsign(%s)', r1), '%학생회비 항목은 숨길 수 없습니다%');
    perform pg_temp.check(pg_temp.seen(2, format('select count(*) from public.categories where id = %s and not hidden',
                                                 pg_temp.cat('dept-a', 'income', '학생회비'))) = 1, '학생회비 stays visible');
    reset role;
    perform pg_temp.fails('update public.student_payments set amount = 1 where source = ''legacy''', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.student_payments where source = ''legacy''', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.check(pg_temp.seen(9, 'select count(*) from public.cohort_fees') > 0,
                          'fee amounts are not personal: past officers read them');
end $$;

-- 5. Payment links of 학생회비 deposits
do $$
declare
    a bigint := pg_temp.stu('dept-a', '2021000001');
    d bigint := pg_temp.stu('dept-a', '2023000004');
    b bigint := pg_temp.stu('dept-b', '24000001');
    fee bigint := pg_temp.cat('dept-a', 'income', '학생회비');
    grant_cat bigint := pg_temp.cat('dept-a', 'income', '학교·학과 지원금');
    food bigint := pg_temp.cat('dept-a', 'expense', '식비');
    f bigint;
    g bigint;
    x bigint;
    rev bigint;
begin
    perform pg_temp.as_user(2);
    f := pg_temp.put('deposit', pg_temp.draft('dept-a', 'income', 600000));
    perform pg_temp.links(f, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 300000),
                                               pg_temp.link('dept-a', '2023000004', 200000)));
    perform pg_temp.check(pg_temp.n_links(f) = 2, 'links saved (500000 of 600000: the rest is unlinked)');
    perform pg_temp.check(pg_temp.paid(a) = 300000, 'a draft''s link does not count yet');
    perform pg_temp.check(pg_temp.seen(3, format('select count(*) from public.student_payments where transaction_id = %s', f)) = 0,
                          'another officer does not see the links of an unsubmitted draft');
    perform pg_temp.check(pg_temp.seen(3, format('select count(*) from public.audit_log where table_name = ''student_payments'' and new_row->>''transaction_id'' = %L', f)) = 0,
                          'nor their history');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(
        pg_temp.link('dept-a', '2021000001', 300000), pg_temp.link('dept-a', '2023000004', 300001))), '%합이 거래 금액보다 큽니다%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(
        pg_temp.link('dept-a', '2021000001', 1), pg_temp.link('dept-a', '2021000001', 2))), '%같은 학생을 두 번%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(pg_temp.link('dept-b', '24000001', 1))),
                          '%이 조직의 학생을 찾을 수 없습니다%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 0))),
                          '%학생별 금액은 1원 이상%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(jsonb_build_object('student_id', a, 'amount', 1.5))),
                          '%학생별 금액은 1원 이상%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, jsonb_build_array(jsonb_build_object('student_id', 'a', 'amount', 1))),
                          '%학생별 금액은 1원 이상%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, (select jsonb_agg(pg_temp.link('dept-a', '2021000001', 1))
                                                                    from generate_series(1, 101))), '%100명까지%');
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', f, '{"student_id": 1}'), '%100명까지%');
    perform pg_temp.fails(format('select pg_temp.links(%s, null)', f), '%100명까지%');
    perform pg_temp.check(pg_temp.n_links(f) = 2, 'refused calls keep the links');

    -- Only 학생회비 deposits take links
    g := pg_temp.draft('dept-a', 'expense', 1000);
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', g, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1))),
                          '%학생회비 항목의 수입 거래에만%');
    perform pg_temp.links(g, '[]');
    perform pg_temp.save(g, 'income', grant_cat, 1000);
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', g, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1))),
                          '%학생회비 항목의 수입 거래에만%');
    -- A draft that stops being a 학생회비 deposit drops its links (as another income category, and as an expense)
    perform pg_temp.save(g, 'income', fee, 1000);
    perform pg_temp.links(g, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1000)));
    perform pg_temp.save(g, 'income', grant_cat, 1000);
    perform pg_temp.check(pg_temp.n_links(g) = 0, 'changing the category drops the links');
    perform pg_temp.save(g, 'income', fee, 1000);
    perform pg_temp.links(g, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1000)));
    perform pg_temp.save(g, 'expense', food, 1000);
    perform pg_temp.check(pg_temp.n_links(g) = 0, 'changing the kind drops the links');
    perform pg_temp.check(pg_temp.seen(2, format('select count(*) from public.audit_log where table_name = ''student_payments'' and op = ''DELETE'' and old_row->>''transaction_id'' = %L', g)) = 2,
                          'dropped links are in the history');
    perform pg_temp.save(g, 'income', fee, 1000);
    perform pg_temp.links(g, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1000)));
    perform pg_temp.save(g, 'income', fee, 999);
    perform pg_temp.check(pg_temp.n_links(g) = 1, 'a smaller amount keeps the links on save');
    perform pg_temp.fails(format('select public.submit_transaction(%s)', g), '%합이 거래 금액보다 큽니다%');
    perform pg_temp.save(g, 'income', fee, 1000);
    perform pg_temp.links(g, '[]');
    perform pg_temp.check(pg_temp.n_links(g) = 0, '[] removes the links');
    -- Submit checks the category too (a link that got there another way)
    x := pg_temp.draft('dept-a', 'expense', 5000);
    reset role;
    insert into public.student_payments (org_id, student_id, source, transaction_id, amount)
    values (pg_temp.org('dept-a'), a, 'ledger', x, 1);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', x), '%학생회비 항목의 수입 거래에만%');

    -- Author's draft or rejected rows only; frozen once submitted
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select pg_temp.links(%s, ''[]'')', f), '%거래를 찾을 수 없습니다%');
    perform pg_temp.as_user(2);
    perform pg_temp.check(public.submit_transaction(f) = 'approving', '총무 submits: confirm skipped');
    perform pg_temp.fails(format('select pg_temp.links(%s, ''[]'')', f), '%작성자가 제출 전(임시저장·반려) 거래에만%');
    perform pg_temp.check(pg_temp.seen(3, format('select count(*) from public.student_payments where transaction_id = %s', f)) = 2,
                          'submitted: the officers see the links');
    perform pg_temp.check(pg_temp.seen(3, format('select count(*) from public.audit_log where table_name = ''student_payments'' and new_row->>''transaction_id'' = %L', f)) = 2,
                          'and their history');
    perform pg_temp.check(pg_temp.seen(9, format('select count(*) from public.student_payments where transaction_id = %s', f)) = 0
                          and pg_temp.seen(9, 'select count(*) from public.audit_log where table_name = ''student_payments''') = 0,
                          'a past officer sees no links and no link history');
    perform pg_temp.as_user(1);
    perform pg_temp.reject(f, '금액 확인');
    perform pg_temp.as_user(2);
    perform pg_temp.links(f, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 300000),
                                               pg_temp.link('dept-a', '2023000004', 300000)));
    perform public.submit_transaction(f);
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.sign(f) = 'approved', 'deposit approved');
    perform pg_temp.check(pg_temp.paid(a) = 600000 and pg_temp.paid(d) = 299000, 'approved links count with past payments');
    reset role;
    perform pg_temp.fails(format('delete from public.student_payments where transaction_id = %s', f), '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails(format('update public.student_payments set amount = 1 where transaction_id = %s', f),
                          '%수정하거나 삭제할 수 없습니다%');

    -- A correction (수정본) starts without links; the screen copies them; approving it moves the count over
    perform pg_temp.as_user(2);
    rev := pg_temp.draft('dept-a', 'income', 600000, p_replaces => f);
    perform pg_temp.links(rev, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 600000)));
    perform public.submit_transaction(rev);
    perform pg_temp.as_user(1);
    perform pg_temp.sign(rev);
    perform pg_temp.check(pg_temp.paid(a) = 900000 and pg_temp.paid(d) = -1000, 'the replaced deposit''s links stop counting');

    -- A 취소 요청 (void row) keeps the 학생회비 category of its original, yet takes no links, even once rejected
    perform pg_temp.as_user(2);
    x := public.request_void(rev, '중복 입금');
    perform pg_temp.as_user(1);
    perform pg_temp.reject(x, '취소하지 않음');
    perform pg_temp.check((pg_temp.tx(x)).status = 'rejected' and (pg_temp.tx(x)).category_id = fee, 'setup: rejected void row');
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select pg_temp.links(%s, %L)', x, jsonb_build_array(pg_temp.link('dept-a', '2021000001', 1))),
                          '%학생회비 항목의 수입 거래에만%');
    perform pg_temp.links(x, '[]');  -- clearing stays allowed on any row
    reset role;
    insert into public.student_payments (org_id, student_id, source, transaction_id, amount)
    values (pg_temp.org('dept-a'), a, 'ledger', x, 1);
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('select public.submit_transaction(%s)', x), '%학생회비 항목의 수입 거래에만%');
    reset role;
end $$;

-- 6. Audit: names never logged; history follows roster visibility
do $$
declare
    q text := format('select count(*) from public.audit_log where table_name = ''students'' and (new_row->>''org_id'')::bigint = %s',
                     pg_temp.org('dept-a'));
begin
    perform pg_temp.check(not exists (
        select 1 from public.audit_log where table_name = 'students'
          and (old_row ? 'name' or coalesce(new_row->>'name', '변경됨') <> '변경됨')), 'no student name in the log');
    perform pg_temp.check(exists (
        select 1 from public.audit_log where table_name = 'students' and op = 'UPDATE'
          and row_id = pg_temp.stu('dept-a', '2021000001') and new_row->>'name' = '변경됨'
          and new_row->>'status' = old_row->>'status'), 'a rename is logged as 변경됨');
    perform pg_temp.check(exists (
        select 1 from public.audit_log where table_name = 'students' and op = 'UPDATE'
          and row_id = pg_temp.stu('dept-a', '2022000002') and new_row->>'status' = 'unknown'), 'setup: a status-only update');
    perform pg_temp.check(not exists (
        select 1 from public.audit_log where table_name = 'students' and op = 'UPDATE'
          and row_id = pg_temp.stu('dept-a', '2022000002') and new_row->>'status' = 'unknown' and new_row ? 'name'),
        'a status-only update has no name key at all');
    perform pg_temp.check(not exists (
        select 1 from public.audit_log a, public.students s
        where a.table_name in ('students', 'student_payments', 'cohort_fees')
          and position(s.name in coalesce(a.old_row::text, '') || coalesce(a.new_row::text, '')) > 0),
        'no current student name anywhere in the new tables'' history');
    perform pg_temp.check(pg_temp.seen(1, q) > 0 and pg_temp.seen(6, q) > 0, 'roster readers read its history');
    perform pg_temp.check(pg_temp.seen(9, q) = 0 and pg_temp.seen(4, q) = 0 and pg_temp.seen(8, q) = 0,
                          'others read none of it');
    perform pg_temp.check(pg_temp.seen(9, 'select count(*) from public.audit_log where table_name = ''cohort_fees''') > 0,
                          'fee history follows the fee rows');
end $$;

-- 7. Direct writes are refused; rows are never deleted
do $$
begin
    perform pg_temp.as_user(2);
    perform pg_temp.fails(format('insert into public.students (org_id, student_no, name, status, cohort) values (%s, ''2026000009'', ''가'', ''enrolled'', 2026)',
                                 pg_temp.org('dept-a')), '42501%');
    perform pg_temp.fails('update public.students set status = ''graduated''', '42501%');
    perform pg_temp.fails('update public.cohort_fees set amount = 1', '42501%');
    perform pg_temp.fails('delete from public.student_payments', '42501%');
    perform pg_temp.fails('update public.categories set student_fee = false', '42501%');
    reset role;
    perform pg_temp.fails('delete from public.students', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('delete from public.cohort_fees', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.fails('truncate public.student_payments', '%수정하거나 삭제할 수 없습니다%');
    perform pg_temp.check((select bool_and(n = 1) from (select count(*) filter (where student_fee) n from public.categories
                                                        group by org_id) c), 'seeding marks one 학생회비 per organization');
    perform pg_temp.fails(format('update public.categories set student_fee = true where id = %s',
                                 pg_temp.cat('dept-a', 'income', '후원·기타')), '23505%');
end $$;

-- 8. An officer who stepped down (사직·탄핵: membership revoked) loses the roster at once
do $$
declare
    q text := format('select count(*) from public.students where org_id = %s', pg_temp.org('dept-a'));
    s bigint := pg_temp.stu('dept-a', '2023000004');
begin
    perform pg_temp.check(pg_temp.seen(3, q) = 4, 'setup: officer 3 reads the roster');
    perform pg_temp.revoke_member(3, '부학회장');
    perform pg_temp.check(pg_temp.seen(3, q) = 0, 'a revoked officer reads no students');
    perform pg_temp.check(pg_temp.seen(3, 'select count(*) from public.student_payments') = 0, 'nor payments');
    perform pg_temp.as_user(3);
    perform pg_temp.fails(format('select public.update_student(%s, %L, %L, %L)', s, '최라', 'leave', (pg_temp.st(s)).updated_at),
                          '%학생을 찾을 수 없습니다%');
    perform pg_temp.fails($q$select pg_temp.roster('dept-a', jsonb_build_array(pg_temp.r('2021000001', '김가나')))$q$,
                          '%학생 명단을 고칠 권한이 없습니다%');
    reset role;
end $$;

-- 9. Requests about students follow the roster: once 2026 closes, its officers keep reading 2026's other requests
--    but not student_cohort / legacy_payments (nor their sign-offs); 2027's officers (now open) read them
do $$
declare
    q text := 'select count(*) from public.change_requests where kind in (''student_cohort'', ''legacy_payments'')';
    sq text := 'select count(*) from public.request_signoffs s join public.change_requests r on r.id = s.request_id
                where r.kind in (''student_cohort'', ''legacy_payments'')';
begin
    perform pg_temp.check(pg_temp.seen(1, q) = 2 and pg_temp.seen(1, sq) > 0, 'setup: 2026 officer reads student requests');
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    update public.fiscal_years set status = 'open' where id = pg_temp.year_id('dept-a', 2027);
    perform pg_temp.check(pg_temp.seen(1, q) = 0, 'a closed year''s officer no longer reads student requests');
    perform pg_temp.check(pg_temp.seen(1, sq) = 0, 'nor their sign-offs');
    perform pg_temp.check(pg_temp.seen(1, 'select count(*) from public.change_requests where kind = ''cohort_fee''') > 0,
                          'other requests of that year stay readable');
    perform pg_temp.check(pg_temp.seen(6, q) = 2, 'the now-open year''s officer reads them');
end $$;

select 'students_fees_test: all checks passed' as result;
