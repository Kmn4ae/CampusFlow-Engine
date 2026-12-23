-- 7-2 officers who leave (20261229): resigning, and two officers removing a third.
-- Run on a fresh scratch database after local_supabase_stubs.sql and the migrations 20261211..20261232 (or schema.sql):
--   psql -v ON_ERROR_STOP=1 -f membership_governance_test.sql
-- Every section starts from the same rows and is rolled back. Calls that wait for each other are in concurrency_test.sql.
-- dept-a: 2026 open, its first year (1 학회장, 2 부학회장, 3 총무, 4 서기)
-- dept-b: 2025 closed (5 학회장, 8 부학회장), 2026 open (5 학회장 again, 6 총무, 7 서기, no 부학회장),
--         2027 pending (5 학회장, 9 총무, 10 서기)
-- 11 and 12 hold no seat. User n signs in as un@test.local.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id, email, email_confirmed_at)
select pg_temp.u(n), 'u' || n || '@test.local', now() from generate_series(1, 12) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B');
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false), ('총무', 3, false, false, true),
                   ('서기', 4, false, false, false), ('복지', 5, false, false, false)) r(name, ord, ap, px, cf);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status, case when y.status = 'closed' then now() end
from (values ('dept-a', 2026, 'open'), ('dept-b', 2025, 'closed'), ('dept-b', 2026, 'open'), ('dept-b', 2027, 'pending')) y(slug, year, status)
join public.organizations o on o.slug = y.slug;

create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.role_id(p_slug text, p_role text) returns bigint language sql security definer as
$$ select r.id from public.org_roles r join public.organizations o on o.id = r.org_id where o.slug = p_slug and r.name = p_role $$;
-- what the operator does by hand: a new seat, and an end to one that leaves the removal requests as they are
create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user int) returns bigint language sql security definer as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, pg_temp.year_id(p_slug, p_year), pg_temp.role_id(p_slug, p_role), pg_temp.u(p_user), 'operator'
    from public.organizations o where o.slug = p_slug returning id;
$$;
create function pg_temp.operator_revokes(p_id bigint) returns void language sql security definer as
$$ update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '운영자' where id = p_id $$;
select pg_temp.add_member(v.slug, v.year, v.role, v.who)
from (values ('dept-a', 2026, '학회장', 1), ('dept-a', 2026, '부학회장', 2), ('dept-a', 2026, '총무', 3), ('dept-a', 2026, '서기', 4),
             ('dept-b', 2025, '학회장', 5), ('dept-b', 2025, '부학회장', 8),
             ('dept-b', 2026, '학회장', 5), ('dept-b', 2026, '총무', 6), ('dept-b', 2026, '서기', 7),
             ('dept-b', 2027, '학회장', 5), ('dept-b', 2027, '총무', 9), ('dept-b', 2027, '서기', 10)) v(slug, year, role, who);

-- 0 = anon, null = signed in without a user
create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', case when n > 0 then pg_temp.u(n)::text else '' end, true);
    if n = 0 then set local role anon; else set local role authenticated; end if;
