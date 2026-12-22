-- 7-3 handover (20261230): each officer of the next year confirms, once, that they took over a closed year.
-- Run on a fresh scratch database after local_supabase_stubs.sql and the migrations 20261211..20261230 (or schema.sql):
--   psql -v ON_ERROR_STOP=1 -f handover_acknowledgements_test.sql
-- Every section starts from the same rows and is rolled back. Calls that wait for each other are in concurrency_test.sql.
-- dept-a: 2024 closed (7 학회장), 2025 closed (1 학회장, 2 총무), 2026 open (3 학회장, 4 총무 and 서기, 1 부학회장), 2027 pending (6 학회장)
-- dept-b: 2025 open, its close requested (8 학회장, 9 총무), 2026 pending (10 학회장, 11 총무)
-- dept-c: 2025 closed (5 학회장), no next year
-- 12 holds no seat. The name of user n is 임원n.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
insert into auth.users (id) select pg_temp.u(n) from generate_series(1, 12) n;
insert into public.profiles (user_id, full_name) select pg_temp.u(n), '임원' || n from generate_series(1, 12) n;
insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C');
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false), ('총무', 3, false, false, true),
                   ('서기', 4, false, false, false)) r(name, ord, ap, px, cf);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status, case when y.status = 'closed' then now() end
from (values ('dept-a', 2024, 'closed'), ('dept-a', 2025, 'closed'), ('dept-a', 2026, 'open'), ('dept-a', 2027, 'pending'),
             ('dept-b', 2025, 'open'), ('dept-b', 2026, 'pending'), ('dept-c', 2025, 'closed')) y(slug, year, status)
join public.organizations o on o.slug = y.slug;

create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.role_id(p_slug text, p_role text) returns bigint language sql security definer as
$$ select r.id from public.org_roles r join public.organizations o on o.id = r.org_id where o.slug = p_slug and r.name = p_role $$;
create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user int) returns bigint language sql security definer as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, pg_temp.year_id(p_slug, p_year), pg_temp.role_id(p_slug, p_role), pg_temp.u(p_user), 'operator'
    from public.organizations o where o.slug = p_slug returning id;
$$;
select pg_temp.add_member(v.slug, v.year, v.role, v.who)
from (values ('dept-a', 2024, '학회장', 7), ('dept-a', 2025, '학회장', 1), ('dept-a', 2025, '총무', 2),
             ('dept-a', 2026, '학회장', 3), ('dept-a', 2026, '총무', 4), ('dept-a', 2026, '서기', 4), ('dept-a', 2026, '부학회장', 1),
             ('dept-a', 2027, '학회장', 6), ('dept-b', 2025, '학회장', 8), ('dept-b', 2025, '총무', 9),
             ('dept-b', 2026, '학회장', 10), ('dept-b', 2026, '총무', 11), ('dept-c', 2025, '학회장', 5)) v(slug, year, role, who);
-- a request to close a year, or one that was approved
create function pg_temp.add_closing(p_slug text, p_year int, p_status text) returns bigint language sql security definer as $$
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, status, closing_balance_krw, missing_evidence_count, duplicate_suspect_count,
                                             unlinked_bank_row_count, requested_by, approved_by, approved_at, cancelled_by, cancelled_at)
    select org_id, id, p_status, 0, 0, 0, 0, pg_temp.u(9), case when p_status = 'closed' then pg_temp.u(8) end,
           case when p_status = 'closed' then now() end, case when p_status = 'cancelled' then pg_temp.u(9) end,
           case when p_status = 'cancelled' then now() end
    from public.fiscal_years where id = pg_temp.year_id(p_slug, p_year) returning id;
$$;
select pg_temp.add_closing('dept-a', 2024, 'closed'), pg_temp.add_closing('dept-a', 2025, 'closed'),
       pg_temp.add_closing('dept-b', 2025, 'cancelled'), pg_temp.add_closing('dept-b', 2025, 'requested'),
       pg_temp.add_closing('dept-c', 2025, 'closed');
create function pg_temp.closing(p_slug text, p_year int, p_status text default 'closed') returns bigint language sql security definer as
$$ select id from public.fiscal_year_closings where fiscal_year_id = pg_temp.year_id(p_slug, p_year) and status = p_status $$;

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

create function pg_temp.does(p_who int, p_sql text) returns text language plpgsql as $$
declare v text;
begin
    perform pg_temp.as_user(p_who);
    execute p_sql into v;
    reset role;
    return v;
