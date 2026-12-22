-- 7-2: officers who leave before the year ends.
--   resign_membership: an officer gives up one of their own seats.
--   request_, cancel_ and approve_membership_removal: two officers remove a third; one asks, another approves.
-- Rules (decided 2026-12-23):
--   * Two people stay two people: an officer who leaves takes their open requests with them, and an approval checks that
--     the requester is still in office.
--   * Only the requester withdraws a request, never the target. Any other officer may once the requester is out of office.
--   * A resignation is refused when it leaves the year without an officer, or without anyone who may invite a successor.
--     A removal is not: a 학회장 who keeps the 부학회장 seat empty could not be removed otherwise.
--   * Whoever was removed from a year does not manage its invites from the year before (private.invite_manager).
-- A seat that empties this way can be filled again with create_officer_invite.
-- Also here: request_fiscal_year_close and upsert_budget_draft look at the seat again once they hold the year row, as
-- approve_budget does.
-- Lock order: fiscal year, then membership_removals and memberships.
-- Run after 20261228. Do not run earlier migrations again (invite_manager, request_fiscal_year_close,
-- upsert_budget_draft and the audit_log policy would revert). Safe to rerun.
begin;

create table if not exists public.membership_removals (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    target_membership_id bigint not null references public.memberships(id),
    target_user_id uuid not null references auth.users(id),
    reason text not null check (btrim(reason) <> '' and char_length(reason) <= 500),
    status text not null default 'requested' check (status in ('requested', 'approved', 'cancelled')),
    requested_by uuid not null references auth.users(id),
    requested_at timestamptz not null default now(),
    approved_by uuid references auth.users(id),
    approved_at timestamptz,
    cancelled_by uuid references auth.users(id),
    cancelled_at timestamptz,
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    -- three people: who asks, who approves, who is removed
    check (requested_by <> target_user_id),
    check ((status = 'approved') = (approved_by is not null) and (approved_by is null) = (approved_at is null)),
    check (status <> 'approved' or (approved_by <> requested_by and approved_by <> target_user_id)),
    check ((status = 'cancelled') = (cancelled_by is not null) and (cancelled_by is null) = (cancelled_at is null))
);
create unique index if not exists membership_removals_one_requested
    on public.membership_removals (target_membership_id) where status = 'requested';

alter table public.membership_removals enable row level security;
revoke all on public.membership_removals from anon;
revoke insert, update, delete, truncate, references, trigger on public.membership_removals from authenticated;
grant select on public.membership_removals to authenticated;

-- The one change a row allows: requested to approved or cancelled, once, nothing else touched
create or replace function private.guard_membership_removal()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if old.status <> 'requested' or new.status = 'requested'
       or to_jsonb(new) - array['status', 'approved_by', 'approved_at', 'cancelled_by', 'cancelled_at']
          is distinct from to_jsonb(old) - array['status', 'approved_by', 'approved_at', 'cancelled_by', 'cancelled_at'] then
        raise exception '해임 기록은 진행 중인 요청을 한 번 승인하거나 철회하는 것 외에는 수정할 수 없습니다';
    end if;
    return new;
end;
$$;

drop trigger if exists membership_removals_guard on public.membership_removals;
create trigger membership_removals_guard before update on public.membership_removals
    for each row execute function private.guard_membership_removal();
drop trigger if exists membership_removals_no_delete on public.membership_removals;
create trigger membership_removals_no_delete before delete on public.membership_removals
    for each row execute function private.forbid_change();
drop trigger if exists membership_removals_no_truncate on public.membership_removals;
create trigger membership_removals_no_truncate before truncate on public.membership_removals
    for each statement execute function private.forbid_change();
drop trigger if exists membership_removals_audit on public.membership_removals;
create trigger membership_removals_audit after insert or update on public.membership_removals
    for each row execute function private.write_audit_log();

