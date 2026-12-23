-- 7-1 officer invites (20261227): who may create and cancel, what a link does for whom, who sees what and who is told
-- who manages them (20261232).
-- Run on a fresh scratch database after local_supabase_stubs.sql and the migrations 20261211..20261232 (or schema.sql):
--   psql -v ON_ERROR_STOP=1 -f officer_invites_test.sql
-- dept-a: 2025 closed, 2026 open (1 학회장, 2 총무, 3 부학회장), 2027 pending (6 총무, registered by the operator)
-- dept-b: 2026 open (4 학회장)          dept-c: 2025 closed (7 학회장, 8 부학회장), 2026 open with no officers
-- dept-d: 2026 open, no officers and no earlier year. User n signs in as un@test.local; 10 is unconfirmed.
\set ON_ERROR_STOP 1
create function pg_temp.u(n int) returns uuid language sql immutable as
$$ select ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid $$;
create function pg_temp.mail(n int) returns text language sql immutable as $$ select 'u' || n || '@test.local' $$;
insert into auth.users (id, email, email_confirmed_at)
select pg_temp.u(n), pg_temp.mail(n), case when n <> 10 then now() end from generate_series(1, 20) n;
-- the address as the auth server may keep it: matching ignores case
update auth.users set email = 'U11@Test.Local' where id = pg_temp.u(11);

insert into public.organizations (slug, name) values ('dept-a', '학과 A'), ('dept-b', '학과 B'), ('dept-c', '학과 C'),
    ('dept-d', '학과 D');
insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
select o.id, r.name, r.ord, r.ap, r.px, r.cf
from public.organizations o
cross join (values ('학회장', 1, true, false, false), ('부학회장', 2, false, true, false), ('총무', 3, false, false, true),
                   ('서기', 4, false, false, false), ('홍보', 5, false, false, false),
                   ('복지', 6, false, false, false)) r(name, ord, ap, px, cf);
insert into public.fiscal_years (org_id, year, starts_on, ends_on, status, closed_at)
select o.id, y.year, make_date(y.year, 1, 1), make_date(y.year, 12, 31), y.status,
       case when y.status = 'closed' then now() end
from (values ('dept-a', 2025, 'closed'), ('dept-a', 2026, 'open'), ('dept-a', 2027, 'pending'), ('dept-b', 2026, 'open'),
             ('dept-c', 2025, 'closed'), ('dept-c', 2026, 'open'), ('dept-d', 2026, 'open')) y(slug, year, status)
join public.organizations o on o.slug = y.slug;

create function pg_temp.year_id(p_slug text, p_year int) returns bigint language sql security definer as
$$ select y.id from public.fiscal_years y join public.organizations o on o.id = y.org_id
   where o.slug = p_slug and y.year = p_year $$;
create function pg_temp.role_id(p_slug text, p_role text) returns bigint language sql security definer as
$$ select r.id from public.org_roles r join public.organizations o on o.id = r.org_id
   where o.slug = p_slug and r.name = p_role $$;
create function pg_temp.add_member(p_slug text, p_year int, p_role text, p_user int) returns void
language sql security definer as $$
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select o.id, pg_temp.year_id(p_slug, p_year), pg_temp.role_id(p_slug, p_role), pg_temp.u(p_user), 'operator'
    from public.organizations o where o.slug = p_slug;
$$;
create function pg_temp.set_member(p_slug text, p_year int, p_user int, p_status text) returns void
language sql security definer as $$
    update public.memberships set status = p_status,
           revoked_at = case when p_status = 'revoked' then now() end,
           revoked_reason = case when p_status = 'revoked' then '테스트' else '' end
    where fiscal_year_id = pg_temp.year_id(p_slug, p_year) and user_id = pg_temp.u(p_user);
$$;
select pg_temp.add_member('dept-a', 2026, '학회장', 1), pg_temp.add_member('dept-a', 2026, '총무', 2),
       pg_temp.add_member('dept-a', 2026, '부학회장', 3), pg_temp.add_member('dept-a', 2027, '총무', 6),
       pg_temp.add_member('dept-b', 2026, '학회장', 4),
       pg_temp.add_member('dept-c', 2025, '학회장', 7), pg_temp.add_member('dept-c', 2025, '부학회장', 8);
insert into public.profiles (user_id, full_name)
select pg_temp.u(n), '임원' || n from unnest(array[1, 2, 3, 4, 6, 7, 8]) n;

create function pg_temp.as_user(n int) returns void language plpgsql as $$
begin
    reset role;
    perform set_config('request.jwt.claim.sub', coalesce(pg_temp.u(n)::text, ''), true);
    set local role authenticated;