end $$;
create function pg_temp.q(p_closing bigint, p_note text default '확인') returns text language sql as
$$ select format('select public.acknowledge_handover(%L, %L)', p_closing, p_note) $$;
create function pg_temp.a(p_id bigint) returns public.handover_acknowledgements language sql security definer as
$$ select * from public.handover_acknowledgements where id = p_id $$;
create function pg_temp.set_year(p_slug text, p_year int, p_status text) returns void language sql security definer as $$
    update public.fiscal_years set status = p_status, closed_at = case when p_status = 'closed' then now() end
    where id = pg_temp.year_id(p_slug, p_year);
$$;
create function pg_temp.operator_revokes(p_slug text, p_year int, p_role text) returns void language sql security definer as $$
    update public.memberships set status = 'revoked', revoked_at = now(), revoked_reason = '운영자'
    where fiscal_year_id = pg_temp.year_id(p_slug, p_year) and role_id = pg_temp.role_id(p_slug, p_role) and status = 'active';
$$;

-- §1 the table itself: no direct writes, never changed or removed, and what a row may hold
begin;
do $$
declare
    a bigint := pg_temp.does(3, pg_temp.q(pg_temp.closing('dept-a', 2025)));
    q text;
    who int;
    row_of constant text := 'insert into public.handover_acknowledgements (org_id, closing_id, closing_fiscal_year_id, next_fiscal_year_id, user_id, note)
                             values (%s, %s, %s, %s, pg_temp.u(4), %L)';
    org bigint := (pg_temp.a(a)).org_id;
    c bigint := (pg_temp.a(a)).closing_id;
    y bigint := (pg_temp.a(a)).closing_fiscal_year_id;
    n bigint := (pg_temp.a(a)).next_fiscal_year_id;
begin
    foreach q in array array[format(row_of, org, c, y, n, ''), 'update public.handover_acknowledgements set note = ''x''',
                             'delete from public.handover_acknowledgements', 'truncate public.handover_acknowledgements'] loop
        foreach who in array array[0, 3] loop
            perform pg_temp.refused(who, q, '42501');
        end loop;
    end loop;
    perform pg_temp.refused(0, 'select 1 from public.handover_acknowledgements', '42501');
    perform pg_temp.refused(0, pg_temp.q(c), '42501');

    -- the owner cannot either
    foreach q in array array['update public.handover_acknowledgements set note = ''x''', 'update public.handover_acknowledgements set note = note',
                             'delete from public.handover_acknowledgements', 'truncate public.handover_acknowledgements'] loop
        perform pg_temp.table_refuses(q, 'handover_acknowledgements 기록은 수정하거나 삭제할 수 없습니다');
    end loop;
    perform pg_temp.table_refuses(format(row_of, org, c, y, y, ''), '23514');
    perform pg_temp.table_refuses(format(row_of, org, c, y, n, repeat('가', 301)), '23514');
    perform pg_temp.table_refuses(format(row_of, org, 0, y, n, ''), '23503');
    perform pg_temp.table_refuses(format(row_of, org, c, y, pg_temp.year_id('dept-b', 2026), ''), '23503');
    perform pg_temp.table_refuses(format(row_of, org, c, pg_temp.year_id('dept-b', 2025), n, ''), '23503');
    perform pg_temp.table_refuses(format(replace(row_of, 'pg_temp.u(4)', 'pg_temp.u(99)'), org, c, y, n, ''), '23503');
    perform pg_temp.table_refuses(format(replace(row_of, 'pg_temp.u(4)', 'pg_temp.u(3)'), org, c, y, n, ''), '23505');
    execute format(row_of, org, c, y, n, repeat('가', 300));
end $$;
rollback;

-- §2 what a confirmation records, in an open and in a pending year, with every kind of note
begin;
do $$
declare
    a public.handover_acknowledgements;
    c bigint := pg_temp.closing('dept-a', 2025);
    h record;