drop policy if exists "readers_read_membership_removals" on public.membership_removals;
create policy "readers_read_membership_removals"
    on public.membership_removals for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

-- Who may create invites for a year and cancel any of them; null = nobody (also for a closed or unknown year).
-- The year before stands in without whoever was removed from this year, or they could invite themselves back.
create or replace function private.invite_manager(p_year bigint)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
    select coalesce(
        case when y.status = 'open' then coalesce(private.seat_holder(y.id, 'approve'), private.seat_holder(y.id, 'proxy')) end,
        (select h.user_id
         from (values (1, private.seat_holder(prior.id, 'approve')), (2, private.seat_holder(prior.id, 'proxy'))) h(ord, user_id)
         where y.status in ('open', 'pending') and h.user_id is not null
           and not exists (select 1 from public.membership_removals r
                           where r.fiscal_year_id = y.id and r.target_user_id = h.user_id and r.status = 'approved')
         order by h.ord
         limit 1))
    from public.fiscal_years y
    left join public.fiscal_years prior
        on prior.org_id = y.org_id and prior.year = y.year - 1 and prior.status in ('open', 'closed')
    where y.id = p_year;
$$;

-- Holds a seat in this very year
create or replace function private.is_year_officer(p_year bigint, p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (select 1 from public.memberships m
                   where m.fiscal_year_id = p_year and m.user_id = p_user and m.status = 'active');
$$;

-- Locks a year for one of its officers to change who holds its seats; refuses a closed or frozen one
create or replace function private.lock_year_for_officer_change(p_year bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    y public.fiscal_years;
begin
    -- checked before the lock (a stranger takes none and learns nothing) and again after it (the wait may have ended the
    -- caller's own term)
    if not private.is_year_officer(p_year, auth.uid()) then
        raise exception '이 연도의 임원만 할 수 있습니다';
    end if;
    select * into y from public.fiscal_years where id = p_year for no key update;
    if not private.is_year_officer(p_year, auth.uid()) then
        raise exception '이 연도의 임원만 할 수 있습니다';
    end if;
    if y.status not in ('open', 'pending') then
        raise exception '마감된 연도의 임원은 바꿀 수 없습니다';
    end if;
    if exists (select 1 from public.fiscal_year_closings c where c.fiscal_year_id = p_year and c.status = 'requested') then
        raise exception '마감 요청 중에는 사직하거나 해임할 수 없습니다';
    end if;
end;
$$;

-- Takes a seat away and cancels the requests that fall with it: those about the seat, and those its holder made unless
-- they keep another seat in the year
create or replace function private.end_membership(p_id bigint, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    m public.memberships;
begin
    update public.memberships
    set status = 'revoked', revoked_at = now(), revoked_reason = p_reason
    where id = p_id and status = 'active'
    returning * into m;
    if not found then
        raise exception '이미 물러난 임원입니다';
    end if;
    update public.membership_removals r
    set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now()
    where r.fiscal_year_id = m.fiscal_year_id and r.status = 'requested'
      and (r.target_membership_id = m.id
           or (r.requested_by = m.user_id and not private.is_year_officer(m.fiscal_year_id, m.user_id)));
end;
$$;

create or replace function public.resign_membership(p_membership_id bigint, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    m public.memberships;
    v_reason text := btrim(p_reason);
    v_manager uuid;
begin
    -- one answer for an unknown id, someone else's seat and one already given up
    select * into m from public.memberships where id = p_membership_id and user_id = auth.uid() and status = 'active';
    if not found then
        raise exception '사직할 수 있는 내 직책이 없습니다';
    end if;
    perform private.lock_year_for_officer_change(m.fiscal_year_id);
    if v_reason is null or char_length(v_reason) not between 1 and 500 then
        raise exception '사유는 1~500자로 적어 주세요';
    end if;
    if not exists (select 1 from public.memberships o
                   where o.fiscal_year_id = m.fiscal_year_id and o.status = 'active' and o.id <> m.id) then
        raise exception '마지막 남은 임원은 사직할 수 없습니다. 다른 임원이 먼저 들어와야 합니다';
    end if;
    v_manager := private.invite_manager(m.fiscal_year_id);
    perform private.end_membership(m.id, v_reason);
    -- judged on the result; the exception takes the resignation back
    if v_manager is not null and private.invite_manager(m.fiscal_year_id) is null then
        raise exception '사직하면 후임을 초대할 사람이 없습니다. 비어 있는 학회장·부학회장 자리를 먼저 채워 주세요';
    end if;
end;
$$;

create or replace function public.request_membership_removal(p_membership_id bigint, p_reason text)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    t public.memberships;
    v_reason text := btrim(p_reason);
    v_id bigint;
begin
    -- an unknown id has no year, and so gets a stranger's answer
    perform private.lock_year_for_officer_change((select m.fiscal_year_id from public.memberships m where m.id = p_membership_id));
    select * into t from public.memberships where id = p_membership_id;
    if t.status <> 'active' then
        raise exception '이미 물러난 임원입니다';
    end if;
    if t.user_id = v_uid then
        raise exception '본인의 해임은 요청할 수 없습니다. 사직을 이용해 주세요';
    end if;
    if (select count(distinct m.user_id) from public.memberships m
        where m.fiscal_year_id = t.fiscal_year_id and m.status = 'active') < 3 then
        raise exception '임원이 3명 이상일 때만 해임을 요청할 수 있습니다';
    end if;
    if v_reason is null or char_length(v_reason) not between 1 and 500 then
        raise exception '사유는 1~500자로 적어 주세요';
    end if;
    if exists (select 1 from public.membership_removals r where r.target_membership_id = t.id and r.status = 'requested') then
        raise exception '이미 진행 중인 해임 요청이 있습니다';
    end if;
    insert into public.membership_removals (org_id, fiscal_year_id, target_membership_id, target_user_id, reason, requested_by)
    values (t.org_id, t.fiscal_year_id, t.id, t.user_id, v_reason, v_uid)
    returning id into v_id;
    return v_id;
end;
$$;

-- Changes nobody's seat, so it works while the year is frozen and after it closed too
create or replace function public.cancel_membership_removal(p_removal_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    r public.membership_removals;
begin
    select * into r from public.membership_removals where id = p_removal_id;
    if private.is_year_officer(r.fiscal_year_id, v_uid) then -- a stranger takes no lock
        perform 1 from public.fiscal_years y where y.id = r.fiscal_year_id for no key update;
    end if;
    -- the requester; once they are out of office (the operator can do that and leave the request open), any officer but
    -- the target. One answer for an unknown id and for no right to it.
    if not private.is_year_officer(r.fiscal_year_id, v_uid) or v_uid = r.target_user_id
       or (v_uid <> r.requested_by and private.is_year_officer(r.fiscal_year_id, r.requested_by)) then
        raise exception '철회할 수 있는 해임 요청이 없습니다';
    end if;
    update public.membership_removals
    set status = 'cancelled', cancelled_by = v_uid, cancelled_at = now()
    where id = r.id and status = 'requested';
    if not found then
        raise exception '진행 중인 해임 요청만 철회할 수 있습니다';
    end if;
end;
$$;

create or replace function public.approve_membership_removal(p_removal_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    r public.membership_removals;
begin
    perform private.lock_year_for_officer_change((select x.fiscal_year_id from public.membership_removals x where x.id = p_removal_id));
    select * into r from public.membership_removals where id = p_removal_id for update;
    if r.status <> 'requested' then
        raise exception '진행 중인 해임 요청만 승인할 수 있습니다';
    end if;
    if v_uid in (r.requested_by, r.target_user_id) then
        raise exception '요청한 사람과 대상자가 아닌 임원만 승인할 수 있습니다';
    end if;
    -- the operator can end the requester's term and leave the request open. With requester, approver and target all in
    -- office the year has its three officers, so they are not counted again.
    if not private.is_year_officer(r.fiscal_year_id, r.requested_by) then
        raise exception '요청한 사람이 물러나 승인할 수 없습니다. 이 요청을 철회하고 다시 요청해 주세요';
    end if;
    update public.membership_removals set status = 'approved', approved_by = v_uid, approved_at = now() where id = r.id;
    perform private.end_membership(r.target_membership_id, r.reason);
end;
$$;

-- 총무 asks for the close. The year freezes when this commits.
create or replace function public.request_fiscal_year_close(
    p_year bigint, p_closing_note text, p_reported_bank_balance_krw bigint default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    y public.fiscal_years;
    v_checks jsonb;
    v_note text := btrim(coalesce(p_closing_note, ''));
    v_id bigint;
begin
    if v_uid is null or v_uid is distinct from private.seat_holder(p_year, 'confirm') then
        raise exception '연도 마감은 총무만 요청할 수 있습니다';
    end if;
    -- for update (not no key update): it conflicts with the key-share lock that an uncommitted insert holds on the year
    -- through its foreign key, so this waits for writers already in flight and the checks below see their committed rows.
    -- shortcut: a writer that passed can_write_year but has not inserted yet is not held up (a request made in that gap is
    -- caught by the re-check at approval; one made after the approval can land in the closed year). Upgrade: every write
    -- RPC locks the year first.
    select * into y from public.fiscal_years where id = p_year for update;
    -- the seat again after the lock: this may have waited for a resignation, a removal or an invite that changed its holder
    if v_uid is distinct from private.seat_holder(p_year, 'confirm') then
        raise exception '연도 마감은 총무만 요청할 수 있습니다';
    end if;
    if y.status <> 'open' then
        raise exception '열려 있는 연도만 마감을 요청할 수 있습니다';
    end if;
    if exists (select 1 from public.fiscal_year_closings c
               where c.fiscal_year_id = p_year and c.status in ('requested', 'closed')) then
        raise exception '이미 마감을 요청했거나 마감된 연도입니다';
    end if;
    if p_reported_bank_balance_krw < 0 then
        raise exception '통장 잔액은 0원 이상이어야 합니다';
    end if;
    if char_length(v_note) > 500 then
        raise exception '마감 메모는 500자까지 적을 수 있습니다';
    end if;

    v_checks := private.year_close_checks(p_year);
    if (v_checks->>'chk01_open_transactions')::integer > 0 or (v_checks->>'chk02_open_requests')::integer > 0 then
        raise exception '진행 중인 거래 %건, 변경 요청 %건을 먼저 처리해야 마감할 수 있습니다',
            v_checks->>'chk01_open_transactions', v_checks->>'chk02_open_requests';
    end if;
    if not (v_checks->>'chk06_balance_ok')::boolean then
        raise exception '마감 잔액은 0원 이상 100,000,000원 이하여야 합니다';
    end if;
    if (v_checks->>'note_required')::boolean and v_note = '' then
        raise exception '경고 항목이 있어 마감 메모(소명)를 적어야 합니다';
    end if;

    insert into public.fiscal_year_closings (
        org_id, fiscal_year_id, closing_balance_krw, closing_note, missing_evidence_count, duplicate_suspect_count,
        unlinked_bank_row_count, bank_ending_balance_krw, balance_diff_krw, reported_bank_balance_krw, requested_by)
    values (
        y.org_id, p_year, (v_checks->>'closing_balance_krw')::bigint, v_note,
        (v_checks->>'chk03_missing_evidence')::integer, (v_checks->>'chk04_duplicate_suspects')::integer,
        (v_checks->>'chk04_unlinked_bank_rows')::integer, (v_checks->>'bank_ending_balance_krw')::bigint,
        (v_checks->>'balance_diff_krw')::bigint, p_reported_bank_balance_krw, v_uid)
    returning id into v_id;
    return v_id;
end;
$$;

-- The body of 20261225 with the second look at the seat after the lock
create or replace function public.upsert_budget_draft(p_year bigint, p_title text, p_note text, p_lines jsonb)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    y public.fiscal_years;
    v_title text := btrim(coalesce(p_title, ''));
    v_note text := coalesce(p_note, '');
    v_budget public.budgets;
    v_id bigint;
    e jsonb;
    n int;
    v_cat bigint;
    v_event bigint;
    v_amount bigint;
    v_why text;
    v_seen text[] := '{}';
    c public.categories;
begin
    if v_uid is null or not exists (
        select 1 from public.memberships m join public.org_roles r on r.id = m.role_id
        where m.fiscal_year_id = p_year and m.user_id = v_uid and m.status = 'active'
          and (r.can_confirm or r.can_approve or r.can_proxy_approve)
    ) then
        raise exception '예산 편성은 총무·학회장·부학회장만 할 수 있습니다';
    end if;
    if v_title = '' or char_length(v_title) > 100 then
        raise exception '예산 제목은 1~100자로 적어 주세요';
    end if;
    if char_length(v_note) > 1000 then
        raise exception '예산 메모는 1000자까지 적을 수 있습니다';
    end if;
    if p_lines is null or jsonb_typeof(p_lines) <> 'array' then
        raise exception '예산 항목은 목록이어야 합니다';
    end if;
    if jsonb_array_length(p_lines) > 500 then
        raise exception '예산 항목은 500개까지 넣을 수 있습니다';
    end if;
    -- the year row first (a requested close takes it for update and waits for us), then look at the freeze
    select * into y from public.fiscal_years where id = p_year for no key update;
    -- the seat again after the lock: this may have waited for a resignation, a removal or an invite that changed who holds it
    if not exists (
        select 1 from public.memberships m join public.org_roles r on r.id = m.role_id
        where m.fiscal_year_id = p_year and m.user_id = v_uid and m.status = 'active'
          and (r.can_confirm or r.can_approve or r.can_proxy_approve)
    ) then
        raise exception '예산 편성은 총무·학회장·부학회장만 할 수 있습니다';
    end if;
    if not found or not private.can_write_year(p_year) then
        raise exception '이 연도 예산은 지금 편성할 수 없습니다(열려 있고 마감 요청이 없는 연도만)';
    end if;

    select * into v_budget from public.budgets where fiscal_year_id = p_year and status = 'draft' for update;
    if not found then
        insert into public.budgets (org_id, fiscal_year_id, version_no, title, note, created_by, updated_by)
        values (y.org_id, p_year,
                coalesce((select max(b.version_no) from public.budgets b where b.fiscal_year_id = p_year), 0) + 1,
                v_title, v_note, v_uid, v_uid)
        returning id into v_id;
    else
        v_id := v_budget.id;
        -- clock_timestamp(): now() is the same for every save of one transaction, which would keep a stale approval token valid
        update public.budgets set title = v_title, note = v_note, updated_by = v_uid, updated_at = clock_timestamp() where id = v_id;
        delete from public.budget_lines where budget_id = v_id;
    end if;

    n := 0;
    for e in select x from jsonb_array_elements(p_lines) x loop
        n := n + 1;
        if jsonb_typeof(e) <> 'object' or exists (
            select 1 from jsonb_object_keys(e) k
            where k not in ('category_id', 'event_id', 'planned_amount_krw', 'rationale')) then
            raise exception '예산 항목 %번: 알 수 없는 칸이 있습니다', n;
        end if;
        if jsonb_typeof(e->'category_id') is distinct from 'number' or (e->>'category_id') !~ '^[0-9]{1,18}$' then
            raise exception '예산 항목 %번: 항목 번호가 올바르지 않습니다', n;
        end if;
        v_cat := (e->>'category_id')::bigint;
        if e->'event_id' is null or jsonb_typeof(e->'event_id') = 'null' then
            v_event := null;
        elsif jsonb_typeof(e->'event_id') = 'number' and (e->>'event_id') ~ '^[0-9]{1,18}$' then
            v_event := (e->>'event_id')::bigint;
        else
            raise exception '예산 항목 %번: 행사 번호가 올바르지 않습니다', n;
        end if;
        if jsonb_typeof(e->'planned_amount_krw') is distinct from 'number' or (e->>'planned_amount_krw') !~ '^[0-9]{1,12}$' then
            raise exception '예산 항목 %번: 금액은 0 이상의 정수여야 합니다', n;
        end if;
        v_amount := (e->>'planned_amount_krw')::bigint;
        if v_amount > 100000000000 then
            raise exception '예산 항목 %번: 금액은 1000억원까지입니다', n;
        end if;
        if e->'rationale' is null then
            v_why := '';
        elsif jsonb_typeof(e->'rationale') = 'string' then
            v_why := e->>'rationale';
        else
            raise exception '예산 항목 %번: 산출 근거는 글이어야 합니다', n;
        end if;
        if char_length(v_why) > 500 then
            raise exception '예산 항목 %번: 산출 근거는 500자까지입니다', n;
        end if;

        select * into c from public.categories where id = v_cat and org_id = y.org_id;
        if not found then
            raise exception '예산 항목 %번: 이 조직의 항목이 아닙니다', n;
        end if;
        if c.kind <> 'expense' then
            raise exception '예산 항목 %번: 지출 항목만 예산에 넣을 수 있습니다', n;
        end if;
        if c.hidden then
            raise exception '예산 항목 %번: 숨긴 항목은 예산에 넣을 수 없습니다', n;
        end if;
        if v_event is not null then
            if not exists (select 1 from public.events ev where ev.id = v_event and ev.fiscal_year_id = p_year) then
                raise exception '예산 항목 %번: 이 연도의 행사가 아닙니다', n;
            end if;
            if exists (select 1 from public.events ev where ev.id = v_event and ev.hidden) then
                raise exception '예산 항목 %번: 숨긴 행사는 예산에 넣을 수 없습니다', n;
            end if;
        end if;
        if (v_cat || ':' || coalesce(v_event::text, '-')) = any (v_seen) then
            raise exception '예산 항목 %번: 같은 항목·행사가 이미 있습니다', n;
        end if;
        v_seen := v_seen || (v_cat || ':' || coalesce(v_event::text, '-'));

        insert into public.budget_lines (org_id, fiscal_year_id, budget_id, category_id, event_id, planned_amount_krw, rationale)
        values (y.org_id, p_year, v_id, v_cat, v_event, v_amount, v_why);
    end loop;
    return v_id;
end;
$$;

revoke all on function private.guard_membership_removal() from public, anon, authenticated;
revoke all on function private.is_year_officer(bigint, uuid) from public, anon, authenticated;
revoke all on function private.lock_year_for_officer_change(bigint) from public, anon, authenticated;
revoke all on function private.end_membership(bigint, text) from public, anon, authenticated;
revoke all on function public.resign_membership(bigint, text) from public, anon;
revoke all on function public.request_membership_removal(bigint, text) from public, anon;
revoke all on function public.cancel_membership_removal(bigint) from public, anon;
revoke all on function public.approve_membership_removal(bigint) from public, anon;
grant execute on function public.resign_membership(bigint, text) to authenticated;
grant execute on function public.request_membership_removal(bigint, text) to authenticated;
grant execute on function public.cancel_membership_removal(bigint) to authenticated;
grant execute on function public.approve_membership_removal(bigint) to authenticated;

-- History follows the row it describes: add the membership_removals branch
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
               when 'membership_removals' then exists (select 1 from public.membership_removals r where r.id = row_id)
               else false
           end);

commit;