end $$;
create function pg_temp.check(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
    if p_ok is not true then raise exception 'FAIL: %', p_what; end if;
end $$;
-- the call fails for this user with exactly this message (or SQLSTATE: the server's own messages depend on its language)
create function pg_temp.refused(p_who int, p_sql text, p_message text) returns void language plpgsql as $$
begin
    perform pg_temp.as_user(p_who);
    begin
        execute p_sql;
    exception when others then
        if p_message not in (sqlerrm, sqlstate) then
            raise exception 'FAIL: [%] as % raised "%: %", expected "%"', p_sql, p_who, sqlstate, sqlerrm, p_message;
        end if;
        reset role;
        return;
    end;
    raise exception 'FAIL: [%] as % succeeded, expected "%"', p_sql, p_who, p_message;
end $$;
-- the same as the owner (superuser): what the table itself refuses
create function pg_temp.table_refuses(p_sql text, p_message text) returns void language plpgsql as $$
begin
    begin
        execute p_sql;
    exception when others then
        if p_message not in (sqlerrm, sqlstate) then
            raise exception 'FAIL: [%] raised "%: %", expected "%"', p_sql, sqlstate, sqlerrm, p_message;
        end if;
        return;
    end;
    raise exception 'FAIL: [%] succeeded, expected "%"', p_sql, p_message;
end $$;

create function pg_temp.seat(p_slug text, p_year int, p_role text) returns bigint language sql security definer as $$
    select id from public.memberships
    where fiscal_year_id = pg_temp.year_id(p_slug, p_year) and role_id = pg_temp.role_id(p_slug, p_role) and status = 'active';
$$;
create function pg_temp.m(p_id bigint) returns public.memberships language sql security definer as
$$ select * from public.memberships where id = p_id $$;
create function pg_temp.r(p_id bigint) returns public.membership_removals language sql security definer as
$$ select * from public.membership_removals where id = p_id $$;
create function pg_temp.manager(p_slug text, p_year int) returns uuid language sql security definer as
$$ select private.invite_manager(pg_temp.year_id(p_slug, p_year)) $$;
create function pg_temp.freeze(p_slug text, p_year int) returns void language sql security definer as $$
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(3) from public.fiscal_years where id = pg_temp.year_id(p_slug, p_year);
$$;
-- the four calls: as text for refused(), and made by user n
create function pg_temp.q_resign(p_id bigint, p_reason text default '개인 사정') returns text language sql as
$$ select format('select public.resign_membership(%L, %L)', p_id, p_reason) $$;
create function pg_temp.q_request(p_id bigint, p_reason text default '활동 중단') returns text language sql as
$$ select format('select public.request_membership_removal(%L, %L)', p_id, p_reason) $$;
create function pg_temp.q_cancel(p_id bigint) returns text language sql as
$$ select format('select public.cancel_membership_removal(%L)', p_id) $$;
create function pg_temp.q_approve(p_id bigint) returns text language sql as
$$ select format('select public.approve_membership_removal(%L)', p_id) $$;
create function pg_temp.does(p_who int, p_sql text) returns text language plpgsql as $$
declare v text;
begin
    perform pg_temp.as_user(p_who);
    execute p_sql into v;
    reset role;
    return v;
end $$;
create function pg_temp.request(p_who int, p_id bigint) returns bigint language sql as
$$ select pg_temp.does(p_who, pg_temp.q_request(p_id))::bigint $$;
create function pg_temp.remove(p_asks int, p_approves int, p_id bigint) returns bigint language plpgsql as $$
declare v bigint := pg_temp.request(p_asks, p_id);
begin
    perform pg_temp.does(p_approves, pg_temp.q_approve(v));
    return v;
end $$;

-- §1 the table itself: no direct writes, one transition per row, nothing removed, three different people
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    a bigint := pg_temp.request(1, seat);
    b bigint;
    q text;
    v record;
    guard constant text := '해임 기록은 진행 중인 요청을 한 번 승인하거나 철회하는 것 외에는 수정할 수 없습니다';
    approve constant text := 'status = ''approved'', approved_by = pg_temp.u(2), approved_at = now()';
    cancel constant text := 'status = ''cancelled'', cancelled_by = pg_temp.u(1), cancelled_at = now()';
begin
    foreach q in array array['insert into public.membership_removals (org_id) values (1)', 'update public.membership_removals set reason = ''x''',
                             'delete from public.membership_removals', 'truncate public.membership_removals',
                             'select private.is_year_officer(1, null)', 'select private.lock_year_for_officer_change(1)',
                             'select private.end_membership(1, ''x'')'] loop
        perform pg_temp.refused(1, q, '42501');
        perform pg_temp.refused(0, q, '42501');
    end loop;
    foreach q in array array['select 1 from public.membership_removals', pg_temp.q_resign(1), pg_temp.q_request(1), pg_temp.q_cancel(1),
                             pg_temp.q_approve(1)] loop
        perform pg_temp.refused(0, q, '42501');
    end loop;

    -- the guard holds for the owner too: no change without the transition, and none next to it
    perform pg_temp.table_refuses(format('update public.membership_removals set approved_at = now() where id = %s', a), guard);
    foreach q in array array['id = default', 'org_id = org_id + 1', 'fiscal_year_id = fiscal_year_id + 1', 'target_membership_id = target_membership_id + 1',
                             'target_user_id = pg_temp.u(3)', 'reason = ''x''', 'requested_by = pg_temp.u(3)',
                             'requested_at = requested_at + interval ''1 second'''] loop
        perform pg_temp.table_refuses(format('update public.membership_removals set %s, %s where id = %s', approve, q, a), guard);
        perform pg_temp.table_refuses(format('update public.membership_removals set %s, %s where id = %s', cancel, q, a), guard);
    end loop;
    execute format('update public.membership_removals set %s where id = %s', approve, a);
    b := pg_temp.request(1, seat);
    execute format('update public.membership_removals set %s where id = %s', cancel, b);
    foreach q in array array['status = ''requested'', approved_by = null, approved_at = null, cancelled_by = null, cancelled_at = null',
                             approve || ', cancelled_by = null, cancelled_at = null', cancel || ', approved_by = null, approved_at = null'] loop
        perform pg_temp.table_refuses(format('update public.membership_removals set %s where id = %s', q, a), guard);
        perform pg_temp.table_refuses(format('update public.membership_removals set %s where id = %s', q, b), guard);
    end loop;
    perform pg_temp.table_refuses('delete from public.membership_removals', 'membership_removals 기록은 수정하거나 삭제할 수 없습니다');
    perform pg_temp.table_refuses('truncate public.membership_removals', 'membership_removals 기록은 수정하거나 삭제할 수 없습니다');

    -- a good row first (id 900: 1 asks to remove 4), then the same row with one thing wrong
    b := pg_temp.request(1, pg_temp.seat('dept-a', 2026, '총무'));
    for v in select * from (values
        ('{}', null),
        ('{"status": "approved", "approved_by": 2, "approved_at": "2026-01-01"}', null),
        ('{"status": "cancelled", "cancelled_by": 4, "cancelled_at": "2026-01-01"}', null),
        ('{"requested_by": 4}', '23514'),
        ('{"status": "approved", "approved_by": 1, "approved_at": "2026-01-01"}', '23514'),
        ('{"status": "approved", "approved_by": 4, "approved_at": "2026-01-01"}', '23514'),
        ('{"status": "approved"}', '23514'),
        ('{"status": "approved", "approved_by": 2}', '23514'),
        ('{"approved_by": 2, "approved_at": "2026-01-01"}', '23514'),
        ('{"approved_at": "2026-01-01"}', '23514'),
        ('{"status": "cancelled"}', '23514'),
        ('{"status": "cancelled", "cancelled_by": 1}', '23514'),
        ('{"cancelled_by": 1, "cancelled_at": "2026-01-01"}', '23514'),
        ('{"cancelled_at": "2026-01-01"}', '23514'),
        ('{"status": "done"}', '23514'),
        ('{"reason": "  "}', '23514'),
        (format('{"reason": "%s"}', repeat('가', 501)), '23514'),
        (format('{"reason": "%s"}', repeat('가', 500)), null),
        (format('{"org_id": %s}', (select id from public.organizations where slug = 'dept-b')), '23503'),
        ('{"target_membership_id": 999999}', '23503'),
        (format('{"target_membership_id": %s}', pg_temp.seat('dept-a', 2026, '총무')), '23505')) c(change, code) loop
        q := format('insert into public.membership_removals overriding system value
                     select (jsonb_populate_record(null::public.membership_removals, %L)).*',
                    (select to_jsonb(x) || '{"id": 900, "reason": "사유", "status": "requested", "approved_by": null, "approved_at": null}'
                     from public.membership_removals x where x.id = a)
                    || (select coalesce(jsonb_object_agg(e.key, case when e.key ~ '_by$' then to_jsonb(pg_temp.u(e.value::text::int)) else e.value end), '{}')
                        from jsonb_each(v.change::jsonb) e));
        if v.code is null then
            q := format('do $q$ begin %s; raise exception using errcode = ''P0002'', message = ''stored''; end $q$', q);
        end if;
        perform pg_temp.table_refuses(q, coalesce(v.code, 'stored'));
    end loop;
end $$;
rollback;

-- §2 resign
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '총무');
    other bigint := pg_temp.seat('dept-a', 2026, '서기');
    mine constant text := '사직할 수 있는 내 직책이 없습니다';
    n int;
    about_me bigint;
    by_me bigint;
    by_other bigint;
    q text;
begin
    -- only one's own seat, only while it is held
    foreach n in array array[1, 2, 4, 5, 11, null] loop
        perform pg_temp.refused(n, pg_temp.q_resign(seat), mine);
    end loop;
    perform pg_temp.refused(3, pg_temp.q_resign(999999), mine);
    perform pg_temp.refused(3, pg_temp.q_resign(null), mine);
    foreach q in array array[null, '', '   ', repeat('가', 501)] loop
        perform pg_temp.refused(3, pg_temp.q_resign(seat, q), '사유는 1~500자로 적어 주세요');
    end loop;

    about_me := pg_temp.request(1, seat);
    by_me := pg_temp.request(3, pg_temp.seat('dept-a', 2026, '부학회장'));
    by_other := pg_temp.request(1, other);
    perform pg_temp.does(3, pg_temp.q_resign(seat, '  ' || repeat('가', 500) || ' '));
    perform pg_temp.check((pg_temp.m(seat)).status = 'revoked' and (pg_temp.m(seat)).revoked_at = now()
                          and (pg_temp.m(seat)).revoked_reason = repeat('가', 500), 'the seat is given up, the reason trimmed');
    perform pg_temp.check((select count(*) from public.memberships where fiscal_year_id = pg_temp.year_id('dept-a', 2026)
                           and status = 'active') = 3, 'nobody else''s seat changed');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'memberships' and row_id = seat and op = 'UPDATE'
                                  and actor = pg_temp.u(3) and new_row->>'status' = 'revoked'), 'it is logged');
    -- the requests that fall with it, and only those
    foreach q in array array[about_me, by_me] loop
        perform pg_temp.check((pg_temp.r(q::bigint)).status = 'cancelled' and (pg_temp.r(q::bigint)).cancelled_by = pg_temp.u(3)
                              and (pg_temp.r(q::bigint)).cancelled_at = now(), 'cancelled with the resignation');
    end loop;
    perform pg_temp.check((pg_temp.r(by_other)).status = 'requested', 'a request that has nothing to do with it stays');
    perform pg_temp.refused(3, pg_temp.q_resign(seat), mine);
    perform pg_temp.as_user(3);
    perform pg_temp.check((select count(*) from public.fiscal_years) = 0, 'someone who left reads the year no more');
    reset role;