end $$;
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
-- links made so far, by a test name (tokens are only in create's answer, so the test has to keep them)
create table pg_temp.links (name text primary key, id bigint, token text);
grant all on pg_temp.links to authenticated;
create function pg_temp.q_create(p_slug text, p_year int, p_role text, p_email text) returns text language sql as
$$ select format('select public.create_officer_invite(%s, %s, %L)', pg_temp.year_id(p_slug, p_year),
                 pg_temp.role_id(p_slug, p_role), p_email) $$;
create function pg_temp.make(p_name text, p_slug text, p_year int, p_role text, p_to int) returns jsonb language plpgsql as $$
declare r jsonb;
begin
    r := public.create_officer_invite(pg_temp.year_id(p_slug, p_year), pg_temp.role_id(p_slug, p_role), pg_temp.mail(p_to));
    insert into pg_temp.links values (p_name, (r->>'id')::bigint, r->>'token')
    on conflict (name) do update set id = excluded.id, token = excluded.token;
    return r;
end $$;
create function pg_temp.id(p_name text) returns bigint language sql security definer as
$$ select id from pg_temp.links where name = p_name $$;
create function pg_temp.token(p_name text) returns text language sql security definer as
$$ select token from pg_temp.links where name = p_name $$;
create function pg_temp.invite(p_name text) returns public.officer_invites language sql security definer as
$$ select * from public.officer_invites where id = pg_temp.id(p_name) $$;
create function pg_temp.expire(p_name text) returns void language sql security definer as
$$ -- expires_at is fixed by the guard, so the test turns the guard off to move time
   alter table public.officer_invites disable trigger officer_invites_guard;
   update public.officer_invites set expires_at = now() - interval '1 second' where id = pg_temp.id(p_name);
   alter table public.officer_invites enable trigger officer_invites_guard; $$;
create function pg_temp.accept(p_name text, p_full_name text default '새 임원') returns jsonb language sql as
$$ select public.accept_officer_invite(pg_temp.token(p_name), p_full_name) $$;
create function pg_temp.preview(p_name text) returns jsonb language sql as
$$ select public.preview_officer_invite(pg_temp.token(p_name)) $$;
create function pg_temp.freeze(p_slug text, p_year int) returns void language sql security definer as $$
    insert into public.fiscal_year_closings (org_id, fiscal_year_id, closing_balance_krw, missing_evidence_count,
                                             duplicate_suspect_count, unlinked_bank_row_count, requested_by)
    select org_id, id, 0, 0, 0, 0, pg_temp.u(2) from public.fiscal_years where id = pg_temp.year_id(p_slug, p_year);
$$;
create function pg_temp.thaw(p_slug text, p_year int) returns void language sql security definer as $$
    update public.fiscal_year_closings set status = 'cancelled', cancelled_by = pg_temp.u(2), cancelled_at = now()
    where fiscal_year_id = pg_temp.year_id(p_slug, p_year) and status = 'requested';
$$;
create function pg_temp.sees(p_name text) returns boolean language sql as
$$ select exists (select 1 from public.officer_invites where id = pg_temp.id(p_name)) $$;
create function pg_temp.sees_name(p_user int) returns boolean language sql as
$$ select exists (select 1 from public.profiles where user_id = pg_temp.u(p_user)) $$;
-- the user n that get_year_invite_manager names, or null
create function pg_temp.told(p_slug text, p_year int) returns int language sql as
$$ select right(public.get_year_invite_manager(pg_temp.year_id(p_slug, p_year))::text, 12)::int $$;

-- §1 create: who, for which year and role, and what is stored
do $$
declare
    r jsonb;
    i public.officer_invites;
    q text;
begin
    -- open year: its own 학회장 only
    q := pg_temp.q_create('dept-a', 2026, '서기', pg_temp.mail(11));
    perform pg_temp.as_user(2); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(3); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(4); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(6); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(null); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select public.create_officer_invite(999999, 1, ''a@b.co'')', 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.fails(pg_temp.q_create('dept-a', 2025, '서기', 'a@b.co'), 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '총무', 'a@b.co'), 'P0001: 이미 담당 임원이 있는 역할입니다');
    perform pg_temp.fails(format('select public.create_officer_invite(%s, %s, ''a@b.co'')', pg_temp.year_id('dept-a', 2026),
                                 pg_temp.role_id('dept-b', '서기')), 'P0001: 이 조직의 역할이 아닙니다');
    foreach q in array array['', '   ', 'a', 'a@b', '@b.co', 'a b@c.co', E'a@b.co\t', 'a@@b.co', repeat('a', 250) || '@b.co'] loop
        perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '서기', q), 'P0001: 이메일 형식이 올바르지 않습니다');
    end loop;
    perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '서기', null), 'P0001: 이메일 형식이 올바르지 않습니다');

    r := pg_temp.make('sec', 'dept-a', 2026, '서기', 11);
    i := pg_temp.invite('sec');
    perform pg_temp.check(r->>'token' ~ '^[0-9a-f]{64}$', 'the token is 64 hex');
    perform pg_temp.check(i.token_hash = encode(sha256(convert_to(r->>'token', 'UTF8')), 'hex'), 'its SHA-256 is stored');
    perform pg_temp.check(i.status = 'pending' and i.created_by = pg_temp.u(1) and i.target_email = 'u11@test.local'
                          and i.expires_at = i.created_at + interval '24 hours'
                          and (r->>'expires_at')::timestamptz = i.expires_at and r->>'target_email' = i.target_email,
                          'the row and the answer');
    reset role;
    perform pg_temp.check(not exists (select 1 from public.officer_invites x where to_jsonb(x)::text like '%' || (r->>'token') || '%')
                          and not exists (select 1 from public.audit_log a where to_jsonb(a)::text like '%' || (r->>'token') || '%'),
                          'the token itself is stored nowhere');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'officer_invites' and row_id = i.id
                                  and op = 'INSERT' and actor = pg_temp.u(1) and new_row ? 'token_hash'), 'creation is logged');
    perform pg_temp.check(not exists (select 1 from public.audit_log a where table_name = 'officer_invites'
                                      and to_jsonb(a)::text like '%test.local%'), 'the log holds no e-mail address');

    -- the address is trimmed and lower-cased; one pending link per year and role
    perform pg_temp.as_user(1);
    r := public.create_officer_invite(pg_temp.year_id('dept-a', 2026), pg_temp.role_id('dept-a', '홍보'), '  Some.One@Example.ORG ');
    perform pg_temp.check(r->>'target_email' = 'some.one@example.org', 'normalized address');
    perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '서기', 'other@b.co'),
                          'P0001: 이미 대기 중인 초대가 있습니다. 취소한 뒤 다시 만들어 주세요');
    -- an expired one gives way: cancelled by the caller, logged, and the new one is pending
    perform pg_temp.make('old', 'dept-a', 2026, '복지', 12);
    perform pg_temp.expire('old');
    perform pg_temp.make('new', 'dept-a', 2026, '복지', 12);
    i := pg_temp.invite('old');
    perform pg_temp.check(i.status = 'cancelled' and i.cancelled_by = pg_temp.u(1) and i.cancelled_at is not null,
                          'the expired link is cancelled on reissue');
    perform pg_temp.check((pg_temp.invite('new')).status = 'pending', 'the new link is pending');
    reset role;
    perform pg_temp.check(not exists (select 1 from public.audit_log a where to_jsonb(a)::text like '%test.local%'
                                      and table_name = 'officer_invites'), 'nor do the update rows');

    -- an empty 학회장 seat hands the right to the 부학회장
    perform pg_temp.set_member('dept-a', 2026, 1, 'revoked');
    perform pg_temp.as_user(1); perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '학회장', 'a@b.co'),
                                                      'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(3); perform pg_temp.make('pres', 'dept-a', 2026, '학회장', 13);
    perform public.cancel_officer_invite(pg_temp.id('pres'));
    perform pg_temp.make('pp', 'dept-a', 2027, '복지', 13); -- the same for the pending year
    perform public.cancel_officer_invite(pg_temp.id('pp'));
    reset role;
    perform pg_temp.set_member('dept-a', 2026, 1, 'active');

    -- the freeze stops new links for the open year, not for the pending one
    perform pg_temp.freeze('dept-a', 2026);
    perform pg_temp.as_user(1);
    perform pg_temp.fails(pg_temp.q_create('dept-a', 2026, '학회장', 'a@b.co'), 'P0001:%');
    perform pg_temp.fails(format('select public.create_officer_invite(%s, %s, ''a@b.co'')', pg_temp.year_id('dept-a', 2026),
                                 pg_temp.role_id('dept-a', '서기')), 'P0001: 마감 요청 중에는 초대할 수 없습니다');
    perform pg_temp.make('next', 'dept-a', 2027, '학회장', 14);
    -- pending year: only the 학회장 seat of the year before
    perform pg_temp.as_user(2); perform pg_temp.fails(pg_temp.q_create('dept-a', 2027, '서기', 'a@b.co'),
                                                      'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(6); perform pg_temp.fails(pg_temp.q_create('dept-a', 2027, '서기', 'a@b.co'),
                                                      'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    reset role;
    perform pg_temp.thaw('dept-a', 2026);
    -- no earlier year and no officers: nobody
    perform pg_temp.as_user(1); perform pg_temp.fails(pg_temp.q_create('dept-d', 2026, '학회장', 'a@b.co'),
                                                      'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
end $$;

-- §2 the table itself: no direct writes, one transition per row, nothing removed
do $$
begin
    perform pg_temp.as_user(1);
    perform pg_temp.fails('insert into public.officer_invites (org_id, fiscal_year_id, role_id, token_hash, target_email, created_by)
                           values (1, 1, 1, ''x'', ''a@b.co'', pg_temp.u(1))', '42501%');
    perform pg_temp.fails('update public.officer_invites set status = ''cancelled''', '42501%');
    perform pg_temp.fails('delete from public.officer_invites', '42501%');
    perform pg_temp.fails('select private.my_invite(''x'')', '42501%');
    perform pg_temp.fails('select private.invite_manager(1)', '42501%');
    reset role;
    set local role anon;
    perform pg_temp.fails('select 1 from public.officer_invites', '42501%');
    perform pg_temp.fails('select public.preview_officer_invite(''x'')', '42501%');
    perform pg_temp.fails('select public.accept_officer_invite(''x'', ''y'')', '42501%');
    perform pg_temp.fails('select public.create_officer_invite(1, 1, ''a@b.co'')', '42501%');
    perform pg_temp.fails('select public.cancel_officer_invite(1)', '42501%');
    perform pg_temp.fails('select private.my_handover_year_ids()', '42501%');
    reset role;
    -- the guard holds even for the owner
    perform pg_temp.fails(format('update public.officer_invites set target_email = ''z@b.co'' where id = %s', pg_temp.id('sec')),
                          'P0001: 초대 기록은%');
    perform pg_temp.fails(format('update public.officer_invites set expires_at = now() + interval ''9 days'' where id = %s',
                                 pg_temp.id('sec')), 'P0001: 초대 기록은%');
    perform pg_temp.fails(format('update public.officer_invites set status = ''cancelled'', cancelled_by = pg_temp.u(1),
                                  cancelled_at = now(), role_id = %s where id = %s', pg_temp.role_id('dept-a', '총무'),
                                 pg_temp.id('sec')), 'P0001: 초대 기록은%');
    perform pg_temp.fails(format('update public.officer_invites set status = ''pending'', cancelled_by = null,
                                  cancelled_at = null where id = %s', pg_temp.id('old')), 'P0001: 초대 기록은%');
    perform pg_temp.fails(format('update public.officer_invites set status = ''accepted'', accepted_by = pg_temp.u(1),
                                  accepted_at = now(), cancelled_by = null, cancelled_at = null where id = %s',
                                 pg_temp.id('old')), 'P0001: 초대 기록은%');
    -- one pending row per year and role, whoever writes it
    perform pg_temp.fails(format('insert into public.officer_invites (org_id, fiscal_year_id, role_id, token_hash, target_email, created_by)
                                  select org_id, fiscal_year_id, role_id, ''dup'', target_email, created_by
                                  from public.officer_invites where id = %s', pg_temp.id('sec')), '23505%');
    -- status and its stamps go together
    perform pg_temp.fails(format('update public.officer_invites set status = ''accepted'' where id = %s', pg_temp.id('sec')), '23514%');
    perform pg_temp.fails(format('update public.officer_invites set status = ''cancelled'', cancelled_at = now() where id = %s',
                                 pg_temp.id('sec')), '23514%');
    perform pg_temp.fails(format('delete from public.officer_invites where id = %s', pg_temp.id('old')), 'P0001:%');
    perform pg_temp.fails('truncate public.officer_invites', 'P0001:%');
end $$;

-- §3 preview: the fields for the right person, one answer (null) for every other case
do $$
declare
    r jsonb;
begin
    perform pg_temp.as_user(11);
    r := pg_temp.preview('sec');
    perform pg_temp.check(r = jsonb_build_object('org_name', '학과 A', 'year', 2026, 'role_name', '서기',
                                                 'expires_at', (pg_temp.invite('sec')).expires_at,
                                                 'has_profile', false, 'full_name', null), 'preview: ' || r::text);
    perform pg_temp.check(public.preview_officer_invite('nope') is null and public.preview_officer_invite(null) is null
                          and public.preview_officer_invite((pg_temp.invite('sec')).token_hash) is null,
                          'an unknown token, none, or the stored hash');
    perform pg_temp.as_user(12);
    perform pg_temp.check(pg_temp.preview('sec') is null, 'another e-mail');
    perform pg_temp.check(pg_temp.preview('old') is null, 'a cancelled link');
    perform pg_temp.check(pg_temp.preview('new') is not null, 'the live link');
    reset role;
    perform pg_temp.expire('new');
    perform pg_temp.as_user(12);
    perform pg_temp.check(pg_temp.preview('new') is null, 'an expired link');
    perform pg_temp.as_user(null);
    perform pg_temp.check(pg_temp.preview('sec') is null, 'no session');
end $$;

-- §4 accept
do $$
declare
    r jsonb;
    m public.memberships;
    i public.officer_invites;
begin
    perform pg_temp.as_user(12);
    perform pg_temp.fails(format('select public.accept_officer_invite(%L, ''남'')', pg_temp.token('sec')), 'P0001: 사용할 수 없는 초대입니다');
    perform pg_temp.fails('select public.accept_officer_invite(''nope'', ''남'')', 'P0001: 사용할 수 없는 초대입니다');
    perform pg_temp.fails('select pg_temp.accept(''old'')', 'P0001: 이미 사용되었거나 취소된 초대입니다');
    perform pg_temp.fails('select pg_temp.accept(''new'')', 'P0001: 만료된 초대입니다');
    perform pg_temp.as_user(null);
    perform pg_temp.fails('select pg_temp.accept(''sec'')', 'P0001: 사용할 수 없는 초대입니다');
    -- the address must be confirmed
    perform pg_temp.as_user(1);
    perform pg_temp.make('unconfirmed', 'dept-a', 2027, '서기', 10);
    perform pg_temp.as_user(10);
    perform pg_temp.check(pg_temp.preview('unconfirmed') is null, 'unconfirmed: preview says nothing');
    perform pg_temp.fails('select pg_temp.accept(''unconfirmed'')', 'P0001: 사용할 수 없는 초대입니다');

    perform pg_temp.as_user(11);
    perform pg_temp.fails('select pg_temp.accept(''sec'', null)', 'P0001: 이름은 1~30자로 적어 주세요');
    perform pg_temp.fails('select pg_temp.accept(''sec'', ''   '')', 'P0001: 이름은 1~30자로 적어 주세요');
    perform pg_temp.fails(format('select pg_temp.accept(''sec'', %L)', repeat('가', 31)), 'P0001: 이름은 1~30자로 적어 주세요');
    reset role;
    perform pg_temp.freeze('dept-a', 2026);
    perform pg_temp.as_user(11);
    perform pg_temp.fails('select pg_temp.accept(''sec'')', 'P0001: 마감 요청 중에는 초대를 수락할 수 없습니다');
    reset role;
    perform pg_temp.thaw('dept-a', 2026);
    perform pg_temp.check(not exists (select 1 from public.profiles where user_id = pg_temp.u(11))
                          and not exists (select 1 from public.memberships where user_id = pg_temp.u(11)),
                          'refused accepts write nothing');

    perform pg_temp.as_user(11);
    r := pg_temp.accept('sec', '  ' || repeat('가', 30) || ' ');
    i := pg_temp.invite('sec');
    reset role;
    select * into m from public.memberships where id = (r->>'membership_id')::bigint;
    perform pg_temp.check(m.user_id = pg_temp.u(11) and m.fiscal_year_id = pg_temp.year_id('dept-a', 2026)
                          and m.role_id = pg_temp.role_id('dept-a', '서기') and m.status = 'active'
                          and m.appointed_via = 'consent', 'the membership');
    perform pg_temp.check(r = jsonb_build_object('membership_id', m.id, 'org_id', m.org_id, 'fiscal_year_id', m.fiscal_year_id,
                                                 'role_id', m.role_id), 'the answer');
    perform pg_temp.check((select full_name from public.profiles where user_id = pg_temp.u(11)) = repeat('가', 30), 'trimmed name');
    perform pg_temp.check(i.status = 'accepted' and i.accepted_by = pg_temp.u(11) and i.accepted_at is not null, 'the invite');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'memberships' and row_id = m.id
                                  and op = 'INSERT' and actor = pg_temp.u(11))
                          and exists (select 1 from public.audit_log where table_name = 'officer_invites' and row_id = i.id
                                      and op = 'UPDATE' and new_row->>'status' = 'accepted'), 'both are logged');
    -- once only
    perform pg_temp.as_user(11);
    perform pg_temp.fails('select pg_temp.accept(''sec'')', 'P0001: 이미 사용되었거나 취소된 초대입니다');
    perform pg_temp.check(pg_temp.preview('sec') is null, 'a used link previews nothing');
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('sec')), 'P0001: 취소할 수 있는 초대가 없습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('sec')), 'P0001: 대기 중인 초대만 취소할 수 있습니다');

    -- one role a year, by invite (the operator may still give a second one)
    perform pg_temp.as_user(1);
    perform pg_temp.make('twice', 'dept-a', 2026, '복지', 11);
    perform pg_temp.as_user(11);
    perform pg_temp.check((pg_temp.preview('twice'))->>'has_profile' = 'true', 'preview knows the profile');
    perform pg_temp.fails('select pg_temp.accept(''twice'')', 'P0001: 이 연도에 이미 맡은 역할이 있습니다');
    -- the role was filled meanwhile
    perform pg_temp.as_user(1);
    perform public.cancel_officer_invite(pg_temp.id('twice'));
    perform pg_temp.make('taken', 'dept-a', 2026, '복지', 12);
    reset role;
    perform pg_temp.add_member('dept-a', 2026, '복지', 15);
    perform pg_temp.as_user(12);
    perform pg_temp.fails('select pg_temp.accept(''taken'')', 'P0001: 이미 담당 임원이 있는 역할입니다');

    -- an existing name stays; an empty p_full_name is fine then; another year's role is no obstacle
    perform pg_temp.as_user(1);
    perform pg_temp.make('again', 'dept-a', 2027, '홍보', 2);
    perform pg_temp.as_user(2);
    perform pg_temp.check((pg_temp.preview('again'))->>'full_name' = '임원2', 'preview shows my own name');
    perform pg_temp.accept('again', '');
    perform pg_temp.check((select full_name from public.profiles where user_id = pg_temp.u(2)) = '임원2', 'the name is kept');

    -- pending year, accepted during the freeze of the year before; the new officer reads their own year
    reset role;
    perform pg_temp.freeze('dept-a', 2026);
    perform pg_temp.as_user(14);
    perform pg_temp.accept('next', '차기 학회장');
    perform pg_temp.check(exists (select 1 from public.fiscal_years where id = pg_temp.year_id('dept-a', 2027))
                          and pg_temp.sees('next'), 'the new officer reads the year and the invite');
    reset role;
    perform pg_temp.thaw('dept-a', 2026);
end $$;

-- §5 cancel: the manager, or the creator while still an officer of the managing year
do $$
declare
    i public.officer_invites;
begin
    perform pg_temp.as_user(1);
    perform pg_temp.make('c1', 'dept-a', 2027, '복지', 16);
    perform pg_temp.make('c2', 'dept-a', 2027, '부학회장', 17);
    foreach i.id in array array[2, 3, 4, 6, 14] loop
        perform pg_temp.as_user(i.id::int);
        perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('c1')), 'P0001: 취소할 수 있는 초대가 없습니다');
    end loop;
    perform pg_temp.as_user(null);
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('c1')), 'P0001: 취소할 수 있는 초대가 없습니다');
    perform pg_temp.as_user(1);
    perform pg_temp.fails('select public.cancel_officer_invite(999999)', 'P0001: 취소할 수 있는 초대가 없습니다');
    perform pg_temp.fails('select public.cancel_officer_invite(null)', 'P0001: 취소할 수 있는 초대가 없습니다');

    -- the creator moved to another seat: still an officer of the managing year, so still theirs to cancel
    reset role;
    perform pg_temp.set_member('dept-a', 2026, 3, 'revoked');
    update public.memberships set role_id = pg_temp.role_id('dept-a', '부학회장')
    where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and user_id = pg_temp.u(1);
    perform pg_temp.add_member('dept-a', 2026, '학회장', 18);
    -- the maker no longer manages the year: the link is dead, though still pending
    perform pg_temp.as_user(16);
    perform pg_temp.check(pg_temp.preview('c1') is null, 'maker lost the seat: preview says nothing');
    perform pg_temp.fails('select pg_temp.accept(''c1'')', 'P0001: 초대를 보낸 사람의 권한이 바뀌었습니다%');
    perform pg_temp.check((pg_temp.invite('c1')).status = 'pending', 'still pending');
    perform pg_temp.as_user(1);
    perform public.cancel_officer_invite(pg_temp.id('c1'));
    i := pg_temp.invite('c1');
    perform pg_temp.check(i.status = 'cancelled' and i.cancelled_by = pg_temp.u(1), 'the creator cancels');
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('c1')), 'P0001: 대기 중인 초대만 취소할 수 있습니다');
    -- the creator left: not theirs any more; the present 학회장 may
    reset role;
    perform pg_temp.set_member('dept-a', 2026, 1, 'revoked');
    perform pg_temp.as_user(1);
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('c2')), 'P0001: 취소할 수 있는 초대가 없습니다');
    perform pg_temp.as_user(18);
    perform public.cancel_officer_invite(pg_temp.id('c2'));
    perform pg_temp.check((pg_temp.invite('c2')).cancelled_by = pg_temp.u(18), 'the 학회장 cancels');
    reset role;
    delete from public.memberships where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and user_id = pg_temp.u(18);
    update public.memberships set status = 'active', revoked_at = null, revoked_reason = '', role_id = pg_temp.role_id('dept-a', '학회장')
    where fiscal_year_id = pg_temp.year_id('dept-a', 2026) and user_id = pg_temp.u(1);
    perform pg_temp.set_member('dept-a', 2026, 3, 'active');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'memberships' and op = 'UPDATE'
                                  and old_row->>'status' = 'active' and new_row->>'status' = 'revoked'), 'a revocation is logged');