begin
    a := pg_temp.a(pg_temp.does(3, pg_temp.q(c, ' 통장·도장 받음 '))::bigint);
    perform pg_temp.check(a.closing_id = c and a.closing_fiscal_year_id = pg_temp.year_id('dept-a', 2025)
                          and a.next_fiscal_year_id = pg_temp.year_id('dept-a', 2026) and a.user_id = pg_temp.u(3)
                          and a.org_id = (select org_id from public.fiscal_years where id = a.next_fiscal_year_id)
                          and a.note = ' 통장·도장 받음 ' and a.acknowledged_at = now(), 'the row');
    select * into h from public.audit_log where table_name = 'handover_acknowledgements';
    perform pg_temp.check(h.row_id = a.id and h.op = 'INSERT' and h.old_row is null and h.new_row = to_jsonb(a) and h.actor = pg_temp.u(3),
                          'one line of history');
    -- 4 holds two seats and 1 was the 학회장 of the closed year as well: each confirms once, as a person
    a := pg_temp.a(pg_temp.does(4, format('select public.acknowledge_handover(%s)', c))::bigint);
    perform pg_temp.check(a.note = '', 'no note');
    a := pg_temp.a(pg_temp.does(1, pg_temp.q(c, null))::bigint);
    perform pg_temp.check(a.note = '', 'a null note is an empty one');
    -- the pending year after it
    perform pg_temp.set_year('dept-a', 2026, 'closed');
    a := pg_temp.a(pg_temp.does(6, pg_temp.q(pg_temp.add_closing('dept-a', 2026, 'closed'), repeat('가', 300)))::bigint);
    perform pg_temp.check(a.next_fiscal_year_id = pg_temp.year_id('dept-a', 2027) and char_length(a.note) = 300, 'a pending year');
    perform pg_temp.check((select count(*) from public.handover_acknowledgements) = 4, 'four people');
end $$;
rollback;

-- §3 who may not, and when
begin;
do $$
declare
    c bigint := pg_temp.closing('dept-a', 2025);
    who int;
    officers constant text := '다음 연도의 임원만 인계를 확인할 수 있습니다';
begin
    -- one answer: no user, the closed year's own officer, the year before it, two years after it, another organization, nobody
    foreach who in array array[null, 2, 7, 6, 10, 12] loop
        perform pg_temp.refused(who, pg_temp.q(c), officers);
    end loop;
    perform pg_temp.refused(3, pg_temp.q(0), officers);
    perform pg_temp.refused(3, pg_temp.q(null), officers);
    perform pg_temp.refused(5, pg_temp.q(pg_temp.closing('dept-c', 2025)), officers); -- nobody prepared a next year
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
    select org_id, 2027, '2027-01-01', '2027-12-31', 'pending' from public.fiscal_years where id = pg_temp.year_id('dept-c', 2025);
    perform pg_temp.add_member('dept-c', 2027, '학회장', 5);
    perform pg_temp.refused(5, pg_temp.q(pg_temp.closing('dept-c', 2025)), officers); -- nor is the year after that one
    perform pg_temp.refused(3, pg_temp.q(pg_temp.closing('dept-a', 2024)), officers); -- 2025 took that one over
    -- a seat that ended; with one seat left they still may
    perform pg_temp.operator_revokes('dept-a', 2026, '학회장');
    perform pg_temp.refused(3, pg_temp.q(c), officers);
    perform pg_temp.operator_revokes('dept-a', 2026, '총무');
    perform pg_temp.does(4, pg_temp.q(c));

    -- the close is not final: asked for, or withdrawn
    perform pg_temp.refused(10, pg_temp.q(pg_temp.closing('dept-b', 2025, 'requested')), '마감이 확정된 연도만 인계를 확인할 수 있습니다');
    perform pg_temp.refused(10, pg_temp.q(pg_temp.closing('dept-b', 2025, 'cancelled')), '마감이 확정된 연도만 인계를 확인할 수 있습니다');
    perform pg_temp.refused(8, pg_temp.q(pg_temp.closing('dept-b', 2025, 'requested')), officers);

    -- 2025 took 2024 over, and is closed itself by now
    perform pg_temp.refused(2, pg_temp.q(pg_temp.closing('dept-a', 2024)), '이미 마감된 연도의 임원은 인계를 확인할 수 없습니다');

    perform pg_temp.refused(1, pg_temp.q(c, repeat('가', 301)), '인계 메모는 300자까지 적을 수 있습니다');
    perform pg_temp.check((select count(*) from public.handover_acknowledgements) = 1, 'refused calls write nothing');
end $$;
rollback;

-- §4 once per person and closed year, whatever happens to the seat
begin;
do $$
declare
    c bigint := pg_temp.closing('dept-a', 2025);
    a bigint := pg_temp.does(4, pg_temp.q(c, '처음'));
    again constant text := '이미 인계를 확인했습니다';
begin
    perform pg_temp.refused(4, pg_temp.q(c, '다시'), again);
    perform pg_temp.does(4, (select format('select public.resign_membership(%s, ''사유'')', id) from public.memberships
                             where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and role_id = pg_temp.role_id('dept-a', '서기')));
    perform pg_temp.refused(4, pg_temp.q(c), again);
    perform pg_temp.operator_revokes('dept-a', 2026, '총무');
    perform pg_temp.check((pg_temp.a(a)).note = '처음', 'it stays when they leave');
    perform pg_temp.add_member('dept-a', 2026, '서기', 4);
    perform pg_temp.refused(4, pg_temp.q(c), again);
    perform pg_temp.does(3, pg_temp.q(c)); -- somebody else's is their own
    -- the next close is another one: 1 also takes 2026 over, as an officer of 2027
    perform pg_temp.does(1, pg_temp.q(c));
    perform pg_temp.set_year('dept-a', 2026, 'closed');
    perform pg_temp.add_member('dept-a', 2027, '총무', 1);
    perform pg_temp.does(1, pg_temp.q(pg_temp.add_closing('dept-a', 2026, 'closed')));