end $$;
rollback;

-- two seats in a year: giving up one keeps the officer, and with them the requests they made
begin;
do $$
declare
    first bigint := pg_temp.seat('dept-a', 2026, '서기');
    second bigint := pg_temp.add_member('dept-a', 2026, '복지', 4);
    by_me bigint := pg_temp.request(4, pg_temp.seat('dept-a', 2026, '총무'));
    about_second bigint := pg_temp.request(1, second);
begin
    perform pg_temp.does(4, pg_temp.q_resign(first));
    perform pg_temp.check((pg_temp.r(by_me)).status = 'requested' and (pg_temp.r(about_second)).status = 'requested',
                          'one seat given up: their request and the one about the other seat stay');
    perform pg_temp.does(4, pg_temp.q_resign(second));
    perform pg_temp.check((pg_temp.r(by_me)).status = 'cancelled' and (pg_temp.r(about_second)).status = 'cancelled', 'the last seat takes them');
    -- 5 leaves 2026 and stays in 2027: what they asked for there stays too
    by_me := pg_temp.request(5, pg_temp.seat('dept-b', 2027, '총무'));
    perform pg_temp.does(5, pg_temp.q_resign(pg_temp.seat('dept-b', 2026, '학회장')));
    perform pg_temp.check((pg_temp.r(by_me)).status = 'requested', 'another year''s request stays');
