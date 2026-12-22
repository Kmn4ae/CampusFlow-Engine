-- 7-1: one-time officer invite links (create, cancel, preview, accept).
-- A link is a 64-hex token; only its SHA-256 is stored. It works once, for 24 hours, for one confirmed e-mail,
-- and only while whoever made it still manages that year's invites.
-- Who manages a year's invites (private.invite_manager):
--   pending year: the 학회장 seat (부학회장 when empty) of the year before;
--   open year: that year's own seat, and only when both its seats are empty, the seat of the year before.
-- Concurrent office stays allowed for operator registration; only an invite refuses a second role in a year.
-- Lock order wherever both are taken: fiscal year, then invite.
-- Run after 20261226. Do not run earlier migrations again (shares_org_with and the audit_log policy would revert).
begin;

create table if not exists public.officer_invites (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    role_id bigint not null,
    token_hash text not null unique,
    target_email text not null check (target_email = lower(btrim(target_email)) and char_length(target_email) <= 254
                                      and target_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
    status text not null default 'pending' check (status in ('pending', 'accepted', 'cancelled')),
    expires_at timestamptz not null default (now() + interval '24 hours'),
    created_by uuid not null references auth.users(id),
    created_at timestamptz not null default now(),
    accepted_by uuid references auth.users(id),
    accepted_at timestamptz,
    cancelled_by uuid references auth.users(id),
    cancelled_at timestamptz,
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, role_id) references public.org_roles(org_id, id),
    check ((status = 'accepted') = (accepted_by is not null) and (accepted_by is null) = (accepted_at is null)),
    check ((status = 'cancelled') = (cancelled_by is not null) and (cancelled_by is null) = (cancelled_at is null))
);
create unique index if not exists officer_invites_one_pending
    on public.officer_invites (fiscal_year_id, role_id) where status = 'pending';

alter table public.officer_invites enable row level security;
revoke all on public.officer_invites from anon;
revoke insert, update, delete, truncate, references, trigger on public.officer_invites from authenticated;
grant select on public.officer_invites to authenticated;

-- The one change a row allows: pending to accepted or cancelled, once, nothing else touched
create or replace function private.guard_officer_invite()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if old.status <> 'pending' or new.status = 'pending'
       or to_jsonb(new) - array['status', 'accepted_by', 'accepted_at', 'cancelled_by', 'cancelled_at']
          is distinct from to_jsonb(old) - array['status', 'accepted_by', 'accepted_at', 'cancelled_by', 'cancelled_at'] then
        raise exception '초대 기록은 대기 중인 초대를 한 번 수락하거나 취소하는 것 외에는 수정할 수 없습니다';
    end if;
    return new;
end;
$$;

-- The log is append-only for good, so it never takes the invited e-mail address
create or replace function private.write_officer_invite_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
    values (tg_table_name, new.id, tg_op, case when tg_op = 'UPDATE' then to_jsonb(old) - 'target_email' end,
            to_jsonb(new) - 'target_email', auth.uid());
    return null;
end;
$$;

drop trigger if exists officer_invites_guard on public.officer_invites;
create trigger officer_invites_guard before update on public.officer_invites
    for each row execute function private.guard_officer_invite();
drop trigger if exists officer_invites_no_delete on public.officer_invites;
create trigger officer_invites_no_delete before delete on public.officer_invites
    for each row execute function private.forbid_change();
drop trigger if exists officer_invites_no_truncate on public.officer_invites;
create trigger officer_invites_no_truncate before truncate on public.officer_invites
    for each statement execute function private.forbid_change();
drop trigger if exists officer_invites_audit on public.officer_invites;
create trigger officer_invites_audit after insert or update on public.officer_invites
    for each row execute function private.write_officer_invite_audit();
drop trigger if exists memberships_audit on public.memberships;
create trigger memberships_audit after insert or update on public.memberships
    for each row execute function private.write_audit_log();

-- Who may create invites for a year and cancel any of them; null = nobody (also for a closed or unknown year)
create or replace function private.invite_manager(p_year bigint)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
    select case y.status
               when 'pending' then coalesce(private.seat_holder(prior.id, 'approve'), private.seat_holder(prior.id, 'proxy'))
               when 'open' then coalesce(private.seat_holder(y.id, 'approve'), private.seat_holder(y.id, 'proxy'),
                                         private.seat_holder(prior.id, 'approve'), private.seat_holder(prior.id, 'proxy'))
           end
    from public.fiscal_years y
    left join public.fiscal_years prior
        on prior.org_id = y.org_id and prior.year = y.year - 1 and prior.status in ('open', 'closed')
    where y.id = p_year;