end $$;
rollback;

-- §5 a soft check: the year opens with nobody's confirmation, and neither that nor its own requested close stops one
begin;
do $$
declare
    c bigint := pg_temp.closing('dept-b', 2025, 'requested');
begin
    perform pg_temp.does(8, format('select public.approve_fiscal_year_close(%s)', c));
    perform pg_temp.does(10, pg_temp.q(c)); -- pending
    perform pg_temp.does(8, format('select public.open_next_fiscal_year(%s)', pg_temp.year_id('dept-b', 2026)));
    perform pg_temp.check((select status from public.fiscal_years where id = pg_temp.year_id('dept-b', 2026)) = 'open',
                          'opened with one of two confirmations');
    perform pg_temp.does(11, format('select public.request_fiscal_year_close(%s, ''메모'')', pg_temp.year_id('dept-b', 2026)));
    perform pg_temp.does(11, pg_temp.q(c)); -- open and frozen
    perform pg_temp.check((select count(*) from public.handover_acknowledgements) = 2, 'both confirmed');
end $$;
rollback;
begin;
do $$
begin
    perform pg_temp.does(8, format('select public.approve_fiscal_year_close(%s)', pg_temp.closing('dept-b', 2025, 'requested')));
    perform pg_temp.does(8, format('select public.open_next_fiscal_year(%s)', pg_temp.year_id('dept-b', 2026)));
    perform pg_temp.check(not exists (select 1 from public.handover_acknowledgements), 'opened with no confirmation at all');
end $$;
rollback;

-- §6 who reads it: officers of the closed year and of every later one, with its history and the names of those who confirmed;
--    what else officers of the closed year read about the next one does not grow
begin;
create function pg_temp.sees_name(p_user int) returns boolean language sql as
$$ select exists (select 1 from public.profiles where user_id = pg_temp.u(p_user)) $$;
create function pg_temp.around() returns text language sql as $$
    select (select string_agg(id::text, ',' order by id) from public.memberships) || ' / '
           || (select string_agg(id::text, ',' order by id) from public.fiscal_years)
$$;
do $$
declare
    c bigint := pg_temp.closing('dept-a', 2025);
    before text;
    v record;
begin
    perform pg_temp.as_user(2);
    before := pg_temp.around();
    perform pg_temp.check(not pg_temp.sees_name(3) and not pg_temp.sees_name(4) and pg_temp.sees_name(1), 'names before');
    reset role;
    perform pg_temp.does(3, pg_temp.q(c)), pg_temp.does(1, pg_temp.q(c));
    for v in select * from (values (1, 2), (2, 2), (3, 2), (4, 2), (6, 2), (5, 0), (7, 0), (8, 0), (10, 0), (12, 0), (null, 0)) e(who, n) loop
        perform pg_temp.as_user(v.who);
        perform pg_temp.check((select count(*) from public.handover_acknowledgements) = v.n, format('user %s reads %s', v.who, v.n));
        perform pg_temp.check((select count(*) from public.audit_log where table_name = 'handover_acknowledgements') = v.n,
                              format('user %s reads the history of %s', v.who, v.n));
        perform pg_temp.check(pg_temp.sees_name(3) = (v.n > 0), format('user %s reads the name', v.who));
    end loop;
    perform pg_temp.as_user(2);
    perform pg_temp.check(not pg_temp.sees_name(4) and not pg_temp.sees_name(6), 'whoever did not confirm stays unnamed');
    perform pg_temp.check(pg_temp.around() = before, 'seats and years: as before');
    reset role;
    -- a confirmation outlives the seat, and so does its name
    perform pg_temp.operator_revokes('dept-a', 2026, '학회장');
    perform pg_temp.as_user(2);
    perform pg_temp.check(pg_temp.sees_name(3), 'the name stays');
    reset role;
    -- whoever left the closed year reads neither
    perform pg_temp.operator_revokes('dept-a', 2025, '총무');
    perform pg_temp.as_user(2);
    perform pg_temp.check(not pg_temp.sees_name(3) and not exists (select 1 from public.handover_acknowledgements), 'a revoked reader');
    reset role;
end $$;
rollback;

select 'handover_acknowledgements: all checks passed' as result;