end $$;
rollback;

-- the last officer stays, in an open year and in a pending one (user 5 could invite a successor in both)
begin;
do $$
declare
    y int;
    seat bigint;
    extra bigint;
    last constant text := '마지막 남은 임원은 사직할 수 없습니다. 다른 임원이 먼저 들어와야 합니다';
begin
    perform pg_temp.does(6, pg_temp.q_resign(pg_temp.seat('dept-b', 2026, '총무')));
    perform pg_temp.does(7, pg_temp.q_resign(pg_temp.seat('dept-b', 2026, '서기')));
    perform pg_temp.does(9, pg_temp.q_resign(pg_temp.seat('dept-b', 2027, '총무')));
    perform pg_temp.does(10, pg_temp.q_resign(pg_temp.seat('dept-b', 2027, '서기')));
    foreach y in array array[2027, 2026] loop
        seat := pg_temp.seat('dept-b', y, '학회장');
        perform pg_temp.refused(5, pg_temp.q_resign(seat), last);
        extra := pg_temp.add_member('dept-b', y, '복지', 5); -- a second seat of the same officer counts
        perform pg_temp.does(5, pg_temp.q_resign(seat));
        perform pg_temp.refused(5, pg_temp.q_resign(extra), last);
    end loop;
end $$;
rollback;

-- somebody has to be able to invite the successor (dept-a has no year before to fall back on)
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '학회장');
    nobody constant text := '사직하면 후임을 초대할 사람이 없습니다. 비어 있는 학회장·부학회장 자리를 먼저 채워 주세요';
begin
    perform pg_temp.does(2, pg_temp.q_resign(pg_temp.seat('dept-a', 2026, '부학회장')));
    perform pg_temp.refused(1, pg_temp.q_resign(seat), nobody);
    perform pg_temp.check((pg_temp.m(seat)).status = 'active', 'the refused resignation is taken back');
    perform pg_temp.add_member('dept-a', 2026, '부학회장', 11);
    perform pg_temp.does(1, pg_temp.q_resign(seat));
    perform pg_temp.refused(11, pg_temp.q_resign(pg_temp.seat('dept-a', 2026, '부학회장')), nobody);
    -- nobody could invite to begin with: not this officer's doing
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '부학회장'));
    perform pg_temp.does(4, pg_temp.q_resign(pg_temp.seat('dept-a', 2026, '서기')));
end $$;
rollback;

-- §3 request
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    officers constant text := '이 연도의 임원만 할 수 있습니다';
    n int;
    q text;
    a bigint;