end $$;

-- §6 who sees what while 2027 is pending, and after it opens
do $$
declare
    n int;
begin
    foreach n in array array[1, 2, 3, 14] loop
        perform pg_temp.as_user(n);
        perform pg_temp.check(pg_temp.sees('next') and pg_temp.sees('c2') and pg_temp.sees('sec'),
                              format('officers of 2026/2027 see both years'' invites (%s)', n));
    end loop;
    perform pg_temp.as_user(6);
    perform pg_temp.check(pg_temp.sees('next'), 'an operator-registered 2027 officer sees 2027 invites');
    foreach n in array array[4, 7, 12, 20] loop
        perform pg_temp.as_user(n);
        perform pg_temp.check((select count(*) from public.officer_invites) = 0, format('no invites for user %s', n));
    end loop;
    perform pg_temp.as_user(null);
    perform pg_temp.check((select count(*) from public.officer_invites) = 0, 'no session, no invites');

    -- who manages the invites: told to the officers of the year, and of the year before while 2027 is pending
    foreach n in array array[1, 2, 3, 14, 6] loop
        perform pg_temp.as_user(n);
        perform pg_temp.check(pg_temp.told('dept-a', 2027) = 1, format('the 2026 학회장 manages 2027 (told to %s)', n));
        perform pg_temp.check(pg_temp.told('dept-a', 2026) = 1, format('and 2026 (told to %s)', n));
    end loop;
    foreach n in array array[4, 7, 12, 20, null] loop
        perform pg_temp.as_user(n);
        perform pg_temp.check(pg_temp.told('dept-a', 2027) is null and pg_temp.told('dept-a', 2026) is null,
                              format('nothing is told to user %s', n));
    end loop;
    perform pg_temp.as_user(1);
    perform pg_temp.check(pg_temp.told('dept-b', 2026) is null and public.get_year_invite_manager(999999) is null
                          and public.get_year_invite_manager(null) is null,
                          'another organization''s year answers like one that does not exist');
    perform pg_temp.check(pg_temp.told('dept-a', 2025) is null, 'nobody manages a closed year');
    reset role;
    set local role anon;
    perform pg_temp.fails(format('select public.get_year_invite_manager(%s)', pg_temp.year_id('dept-a', 2027)), '42501%');

    -- invite acceptees of the pending year are named to the year before; nothing else of that year opens
    perform pg_temp.as_user(3);
    perform pg_temp.check(pg_temp.sees_name(14), 'the accepted next 학회장 has a name');
    perform pg_temp.check(not pg_temp.sees_name(6), 'an operator-registered next officer stays unnamed');
    perform pg_temp.check(not exists (select 1 from public.fiscal_years where id = pg_temp.year_id('dept-a', 2027))
                          and not exists (select 1 from public.memberships where fiscal_year_id = pg_temp.year_id('dept-a', 2027)),
                          'the pending year and its memberships stay closed');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'officer_invites' and row_id = pg_temp.id('next')),
                          'the invite history follows the invite');
    perform pg_temp.check(not exists (select 1 from public.audit_log where table_name = 'memberships'
                                      and new_row->>'user_id' = pg_temp.u(14)::text), 'the membership history does not');
    perform pg_temp.check(exists (select 1 from public.audit_log where table_name = 'memberships'
                                  and new_row->>'user_id' = pg_temp.u(11)::text), 'memberships of a readable year have history');
    perform pg_temp.as_user(4);
    perform pg_temp.check(not pg_temp.sees_name(14) and not pg_temp.sees_name(11)
                          and not exists (select 1 from public.audit_log a where a.table_name in ('officer_invites', 'memberships')
                                          and (a.new_row->>'org_id')::bigint <> (select org_id from public.fiscal_years
                                                                                 where id = pg_temp.year_id('dept-b', 2026))),
                          'another organization sees none of it');

    -- a revoked officer of the year before has none of it
    reset role;
    perform pg_temp.set_member('dept-a', 2026, 3, 'revoked');
    perform pg_temp.as_user(3);
    perform pg_temp.check((select count(*) from public.officer_invites) = 0 and not pg_temp.sees_name(14), 'revoked: nothing');
    reset role;
    perform pg_temp.set_member('dept-a', 2026, 3, 'active');

    -- 2027 opens: the 2026 officers lose the sight of it
    reset role;
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2026);
    update public.fiscal_years set status = 'open' where id = pg_temp.year_id('dept-a', 2027);
    foreach n in array array[1, 2, 3] loop
        perform pg_temp.as_user(n);
        -- user 2 accepted a 2027 invite in §4, so 2 keeps reading 2027 as its officer
        perform pg_temp.check(pg_temp.sees('next') = (n = 2), format('after 2027 opened (user %s)', n));
        perform pg_temp.check(pg_temp.sees_name(14) = (n = 2), format('acceptee name after 2027 opened (user %s)', n));
        perform pg_temp.check(pg_temp.sees('sec'), 'their own year''s invites stay');
        perform pg_temp.check(pg_temp.told('dept-a', 2027) is not distinct from case when n = 2 then 14 end,
                              format('who manages 2027 is told to its own officers only (user %s)', n));
    end loop;
    -- and its own 학회장 manages it now
    perform pg_temp.as_user(1); perform pg_temp.fails(pg_temp.q_create('dept-a', 2027, '서기', 'a@b.co'),
                                                      'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(14); perform pg_temp.make('own', 'dept-a', 2027, '복지', 19);
    -- a link for a year that closed cannot be used or cancelled
    reset role;
    update public.fiscal_years set status = 'closed', closed_at = now() where id = pg_temp.year_id('dept-a', 2027);
    perform pg_temp.as_user(19);
    perform pg_temp.check(pg_temp.preview('own') is null, 'closed year: preview says nothing');
    perform pg_temp.fails('select pg_temp.accept(''own'')', 'P0001: 마감된 연도의 초대는 수락할 수 없습니다');
    perform pg_temp.as_user(14);
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('own')), 'P0001: 취소할 수 있는 초대가 없습니다');
end $$;