$$;

-- Later years whose invites the caller handles from the year before: a pending next year (any active officer),
-- or an open one whose own seats are both empty (the manager only). Invite rows and accepted names only:
-- the year, its memberships and its ledger stay closed to them.
create or replace function private.my_handover_year_ids()
returns setof bigint
language sql
stable
security definer
set search_path = ''
as $$
    select nxt.id
    from public.fiscal_years nxt
    join public.fiscal_years prior
        on prior.org_id = nxt.org_id and prior.year = nxt.year - 1 and prior.status in ('open', 'closed')
    join public.memberships m on m.fiscal_year_id = prior.id and m.status = 'active'
    where m.user_id = (select auth.uid())
      and (nxt.status = 'pending' or (nxt.status = 'open' and private.invite_manager(nxt.id) = m.user_id));
$$;

-- The invite that both this token and the caller's confirmed e-mail fit; a row of nulls for every other case
create or replace function private.my_invite(p_token text)
returns public.officer_invites
language sql
stable
security definer
set search_path = ''
as $$
    select i.*
    from public.officer_invites i
    join auth.users u
        on u.id = (select auth.uid()) and u.email_confirmed_at is not null and lower(btrim(u.email)) = i.target_email
    where i.token_hash = pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8')), 'hex');
$$;

-- Names: as before, plus the people who accepted an invite the caller handles
create or replace function private.shares_org_with(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select p_user = (select auth.uid())
        or exists (
            select 1
            from public.memberships other
            where other.user_id = p_user
              and private.can_read_year(other.fiscal_year_id)
        )
        or exists (
            select 1
            from public.officer_invites i
            where i.accepted_by = p_user
              and i.fiscal_year_id in (select private.my_handover_year_ids())
        );
$$;

drop policy if exists "readers_read_officer_invites" on public.officer_invites;
create policy "readers_read_officer_invites"
    on public.officer_invites for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids())
           or fiscal_year_id in (select private.my_handover_year_ids()));

create or replace function public.create_officer_invite(p_year bigint, p_role_id bigint, p_target_email text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    y public.fiscal_years;
    v_email text := lower(btrim(p_target_email));
    v_token text;
    i public.officer_invites;
begin
    -- checked before the lock (a stranger takes none) and again after it (the year may have changed meanwhile)
    if v_uid is null or v_uid is distinct from private.invite_manager(p_year) then
        raise exception '이 연도의 임원을 초대할 권한이 없습니다';
    end if;
    select * into y from public.fiscal_years where id = p_year for no key update;
    if v_uid is distinct from private.invite_manager(p_year) then
        raise exception '이 연도의 임원을 초대할 권한이 없습니다';
    end if;
    if exists (select 1 from public.fiscal_year_closings c where c.fiscal_year_id = p_year and c.status = 'requested') then
        raise exception '마감 요청 중에는 초대할 수 없습니다';
    end if;
    if v_email is null or char_length(v_email) > 254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
        raise exception '이메일 형식이 올바르지 않습니다';
    end if;
    if not exists (select 1 from public.org_roles r where r.id = p_role_id and r.org_id = y.org_id) then
        raise exception '이 조직의 역할이 아닙니다';
    end if;
    if exists (select 1 from public.memberships m
               where m.fiscal_year_id = p_year and m.role_id = p_role_id and m.status = 'active') then
        raise exception '이미 담당 임원이 있는 역할입니다';
    end if;
    update public.officer_invites
    set status = 'cancelled', cancelled_by = v_uid, cancelled_at = now()
    where fiscal_year_id = p_year and role_id = p_role_id and status = 'pending' and expires_at <= now();
    if exists (select 1 from public.officer_invites o
               where o.fiscal_year_id = p_year and o.role_id = p_role_id and o.status = 'pending') then
        raise exception '이미 대기 중인 초대가 있습니다. 취소한 뒤 다시 만들어 주세요';
    end if;

    v_token := replace(pg_catalog.gen_random_uuid()::text, '-', '') || replace(pg_catalog.gen_random_uuid()::text, '-', '');
    insert into public.officer_invites (org_id, fiscal_year_id, role_id, token_hash, target_email, created_by)
    values (y.org_id, p_year, p_role_id,
            pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(v_token, 'UTF8')), 'hex'), v_email, v_uid)
    returning * into i;
    -- the only time the token leaves the database
    return jsonb_build_object('id', i.id, 'token', v_token, 'expires_at', i.expires_at, 'target_email', i.target_email);