begin
    foreach n in array array[5, 11, null] loop
        perform pg_temp.refused(n, pg_temp.q_request(seat), officers);
    end loop;
    perform pg_temp.refused(1, pg_temp.q_request(999999), officers); -- the same answer
    perform pg_temp.refused(1, pg_temp.q_request(null), officers);
    perform pg_temp.refused(8, pg_temp.q_request(pg_temp.seat('dept-b', 2026, '총무')), officers); -- officer of another year
    perform pg_temp.refused(9, pg_temp.q_request(pg_temp.seat('dept-b', 2026, '총무')), officers);
    perform pg_temp.refused(4, pg_temp.q_request(seat), '본인의 해임은 요청할 수 없습니다. 사직을 이용해 주세요');
    foreach q in array array[null, '', '   ', repeat('가', 501)] loop
        perform pg_temp.refused(1, pg_temp.q_request(seat, q), '사유는 1~500자로 적어 주세요');
    end loop;

    a := pg_temp.does(1, pg_temp.q_request(seat, '  ' || repeat('나', 500) || ' '))::bigint;
    perform pg_temp.check(to_jsonb(pg_temp.r(a)) - 'requested_at' = jsonb_build_object(
        'id', a, 'org_id', (pg_temp.m(seat)).org_id, 'fiscal_year_id', pg_temp.year_id('dept-a', 2026), 'target_membership_id', seat,
        'target_user_id', pg_temp.u(4), 'reason', repeat('나', 500), 'status', 'requested', 'requested_by', pg_temp.u(1),
        'approved_by', null, 'approved_at', null, 'cancelled_by', null, 'cancelled_at', null)
        and (pg_temp.r(a)).requested_at = now(), 'the request: ' || to_jsonb(pg_temp.r(a))::text);
    perform pg_temp.check((pg_temp.m(seat)).status = 'active', 'asking changes nobody''s seat');
    perform pg_temp.refused(2, pg_temp.q_request(seat), '이미 진행 중인 해임 요청이 있습니다');
    perform pg_temp.request(4, pg_temp.seat('dept-a', 2026, '학회장')); -- the target may still ask, about someone else

    -- three people, not three seats
    perform pg_temp.does(1, pg_temp.q_cancel(a));
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '총무'));
    perform pg_temp.does(1, pg_temp.q_cancel(pg_temp.request(1, seat)));
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '부학회장'));
    perform pg_temp.add_member('dept-a', 2026, '복지', 4);
    perform pg_temp.refused(1, pg_temp.q_request(seat), '임원이 3명 이상일 때만 해임을 요청할 수 있습니다');
    -- of that year: dept-b has officers enough in its other years
    perform pg_temp.operator_revokes(pg_temp.seat('dept-b', 2026, '서기'));
    perform pg_temp.refused(5, pg_temp.q_request(pg_temp.seat('dept-b', 2026, '총무')), '임원이 3명 이상일 때만 해임을 요청할 수 있습니다');
    -- a seat already given up, asked about by an officer and by the one who left
    perform pg_temp.operator_revokes(seat);
    perform pg_temp.refused(1, pg_temp.q_request(seat), '이미 물러난 임원입니다');
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '복지'));
    perform pg_temp.refused(4, pg_temp.q_request(pg_temp.seat('dept-a', 2026, '학회장')), officers);
    -- a pending year works the same way
    perform pg_temp.request(9, pg_temp.seat('dept-b', 2027, '학회장'));
end $$;
rollback;

-- §4 cancel: the requester; nobody else while they are in office, and never the target
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    a bigint := pg_temp.request(3, seat);
    none constant text := '철회할 수 있는 해임 요청이 없습니다';
    n int;
begin
    foreach n in array array[1, 2, 4, 5, 11, null] loop
        perform pg_temp.refused(n, pg_temp.q_cancel(a), none);
    end loop;
    perform pg_temp.refused(3, pg_temp.q_cancel(999999), none);
    perform pg_temp.refused(3, pg_temp.q_cancel(null), none);
    perform pg_temp.does(3, pg_temp.q_cancel(a));
    perform pg_temp.check((pg_temp.r(a)).status = 'cancelled' and (pg_temp.r(a)).cancelled_by = pg_temp.u(3)
                          and (pg_temp.r(a)).cancelled_at = now() and (pg_temp.m(seat)).status = 'active', 'withdrawn');
    perform pg_temp.refused(3, pg_temp.q_cancel(a), '진행 중인 해임 요청만 철회할 수 있습니다');

    -- the operator ended the requester's term and left the request open: any officer but the target
    a := pg_temp.request(3, seat);
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '총무'));
    foreach n in array array[3, 4, 5, null] loop
        perform pg_temp.refused(n, pg_temp.q_cancel(a), none);
    end loop;
    perform pg_temp.does(2, pg_temp.q_cancel(a));
    perform pg_temp.check((pg_temp.r(a)).cancelled_by = pg_temp.u(2), 'cleared by another officer');

    -- not once it is decided
    a := pg_temp.remove(1, 2, seat);
    perform pg_temp.refused(1, pg_temp.q_cancel(a), '진행 중인 해임 요청만 철회할 수 있습니다');
end $$;
rollback;

-- §5 approve
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    a bigint := pg_temp.request(3, seat);
    by_target bigint := pg_temp.request(4, pg_temp.seat('dept-a', 2026, '부학회장'));
    by_other bigint := pg_temp.request(1, pg_temp.seat('dept-a', 2026, '총무'));
    officers constant text := '이 연도의 임원만 할 수 있습니다';
    third constant text := '요청한 사람과 대상자가 아닌 임원만 승인할 수 있습니다';
    n int;