-- §7 an open year with both seats empty: the 학회장 of the year before stands in until one is filled
do $$
declare
    q text := pg_temp.q_create('dept-c', 2026, '서기', 'a@b.co');
begin
    perform pg_temp.as_user(8); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(7);
    perform pg_temp.make('boot', 'dept-c', 2026, '총무', 9);
    perform pg_temp.make('boot2', 'dept-c', 2026, '서기', 16);
    perform pg_temp.check(pg_temp.sees('boot'), 'the stand-in sees what they sent');
    perform public.cancel_officer_invite(pg_temp.id('boot2'));
    perform pg_temp.check(not exists (select 1 from public.fiscal_years where id = pg_temp.year_id('dept-c', 2026)),
                          'the year itself stays closed to the stand-in');
    perform pg_temp.as_user(8);
    perform pg_temp.check(not pg_temp.sees('boot'), 'only the stand-in, not the other officers of that year');
    perform pg_temp.check(pg_temp.told('dept-c', 2026) is null, 'nor are they told who it is');
    perform pg_temp.as_user(7);
    perform pg_temp.check(pg_temp.told('dept-c', 2026) = 7, 'the stand-in is');

    -- a 총무 does not end it; the accepted name shows
    perform pg_temp.as_user(9); perform pg_temp.accept('boot', '올해 총무');
    perform pg_temp.as_user(9); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.as_user(7);
    perform pg_temp.check(pg_temp.sees('boot') and pg_temp.sees_name(9), 'still standing in after the 총무 joined');
    -- the stand-in's own 학회장 seat empties: the 부학회장 of that year stands in
    reset role;
    perform pg_temp.set_member('dept-c', 2025, 7, 'revoked');
    perform pg_temp.as_user(8);
    perform pg_temp.make('boot3', 'dept-c', 2026, '학회장', 17);
    perform pg_temp.as_user(7); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    reset role;
    perform pg_temp.set_member('dept-c', 2025, 7, 'active');
    perform pg_temp.as_user(17);
    perform pg_temp.check(pg_temp.preview('boot3') is null, 'the 부학회장''s turn is over: preview says nothing');
    perform pg_temp.fails('select pg_temp.accept(''boot3'')', 'P0001: 초대를 보낸 사람의 권한이 바뀌었습니다%');
    perform pg_temp.as_user(7);
    perform pg_temp.make('boot4', 'dept-c', 2026, '홍보', 18);

    -- the new 학회장 accepts (the 부학회장 stands in again, so that link works again): the exception is over
    reset role;
    perform pg_temp.set_member('dept-c', 2025, 7, 'revoked');
    perform pg_temp.as_user(17); perform pg_temp.accept('boot3', '올해 학회장');
    reset role;
    perform pg_temp.set_member('dept-c', 2025, 7, 'active');
    perform pg_temp.as_user(7);
    perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.check(not pg_temp.sees('boot') and not pg_temp.sees('boot3') and not pg_temp.sees_name(9)
                          and not pg_temp.sees_name(17), 'nothing of the year remains visible');
    perform pg_temp.fails(format('select public.cancel_officer_invite(%s)', pg_temp.id('boot4')), 'P0001: 취소할 수 있는 초대가 없습니다');
    perform pg_temp.as_user(18);
    perform pg_temp.fails('select pg_temp.accept(''boot4'')', 'P0001: 초대를 보낸 사람의 권한이 바뀌었습니다%');
    perform pg_temp.as_user(17);
    perform public.cancel_officer_invite(pg_temp.id('boot4'));

    -- a 부학회장 alone ends it too
    reset role;
    perform pg_temp.set_member('dept-c', 2026, 17, 'revoked');
    perform pg_temp.as_user(7); perform pg_temp.make('boot5', 'dept-c', 2026, '홍보', 18);
    reset role;
    perform pg_temp.add_member('dept-c', 2026, '부학회장', 19);
    perform pg_temp.as_user(7); perform pg_temp.fails(q, 'P0001: 이 연도의 임원을 초대할 권한이 없습니다');
    perform pg_temp.check(not pg_temp.sees('boot5'), 'the 부학회장 seat ends it');
    perform pg_temp.as_user(18);
    perform pg_temp.check(pg_temp.preview('boot5') is null, 'and the stand-in''s link with it');
    perform pg_temp.fails('select pg_temp.accept(''boot5'')', 'P0001: 초대를 보낸 사람의 권한이 바뀌었습니다%');
    -- nobody manages the year at all: still dead
    reset role;
    perform pg_temp.set_member('dept-c', 2026, 19, 'revoked');
    perform pg_temp.set_member('dept-c', 2025, 7, 'revoked');
    perform pg_temp.set_member('dept-c', 2025, 8, 'revoked');
    perform pg_temp.as_user(18);
    perform pg_temp.check(pg_temp.preview('boot5') is null, 'no manager: preview says nothing');
    perform pg_temp.fails('select pg_temp.accept(''boot5'')', 'P0001: 초대를 보낸 사람의 권한이 바뀌었습니다%');
end $$;

reset role;
select 'officer_invites: all checks passed' as result;