end;
$$;

create or replace function public.cancel_officer_invite(p_invite_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    i public.officer_invites;
    y public.fiscal_years;
begin
    select * into i from public.officer_invites where id = p_invite_id;
    select * into y from public.fiscal_years where id = i.fiscal_year_id;
    -- the manager, or the creator while still an officer of the year that manages it (itself when open, else the one before)
    if v_uid is null or i.id is null or not (
           coalesce(v_uid = private.invite_manager(i.fiscal_year_id), false)
           or (v_uid = i.created_by and exists (
                   select 1
                   from public.memberships m
                   join public.fiscal_years base on base.id = m.fiscal_year_id
                   where m.user_id = v_uid and m.status = 'active' and base.org_id = y.org_id
                     and base.year = case y.status when 'open' then y.year when 'pending' then y.year - 1 end))) then
        raise exception '취소할 수 있는 초대가 없습니다';
    end if;
    update public.officer_invites
    set status = 'cancelled', cancelled_by = v_uid, cancelled_at = now()
    where id = p_invite_id and status = 'pending';
    if not found then
        raise exception '대기 중인 초대만 취소할 수 있습니다';
    end if;
end;
$$;

-- What the accept screen needs. NULL when the link itself is no good for this caller: unknown, expired, cancelled,
-- used, another or unconfirmed e-mail, closed year, a maker who no longer manages the year (one answer, so nothing
-- is learned from it).
-- A preview is no promise: a freeze, a filled role or a role the caller already holds is refused by accept.
create or replace function public.preview_officer_invite(p_token text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select jsonb_build_object('org_name', o.name, 'year', y.year, 'role_name', r.name, 'expires_at', i.expires_at,
                              'has_profile', p.user_id is not null, 'full_name', p.full_name)
    from private.my_invite(p_token) i
    join public.fiscal_years y on y.id = i.fiscal_year_id
    join public.organizations o on o.id = i.org_id
    join public.org_roles r on r.id = i.role_id
    left join public.profiles p on p.user_id = (select auth.uid())
    where i.status = 'pending' and i.expires_at > now() and private.invite_manager(y.id) = i.created_by;
$$;

-- Reasons are named only after the token and the confirmed e-mail have both matched
create or replace function public.accept_officer_invite(p_token text, p_full_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    y public.fiscal_years;
    i public.officer_invites;
    v_name text := btrim(p_full_name);
    v_membership bigint;
begin
    i := private.my_invite(p_token);
    if i.id is null then
        raise exception '사용할 수 없는 초대입니다';
    end if;
    select * into y from public.fiscal_years where id = i.fiscal_year_id for no key update;
    select * into i from public.officer_invites where id = i.id for update;
    if i.status <> 'pending' then
        raise exception '이미 사용되었거나 취소된 초대입니다';
    end if;
    if i.expires_at <= now() then
        raise exception '만료된 초대입니다';
    end if;
    if y.status not in ('open', 'pending') then
        raise exception '마감된 연도의 초대는 수락할 수 없습니다';
    end if;
    if exists (select 1 from public.fiscal_year_closings c where c.fiscal_year_id = y.id and c.status = 'requested') then
        raise exception '마감 요청 중에는 초대를 수락할 수 없습니다';
    end if;
    -- a link does not outlive its maker's authority (removed from office, or a stand-in whose turn is over)
    if private.invite_manager(y.id) is distinct from i.created_by then
        raise exception '초대를 보낸 사람의 권한이 바뀌었습니다. 새 초대를 받아 주세요';
    end if;
    if exists (select 1 from public.memberships m
               where m.fiscal_year_id = y.id and m.role_id = i.role_id and m.status = 'active') then
        raise exception '이미 담당 임원이 있는 역할입니다';
    end if;
    if exists (select 1 from public.memberships m
               where m.fiscal_year_id = y.id and m.user_id = v_uid and m.status = 'active') then
        raise exception '이 연도에 이미 맡은 역할이 있습니다';
    end if;
    -- an existing name is kept as it is; p_full_name only fills a missing profile
    if not exists (select 1 from public.profiles p where p.user_id = v_uid) then
        if v_name is null or char_length(v_name) not between 1 and 30 then
            raise exception '이름은 1~30자로 적어 주세요';
        end if;
        insert into public.profiles (user_id, full_name) values (v_uid, v_name) on conflict (user_id) do nothing;
    end if;
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, status, appointed_via)
    values (i.org_id, y.id, i.role_id, v_uid, 'active', 'consent')
    returning id into v_membership;
    update public.officer_invites
    set status = 'accepted', accepted_by = v_uid, accepted_at = now()
    where id = i.id;
    return jsonb_build_object('membership_id', v_membership, 'org_id', i.org_id, 'fiscal_year_id', y.id, 'role_id', i.role_id);
end;
$$;

revoke all on function private.guard_officer_invite() from public, anon, authenticated;
revoke all on function private.write_officer_invite_audit() from public, anon, authenticated;
revoke all on function private.invite_manager(bigint) from public, anon, authenticated;
revoke all on function private.my_invite(text) from public, anon, authenticated;
revoke all on function private.my_handover_year_ids() from public, anon;
grant execute on function private.my_handover_year_ids() to authenticated, service_role;
revoke all on function public.create_officer_invite(bigint, bigint, text) from public, anon;
revoke all on function public.cancel_officer_invite(bigint) from public, anon;
revoke all on function public.preview_officer_invite(text) from public, anon;
revoke all on function public.accept_officer_invite(text, text) from public, anon;
grant execute on function public.create_officer_invite(bigint, bigint, text) to authenticated;
grant execute on function public.cancel_officer_invite(bigint) to authenticated;
grant execute on function public.preview_officer_invite(text) to authenticated;
grant execute on function public.accept_officer_invite(text, text) to authenticated;

-- History follows the row it describes: add the officer_invites and memberships branches
drop policy if exists "readers_read_audit_log" on public.audit_log;
create policy "readers_read_audit_log"
    on public.audit_log for select to authenticated
    using (case table_name
               when 'transactions' then exists (select 1 from public.transactions t where t.id = row_id)
               when 'categories' then exists (select 1 from public.categories c where c.id = row_id)
               when 'events' then exists (select 1 from public.events e where e.id = row_id)
               when 'students' then exists (select 1 from public.students s where s.id = row_id)
               when 'cohort_fees' then exists (select 1 from public.cohort_fees f where f.id = row_id)
               when 'student_payments' then
                   (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
                   and (audit_log.transaction_id is null
                        or exists (select 1 from public.transactions t where t.id = audit_log.transaction_id))
               when 'bank_rows' then (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
               when 'event_fees' then exists (select 1 from public.event_fees f where f.id = row_id)
               when 'event_participants' then
                   (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
               when 'event_payments' then
                   (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
                   and exists (select 1 from public.transactions t where t.id = audit_log.transaction_id)
               when 'fee_policies' then exists (select 1 from public.fee_policies f where f.id = row_id)
               when 'student_refunds' then
                   (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
                   and exists (select 1 from public.transactions t where t.id = audit_log.transaction_id)
               when 'transaction_evidences' then
                   (coalesce(new_row, old_row)->>'org_id')::bigint in (select private.my_roster_org_ids())
                   and exists (select 1 from public.transactions t where t.id = audit_log.transaction_id)
               when 'fiscal_year_closings' then exists (select 1 from public.fiscal_year_closings c where c.id = row_id)
               when 'public_settlement_snapshots' then
                   exists (select 1 from public.public_settlement_snapshots s where s.seq = row_id)
               when 'budgets' then exists (select 1 from public.budgets b where b.id = row_id)
               when 'budget_lines' then exists (select 1 from public.budget_lines l where l.id = row_id)
               when 'officer_invites' then exists (select 1 from public.officer_invites i where i.id = row_id)
               when 'memberships' then exists (select 1 from public.memberships m where m.id = row_id)
               else false
           end);

commit;