begin
    foreach n in array array[5, 11, null] loop
        perform pg_temp.refused(n, pg_temp.q_approve(a), officers);
    end loop;
    perform pg_temp.refused(1, pg_temp.q_approve(999999), officers);
    perform pg_temp.refused(1, pg_temp.q_approve(null), officers);
    perform pg_temp.refused(3, pg_temp.q_approve(a), third);
    perform pg_temp.refused(4, pg_temp.q_approve(a), third);

    perform pg_temp.does(2, pg_temp.q_approve(a));
    perform pg_temp.check(to_jsonb(pg_temp.r(a)) - 'requested_at' = jsonb_build_object(
        'id', a, 'org_id', (pg_temp.m(seat)).org_id, 'fiscal_year_id', pg_temp.year_id('dept-a', 2026), 'target_membership_id', seat,
        'target_user_id', pg_temp.u(4), 'reason', '활동 중단', 'status', 'approved', 'requested_by', pg_temp.u(3),
        'approved_by', pg_temp.u(2), 'approved_at', now(), 'cancelled_by', null, 'cancelled_at', null),
        'the approval: ' || to_jsonb(pg_temp.r(a))::text);
    perform pg_temp.check((pg_temp.m(seat)).status = 'revoked' and (pg_temp.m(seat)).revoked_at = now()
                          and (pg_temp.m(seat)).revoked_reason = '활동 중단', 'the seat is taken, with the reason of the request');
    perform pg_temp.check((select count(*) from public.memberships where fiscal_year_id = pg_temp.year_id('dept-a', 2026)
                           and status = 'active') = 3, 'nobody else''s seat changed');
    perform pg_temp.check((select count(*) from public.audit_log where actor = pg_temp.u(2) and op = 'UPDATE'
                           and ((table_name = 'memberships' and row_id = seat) or (table_name = 'membership_removals' and row_id = a))) = 2,
                          'both are logged');
    -- what the removed officer had asked for falls too; the rest stays
    perform pg_temp.check((pg_temp.r(by_target)).status = 'cancelled' and (pg_temp.r(by_target)).cancelled_by = pg_temp.u(2),
                          'the request the removed officer made is cancelled');
    perform pg_temp.check((pg_temp.r(by_other)).status = 'requested', 'an unrelated request stays');
    perform pg_temp.refused(1, pg_temp.q_approve(a), '진행 중인 해임 요청만 승인할 수 있습니다');
    perform pg_temp.refused(2, pg_temp.q_approve(by_target), '진행 중인 해임 요청만 승인할 수 있습니다');
    -- out of office at once
    perform pg_temp.refused(4, pg_temp.q_approve(by_other), officers);
    perform pg_temp.refused(4, pg_temp.q_resign(seat), '사직할 수 있는 내 직책이 없습니다');
end $$;
rollback;

begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    a bigint := pg_temp.request(3, seat);
    second bigint;
begin
    -- the operator ended the requester's term: one person alone cannot finish it
    perform pg_temp.operator_revokes(pg_temp.seat('dept-a', 2026, '총무'));
    perform pg_temp.refused(1, pg_temp.q_approve(a), '요청한 사람이 물러나 승인할 수 없습니다. 이 요청을 철회하고 다시 요청해 주세요');
    perform pg_temp.does(1, pg_temp.q_cancel(a));
    -- two seats: the target is no third person through the other one, and keeps it
    second := pg_temp.add_member('dept-a', 2026, '복지', 4);
    a := pg_temp.request(1, seat);
    perform pg_temp.refused(4, pg_temp.q_approve(a), '요청한 사람과 대상자가 아닌 임원만 승인할 수 있습니다');
    perform pg_temp.does(2, pg_temp.q_approve(a));
    perform pg_temp.check((pg_temp.m(second)).status = 'active', 'a removal is about one seat');
    -- the target left on the operator's side meanwhile: nothing to approve, and the request is not marked approved
    a := pg_temp.request(1, second);
    perform pg_temp.operator_revokes(second);
    perform pg_temp.refused(2, pg_temp.q_approve(a), '이미 물러난 임원입니다');
    perform pg_temp.check((pg_temp.r(a)).status = 'requested', 'still open');
end $$;
rollback;

-- a removal may leave nobody to invite a successor (the operator helps out); a resignation may not
begin;
do $$
begin
    perform pg_temp.does(2, pg_temp.q_resign(pg_temp.seat('dept-a', 2026, '부학회장')));
    perform pg_temp.remove(3, 4, pg_temp.seat('dept-a', 2026, '학회장'));
    perform pg_temp.check(pg_temp.manager('dept-a', 2026) is null, 'the 학회장 is removable while the 부학회장 seat is empty');
end $$;
rollback;

-- §6 while the close of the year is requested nobody's seat changes; only officers of the year are told why
begin;
do $$
declare
    seat bigint := pg_temp.seat('dept-a', 2026, '서기');
    a bigint := pg_temp.request(1, seat);
    frozen constant text := '마감 요청 중에는 사직하거나 해임할 수 없습니다';
    closed constant text := '마감된 연도의 임원은 바꿀 수 없습니다';
    officers constant text := '이 연도의 임원만 할 수 있습니다';
begin
    perform pg_temp.freeze('dept-a', 2026);
    perform pg_temp.refused(4, pg_temp.q_resign(seat), frozen);
    perform pg_temp.refused(1, pg_temp.q_request(pg_temp.seat('dept-a', 2026, '총무')), frozen);
    perform pg_temp.refused(2, pg_temp.q_approve(a), frozen);
    perform pg_temp.refused(5, pg_temp.q_request(seat), officers);
    perform pg_temp.refused(5, pg_temp.q_approve(a), officers);
    perform pg_temp.does(1, pg_temp.q_cancel(a)); -- withdrawing changes nobody's seat
    update public.fiscal_year_closings set status = 'cancelled', cancelled_by = pg_temp.u(3), cancelled_at = now()
    where fiscal_year_id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.remove(1, 2, seat); -- a withdrawn close holds nothing up

    -- another year's freeze is not this one's
    perform pg_temp.freeze('dept-b', 2026);
    perform pg_temp.remove(9, 10, pg_temp.seat('dept-b', 2027, '학회장'));

    -- a closed year is over
    perform pg_temp.refused(8, pg_temp.q_resign(pg_temp.seat('dept-b', 2025, '부학회장')), closed);
    perform pg_temp.refused(8, pg_temp.q_request(pg_temp.seat('dept-b', 2025, '학회장')), closed);
    a := pg_temp.request(1, pg_temp.seat('dept-a', 2026, '총무'));
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    perform pg_temp.refused(2, pg_temp.q_approve(a), closed);
    perform pg_temp.does(1, pg_temp.q_cancel(a)); -- a request the close left behind can still be put away
end $$;
rollback;

-- §7 the seat is free for an invite (20261227), and whoever was removed does not manage the invites of that year. The
-- people who handle them are told who does (get_year_invite_manager, 20261232)
create function pg_temp.q_invite(p_slug text, p_year int, p_role text, p_to int) returns text language sql as
$$ select format('select public.create_officer_invite(%s, %s, %L) ->> ''token''', pg_temp.year_id(p_slug, p_year),
                 pg_temp.role_id(p_slug, p_role), 'u' || p_to || '@test.local') $$;
create function pg_temp.accept(p_who int, p_token text) returns text language sql as
$$ select pg_temp.does(p_who, format('select public.accept_officer_invite(%L, ''후임'')', p_token)) $$;
create function pg_temp.told(p_who int, p_slug text, p_year int) returns uuid language sql as
$$ select pg_temp.does(p_who, format('select public.get_year_invite_manager(%s)', pg_temp.year_id(p_slug, p_year)))::uuid $$;
begin;
do $$
declare
    v text := pg_temp.q_invite('dept-a', 2026, '총무', 11);
begin
    perform pg_temp.refused(1, v, '이미 담당 임원이 있는 역할입니다');
    perform pg_temp.remove(1, 2, pg_temp.seat('dept-a', 2026, '총무'));
    perform pg_temp.accept(11, pg_temp.does(1, v));
    perform pg_temp.check((pg_temp.m(pg_temp.seat('dept-a', 2026, '총무'))).user_id = pg_temp.u(11), 'removed: the successor sits');
    perform pg_temp.does(4, pg_temp.q_resign(pg_temp.seat('dept-a', 2026, '서기')));
    perform pg_temp.accept(12, pg_temp.does(1, pg_temp.q_invite('dept-a', 2026, '서기', 12)));
    perform pg_temp.check((pg_temp.m(pg_temp.seat('dept-a', 2026, '서기'))).user_id = pg_temp.u(12), 'resigned: the successor sits');
    -- the 학회장: the 부학회장 invites the next one
    perform pg_temp.remove(11, 12, pg_temp.seat('dept-a', 2026, '학회장'));
    perform pg_temp.accept(4, pg_temp.does(2, pg_temp.q_invite('dept-a', 2026, '학회장', 4)));
    perform pg_temp.check(pg_temp.manager('dept-a', 2026) = pg_temp.u(4), 'and the new 학회장 manages the invites');
end $$;
rollback;

begin;
do $$
declare
    denied constant text := '이 연도의 임원을 초대할 권한이 없습니다';
    old_link text := pg_temp.does(5, pg_temp.q_invite('dept-b', 2026, '부학회장', 12));
begin
    -- open year, own seats empty: 5 was 학회장 of the year before too, so 5 would stand in and could come straight back
    perform pg_temp.remove(6, 7, pg_temp.seat('dept-b', 2026, '학회장'));
    perform pg_temp.refused(5, pg_temp.q_invite('dept-b', 2026, '학회장', 5), denied);
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) = pg_temp.u(8), 'the 부학회장 of the year before stands in');
    perform pg_temp.check(pg_temp.told(8, 'dept-b', 2026) = pg_temp.u(8), 'and is told so');
    perform pg_temp.check(pg_temp.told(5, 'dept-b', 2026) = pg_temp.u(8), 'as is 5, who reads 2026 from the 2027 seat');
    perform pg_temp.operator_revokes(pg_temp.seat('dept-b', 2027, '학회장'));
    perform pg_temp.check(pg_temp.told(5, 'dept-b', 2026) is null, 'with the 2025 seat alone 5 is told nothing');
    perform pg_temp.refused(12, format('select public.accept_officer_invite(%L, ''x'')', old_link),
                            '초대를 보낸 사람의 권한이 바뀌었습니다. 새 초대를 받아 주세요');
    perform pg_temp.accept(11, pg_temp.does(8, pg_temp.q_invite('dept-b', 2026, '학회장', 11)));
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) = pg_temp.u(11), 'the new 학회장 takes over');
    -- both stand-ins removed: nobody
    perform pg_temp.operator_revokes(pg_temp.seat('dept-b', 2026, '학회장'));
    perform pg_temp.add_member('dept-b', 2026, '복지', 8);
    perform pg_temp.remove(6, 7, pg_temp.seat('dept-b', 2026, '복지'));
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) is null, 'nobody is left to stand in');
end $$;
rollback;

-- the pending year: 5 is the 학회장 of the year before it as well
begin;
do $$
begin
    perform pg_temp.check(pg_temp.manager('dept-b', 2027) = pg_temp.u(5), 'before the removal');
    perform pg_temp.remove(9, 10, pg_temp.seat('dept-b', 2027, '학회장'));
    perform pg_temp.refused(5, pg_temp.q_invite('dept-b', 2027, '학회장', 5), '이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) = pg_temp.u(5), 'the open year is still theirs');
    perform pg_temp.check(pg_temp.told(5, 'dept-b', 2027) is null, 'and 2026 has no 부학회장: nobody manages 2027');
    perform pg_temp.add_member('dept-b', 2026, '부학회장', 12);
    -- told to the 부학회장 and to the removed 학회장 alike, and to the other officers of 2026 and 2027
    perform pg_temp.check((select bool_and(pg_temp.told(n, 'dept-b', 2027) is not distinct from pg_temp.u(12)) from unnest(array[12, 5, 6, 7, 9, 10]) n),
                          'the invites of 2027 passed to the 부학회장 of 2026');
    -- an officer of 2025 only, another organization, no seat, no user, anon
    perform pg_temp.check((select bool_and(pg_temp.told(n, 'dept-b', 2027) is null) from unnest(array[8, 1, 11, null]) n),
                          'nobody else is told');
    perform pg_temp.refused(0, format('select public.get_year_invite_manager(%s)', pg_temp.year_id('dept-b', 2027)), '42501');
    perform pg_temp.accept(11, pg_temp.does(12, pg_temp.q_invite('dept-b', 2027, '학회장', 11)));
    perform pg_temp.check((pg_temp.m(pg_temp.seat('dept-b', 2027, '학회장'))).user_id = pg_temp.u(11), 'the 부학회장 of 2026 invites');
end $$;
rollback;

-- what does not count against a stand-in: a request that was withdrawn, a removal from another year, someone else's removal,
-- a resignation
begin;
do $$
begin
    perform pg_temp.does(6, pg_temp.q_cancel(pg_temp.request(6, pg_temp.seat('dept-b', 2026, '학회장'))));
    perform pg_temp.remove(9, 10, pg_temp.seat('dept-b', 2027, '학회장'));
    perform pg_temp.remove(5, 6, pg_temp.seat('dept-b', 2026, '서기'));
    perform pg_temp.does(5, pg_temp.q_resign(pg_temp.seat('dept-b', 2026, '학회장')));
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) = pg_temp.u(5), 'the 학회장 of the year before stands in after resigning');
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-b', 2026);
    perform pg_temp.check(pg_temp.manager('dept-b', 2026) is null, 'nobody stands in for a closed year');
end $$;
rollback;

-- §8 who reads it: officers of that year and of later ones; the history follows the row
begin;
do $$
declare
    v record;
begin
    perform pg_temp.remove(1, 2, pg_temp.seat('dept-a', 2026, '서기'));
    perform pg_temp.remove(5, 6, pg_temp.seat('dept-b', 2026, '서기'));
    perform pg_temp.remove(9, 10, pg_temp.seat('dept-b', 2027, '학회장')); -- 5 and 6 of 2026 do not read this one
    for v in select * from (values (1, 1), (2, 1), (3, 1), (4, 0), (5, 1), (6, 1), (7, 0), (8, 0), (9, 2), (10, 2), (11, 0), (null, 0)) e(who, n) loop
        perform pg_temp.as_user(v.who);
        perform pg_temp.check((select count(*) from public.membership_removals) = v.n, format('user %s reads %s', v.who, v.n));
        perform pg_temp.check((select count(*) from public.audit_log where table_name = 'membership_removals') = 2 * v.n,
                              format('user %s reads the history of %s', v.who, v.n));
    end loop;
    reset role;
end $$;
rollback;

select 'membership_governance: all checks passed' as result;
