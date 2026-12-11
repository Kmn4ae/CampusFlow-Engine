-- Step 1-2 of the student-council ledger: events per fiscal year, and change requests that add or hide
-- categories and events or change organization settings through the same approval flow as transactions.
-- The flow rules move out of caller_step into flow_step / first_status / after_confirm so both share them
-- (transaction behaviour is unchanged; the overdue audit stays transaction-only).
-- Apply after 20261212_ledger_approval.sql; never re-run 20261212 afterwards (it would bring back the
-- 11-argument save_draft next to the new one). Safe to run more than once.
begin;

-- Events: per fiscal year, name only (2026 MT and 2027 MT are separate rows). Changed only by change requests.
create table if not exists public.events (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    name text not null check (btrim(name) <> ''),
    hidden boolean not null default false,
    created_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    unique (fiscal_year_id, name),
    unique (fiscal_year_id, id)
);
drop trigger if exists events_audit on public.events;
create trigger events_audit after insert or update on public.events
    for each row execute function private.write_audit_log();

-- A transaction may name one event of its own year
alter table public.transactions add column if not exists event_id bigint;
do $$
begin
    if not exists (select 1 from pg_constraint
                   where conname = 'transactions_event_same_year' and conrelid = 'public.transactions'::regclass) then
        alter table public.transactions add constraint transactions_event_same_year
            foreign key (fiscal_year_id, event_id) references public.events(fiscal_year_id, id);
    end if;
end $$;

-- select * fixed the view's columns when it was made: recreate it so it carries event_id too
create or replace view public.ledger_entries
with (security_invoker = true)
as
select * from public.transactions where status = 'approved' and action = 'record';

-- Change requests: submitted when made (no drafts); a rejected request ends (make a new one)
create table if not exists public.change_requests (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    kind text not null check (kind in ('category_add', 'category_hide', 'category_show', 'event_add',
                                       'event_hide', 'event_show', 'org_name', 'overdue_days', 'cabinet_name')),
    payload jsonb not null default '{}',
    status text not null check (status in ('confirming', 'approving', 'approved', 'rejected', 'cancelled')),
    author_id uuid not null references auth.users(id),
    rejected_reason text not null default '',
    stage_entered_at timestamptz not null default now(),
    decided_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    check (status <> 'rejected' or btrim(rejected_reason) <> '')
);
create index if not exists change_requests_year_status on public.change_requests (fiscal_year_id, status);

create table if not exists public.request_signoffs (
    id bigint generated always as identity primary key,
    request_id bigint not null references public.change_requests(id),
    step text not null check (step in ('confirm', 'approve', 'reject')),
    user_id uuid not null references auth.users(id),
    reason text not null default '',
    created_at timestamptz not null default now()
);
create index if not exists request_signoffs_request on public.request_signoffs (request_id);

-- Requests are never deleted and their sign-offs are append-only, for every role
drop trigger if exists change_requests_no_delete on public.change_requests;
create trigger change_requests_no_delete before delete on public.change_requests
    for each row execute function private.forbid_change();
drop trigger if exists change_requests_no_truncate on public.change_requests;
create trigger change_requests_no_truncate before truncate on public.change_requests
    for each statement execute function private.forbid_change();
drop trigger if exists request_signoffs_append_only on public.request_signoffs;
create trigger request_signoffs_append_only before update or delete on public.request_signoffs
    for each row execute function private.forbid_change();
drop trigger if exists request_signoffs_no_truncate on public.request_signoffs;
create trigger request_signoffs_no_truncate before truncate on public.request_signoffs
    for each statement execute function private.forbid_change();

-- Flow rules shared by transactions and change requests
-- The confirm/approve step the caller may sign now on anything in the approval flow (transactions and change
-- requests), or null. With first_status and after_confirm, the only place the flow rules live.
-- Seats are resolved at call time, so a seat that empties mid-flow falls to the 부학회장.
create or replace function private.flow_step(p_year bigint, p_status text, p_author uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_proxy uuid := private.seat_holder(p_year, 'proxy');
    v_confirmer uuid := coalesce(private.seat_holder(p_year, 'confirm'), v_proxy);
    v_approver uuid := coalesce(private.seat_holder(p_year, 'approve'), v_proxy);
begin
    if v_uid is null or not private.can_write_year(p_year) then
        return null;
    end if;
    if p_status = 'confirming' then
        if v_confirmer is not null and v_confirmer <> p_author then
            return case when v_uid = v_confirmer then 'confirm' end;
        end if;
        -- Every step fell to the author: any other officer of the year checks it
        return case when v_uid <> p_author then 'confirm' end;
    end if;
    if p_status <> 'approving' then
        return null;
    end if;
    -- The approval seat emptied or fell to the author after submission: finish it like a confirm instead
    if v_approver is null or v_approver = p_author then
        if v_confirmer is not null and v_confirmer <> p_author then
            return case when v_uid = v_confirmer then 'confirm' end;
        end if;
        return case when v_uid <> p_author then 'confirm' end;
    end if;
    if v_uid = v_approver and v_uid <> p_author then
        return 'approve';
    end if;
    return null;
end;
$$;

-- The status a submission starts in: skips the steps the author holds; someone else must always check it
create or replace function private.first_status(p_year bigint, p_author uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_confirmer uuid := coalesce(private.seat_holder(p_year, 'confirm'), private.seat_holder(p_year, 'proxy'));
    v_approver uuid := coalesce(private.seat_holder(p_year, 'approve'), private.seat_holder(p_year, 'proxy'));
begin
    if v_confirmer is not null and v_confirmer <> p_author then
        return 'confirming';
    elsif v_approver is not null and v_approver <> p_author then
        return 'approving';
    elsif exists (
        select 1 from public.memberships m
        where m.fiscal_year_id = p_year and m.status = 'active' and m.user_id <> p_author
    ) then
        return 'confirming';  -- the author holds every step: another officer checks it
    end if;
    raise exception '작성자 외에 확인할 임원이 없습니다';
end;
$$;

-- After a confirm: on to the approver, unless that seat is empty, the author's, or the confirmer's own
create or replace function private.after_confirm(p_year bigint, p_author uuid, p_signer uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select case when a.approver is not null and a.approver <> p_author and a.approver <> p_signer
                then 'approving' else 'approved' end
    from (select coalesce(private.seat_holder(p_year, 'approve'), private.seat_holder(p_year, 'proxy')) as approver) a;
$$;

-- The step the caller may sign now on a transaction: flow_step, or the overdue audit (transactions only).
create or replace function private.caller_step(p_tx public.transactions)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_step text := private.flow_step(p_tx.fiscal_year_id, p_tx.status, p_tx.author_id);
    v_confirm uuid := private.seat_holder(p_tx.fiscal_year_id, 'confirm');
    v_approve uuid := private.seat_holder(p_tx.fiscal_year_id, 'approve');
    v_proxy uuid := private.seat_holder(p_tx.fiscal_year_id, 'proxy');
    v_days smallint;
begin
    if v_step is not null or p_tx.status <> 'approving' or v_uid is null
       or not private.can_write_year(p_tx.fiscal_year_id) then
        return v_step;
    end if;
    -- Overdue: with a 학회장 in the seat, the 총무 and 부학회장 (three different people) audit instead.
    -- shortcut: the user may change this rule; it lives only here and in sign_transaction (transactions only).
    -- The author may be one of the two auditors on purpose: excluding them deadlocks a three-officer council.
    select o.overdue_days into v_days from public.organizations o where o.id = p_tx.org_id;
    if v_approve is not null and v_confirm is not null and v_proxy is not null
       and v_approve <> v_confirm and v_approve <> v_proxy and v_confirm <> v_proxy
       and v_approve <> p_tx.author_id and v_uid in (v_confirm, v_proxy)
       and now() - p_tx.stage_entered_at >= v_days * interval '1 day'
       and not exists (
           select 1 from public.transaction_signoffs s
           where s.transaction_id = p_tx.id and s.step = 'audit' and s.user_id = v_uid
             and s.created_at >= p_tx.stage_entered_at
       ) then
        return 'audit';
    end if;
    return null;
end;
$$;

-- Send an own draft (or a fixed rejected row) into the flow; skipped steps follow private.first_status
create or replace function public.submit_transaction(p_id bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
    v_status text;
begin
    if v_tx.author_id <> auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 임시저장·반려 상태에서만 제출할 수 있습니다';
    end if;
    v_status := private.first_status(v_tx.fiscal_year_id, v_tx.author_id);
    update public.transactions
    set status = v_status, rejected_reason = '', stage_entered_at = now(), submitted_at = now(),
        decided_at = null, updated_at = now()
    where id = p_id;
    return v_status;
end;
$$;

-- Sign the step the caller holds (confirm, approve or overdue audit) and move the row on.
-- p_expected_updated_at is the row version the screen showed: a row edited or resubmitted since then is refused.
create or replace function public.sign_transaction(p_id bigint, p_expected_updated_at timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions := private.lock_transaction(p_id);
    v_step text;
    v_status text;
begin
    if v_tx.updated_at is distinct from p_expected_updated_at then
        raise exception '거래 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    -- overdue_days is read by the audit check and again for the warning deadline: keep it fixed meanwhile
    perform 1 from public.organizations where id = v_tx.org_id for share;
    v_step := private.caller_step(v_tx);
    if v_step is null then
        raise exception '지금 이 거래에 서명할 차례가 아닙니다';
    end if;
    insert into public.transaction_signoffs (transaction_id, step, user_id) values (p_id, v_step, v_uid);

    if v_step = 'confirm' then
        v_status := private.after_confirm(v_tx.fiscal_year_id, v_tx.author_id, v_uid);
    elsif v_step = 'approve' then
        v_status := 'approved';
    else
        -- The first audit records the 학회장's warning; the second audit approves
        insert into public.officer_warnings (membership_id, transaction_id)
        select m.id, p_id
        from public.memberships m
        join public.org_roles r on r.id = m.role_id
        join public.organizations o on o.id = v_tx.org_id
        cross join lateral (select v_tx.stage_entered_at + o.overdue_days * interval '24 hours' as at) deadline
        where m.fiscal_year_id = v_tx.fiscal_year_id and r.can_approve
          and m.created_at <= deadline.at and (m.revoked_at is null or m.revoked_at > deadline.at)
        order by r.sort_order, m.id
        limit 1
        on conflict (transaction_id) do nothing;
        v_status := case when (
            select count(distinct s.user_id) from public.transaction_signoffs s
            where s.transaction_id = p_id and s.step = 'audit' and s.created_at >= v_tx.stage_entered_at
              and s.user_id in (private.seat_holder(v_tx.fiscal_year_id, 'confirm'),
                                private.seat_holder(v_tx.fiscal_year_id, 'proxy'))
        ) = 2 then 'approved' else 'approving' end;
    end if;

    if v_status = 'approved' then
        if v_tx.replaces_id is not null then
            update public.transactions
            set status = case when v_tx.action = 'void' then 'voided' else 'replaced' end, updated_at = now()
            where id = v_tx.replaces_id and status = 'approved';
            if not found then
                raise exception '원본 거래가 승인 상태가 아닙니다';
            end if;
        end if;
        update public.transactions
        set status = 'approved', decided_at = now(), updated_at = now()
        where id = p_id;
    elsif v_status <> v_tx.status then
        update public.transactions
        set status = v_status, stage_entered_at = now(), updated_at = now()
        where id = p_id;
    end if;
    return v_status;
end;
$$;

-- save_draft gains p_event_id (last, with a default, so callers by name or position keep working)
drop function if exists public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean);

-- Create (p_id null) or edit an own draft or rejected row. p_replaces_id starts a correction of an approved row.
create or replace function public.save_draft(
    p_id bigint,
    p_fiscal_year_id bigint,
    p_replaces_id bigint,
    p_kind text,
    p_category_id bigint,
    p_occurred_on date,
    p_amount bigint,
    p_summary text,
    p_counterparty text default '',
    p_memo text default '',
    p_prior_year_correction boolean default false,
    p_event_id bigint default null
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions;
    v_orig public.transactions;
    v_year public.fiscal_years;
    v_prev public.fiscal_years;
    v_date date := p_occurred_on;
    v_correction boolean := coalesce(p_prior_year_correction, false);
begin
    if p_id is not null then
        v_tx := private.lock_transaction(p_id);
        if v_tx.author_id <> v_uid or v_tx.status not in ('draft', 'rejected') then
            raise exception '작성자가 임시저장·반려 상태에서만 고칠 수 있습니다';
        end if;
        if v_tx.action = 'void' then
            raise exception '취소 요청은 고칠 수 없습니다';
        end if;
        p_fiscal_year_id := v_tx.fiscal_year_id;
        p_replaces_id := v_tx.replaces_id;
    end if;

    select * into v_year from public.fiscal_years where id = p_fiscal_year_id;
    if not found or not private.can_write_year(p_fiscal_year_id) then
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;

    if p_replaces_id is not null then
        if p_id is null then
            v_orig := private.lock_original(p_replaces_id);
        else
            select * into v_orig from public.transactions where id = p_replaces_id;
        end if;
        if v_orig.fiscal_year_id <> p_fiscal_year_id then
            raise exception '고칠 원본 거래를 찾을 수 없습니다';
        end if;
        if p_kind is distinct from v_orig.kind then
            raise exception '수정본은 원본과 같은 종류여야 합니다';
        end if;
    end if;

    if p_kind = 'carryover' then
        if p_replaces_id is null and v_uid is distinct from private.seat_holder(p_fiscal_year_id, 'confirm') then
            raise exception '이월금은 총무만 입력할 수 있습니다';
        end if;
        if exists (
            select 1 from public.fiscal_years y
            where y.org_id = v_year.org_id and y.year < v_year.year and y.status = 'closed'
        ) then
            raise exception '이월금 입력은 이전 마감 연도가 없는 첫 해에만 할 수 있습니다';
        end if;
        v_date := v_year.starts_on;
        v_correction := false;
        p_category_id := null;
        p_event_id := null;
        -- A departed 총무's unsubmitted or rejected opening balance must not hold the one-per-year slot
        if p_id is null and p_replaces_id is null then
            update public.transactions r
            set status = 'cancelled', decided_at = now(), updated_at = now()
            where r.fiscal_year_id = p_fiscal_year_id and r.kind = 'carryover' and r.replaces_id is null
              and private.is_abandoned(r);
        end if;
    elsif p_kind in ('income', 'expense') then
        if not exists (
            select 1 from public.categories c
            where c.id = p_category_id and c.org_id = v_year.org_id and c.kind = p_kind and not c.hidden
        ) then
            raise exception '거래 종류에 맞는 항목을 고르세요';
        end if;
    else
        raise exception '알 수 없는 거래 종류입니다';
    end if;

    if p_event_id is not null and not exists (
        select 1 from public.events e where e.id = p_event_id and e.fiscal_year_id = p_fiscal_year_id and not e.hidden
    ) then
        raise exception '이 연도의 행사를 고르세요';
    end if;

    if v_correction then
        select * into v_prev from public.fiscal_years
        where org_id = v_year.org_id and year = v_year.year - 1 and status = 'closed';
        if not found or v_date not between v_prev.starts_on and v_prev.ends_on then
            raise exception '전년도 정정은 마감된 바로 앞 연도 기간의 날짜만 쓸 수 있습니다';
        end if;
    elsif v_date is null or v_date not between v_year.starts_on and v_year.ends_on then
        raise exception '날짜가 이 연도 기간 밖입니다';
    end if;

    if p_id is null then
        insert into public.transactions (
            org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, counterparty, memo,
            prior_year_correction, replaces_id, author_id, event_id)
        values (
            v_year.org_id, p_fiscal_year_id, p_kind, p_category_id, v_date, p_amount, p_summary,
            coalesce(p_counterparty, ''), coalesce(p_memo, ''), v_correction, p_replaces_id, v_uid, p_event_id)
        returning id into p_id;
    else
        update public.transactions
        set kind = p_kind, category_id = p_category_id, occurred_on = v_date, amount = p_amount,
            summary = p_summary, counterparty = coalesce(p_counterparty, ''), memo = coalesce(p_memo, ''),
            prior_year_correction = v_correction, event_id = p_event_id, updated_at = now()
        where id = p_id;
    end if;
    return p_id;
end;
$$;

-- Ask to remove an approved row: a void correction that goes through the same flow at once
create or replace function public.request_void(p_original bigint, p_reason text)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_orig public.transactions;
    v_id bigint;
begin
    if btrim(coalesce(p_reason, ''), E' \t\r\n') = '' then
        raise exception '취소 사유를 적어 주세요';
    end if;
    v_orig := private.lock_original(p_original);
    -- The opening balance always exists: correct its amount (0 is allowed) instead of removing it
    if v_orig.kind = 'carryover' then
        raise exception '이월금은 취소할 수 없습니다. 금액을 수정하세요';
    end if;
    insert into public.transactions (
        org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, counterparty, memo,
        prior_year_correction, replaces_id, action, author_id, event_id)
    values (
        v_orig.org_id, v_orig.fiscal_year_id, v_orig.kind, v_orig.category_id, v_orig.occurred_on, v_orig.amount,
        v_orig.summary, v_orig.counterparty, p_reason, v_orig.prior_year_correction, v_orig.id, 'void', auth.uid(),
        v_orig.event_id)
    returning id into v_id;
    perform public.submit_transaction(v_id);
    return v_id;
end;
$$;

-- What a change request asks for must still make sense: checked when it is made and again when approved
create or replace function private.check_request(p_req public.change_requests)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_p jsonb := coalesce(p_req.payload, '{}');
    v_name text := btrim(coalesce(v_p->>'name', ''), E' \t\r\n');
    v_id bigint := case when v_p->>'id' ~ '^[0-9]{1,18}$' then (v_p->>'id')::bigint end;
    v_hidden boolean;
begin
    case p_req.kind
    when 'category_add' then
        if coalesce(v_p->>'kind', '') not in ('income', 'expense') then
            raise exception '항목 종류(수입·지출)를 고르세요';
        end if;
        if v_name = '' or char_length(v_name) > 30 then
            raise exception '항목 이름은 1~30자로 적어 주세요';
        end if;
        if exists (
            select 1 from public.categories c
            where c.org_id = p_req.org_id and c.kind = v_p->>'kind' and c.name = v_name
        ) then
            raise exception '이미 있는 항목입니다';
        end if;
    when 'category_hide', 'category_show' then
        select c.hidden into v_hidden from public.categories c where c.id = v_id and c.org_id = p_req.org_id;
        if not found then
            raise exception '이 조직의 항목을 찾을 수 없습니다';
        end if;
        if v_hidden = (p_req.kind = 'category_hide') then
            raise exception '이미 % 항목입니다', case when v_hidden then '숨긴' else '보이는' end;
        end if;
    when 'event_add' then
        if v_name = '' or char_length(v_name) > 30 then
            raise exception '행사 이름은 1~30자로 적어 주세요';
        end if;
        if exists (select 1 from public.events e where e.fiscal_year_id = p_req.fiscal_year_id and e.name = v_name) then
            raise exception '이미 있는 행사입니다';
        end if;
    when 'event_hide', 'event_show' then
        select e.hidden into v_hidden from public.events e where e.id = v_id and e.fiscal_year_id = p_req.fiscal_year_id;
        if not found then
            raise exception '이 연도의 행사를 찾을 수 없습니다';
        end if;
        if v_hidden = (p_req.kind = 'event_hide') then
            raise exception '이미 % 행사입니다', case when v_hidden then '숨긴' else '보이는' end;
        end if;
    when 'org_name' then
        if v_name = '' or char_length(v_name) > 50 then
            raise exception '조직 이름은 1~50자로 적어 주세요';
        end if;
        if exists (select 1 from public.organizations o where o.id = p_req.org_id and o.name = v_name) then
            raise exception '지금과 같은 값입니다';
        end if;
    when 'overdue_days' then
        if coalesce(v_p->>'days', '') !~ '^[0-9]{1,2}$' or (v_p->>'days')::int not between 1 and 14 then
            raise exception '지연 기준 일수는 1~14일 사이 정수로 적어 주세요';
        end if;
        if exists (select 1 from public.organizations o where o.id = p_req.org_id and o.overdue_days = (v_p->>'days')::int) then
            raise exception '지금과 같은 값입니다';
        end if;
    when 'cabinet_name' then
        -- Blank clears the optional name
        if char_length(v_name) > 50 then
            raise exception '집행부 이름은 50자까지 적을 수 있습니다';
        end if;
        if exists (select 1 from public.fiscal_years y where y.id = p_req.fiscal_year_id and y.cabinet_name = v_name) then
            raise exception '지금과 같은 값입니다';
        end if;
    else
        raise exception '알 수 없는 변경 요청입니다';
    end case;
end;
$$;

-- Carries out an approved request (checked again first: another request may have changed things meanwhile)
create or replace function private.apply_request(p_req public.change_requests)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_p jsonb := p_req.payload;
    v_name text := btrim(coalesce(v_p->>'name', ''), E' \t\r\n');
begin
    perform private.check_request(p_req);
    case p_req.kind
    when 'category_add' then
        insert into public.categories (org_id, kind, name, sort_order)
        select p_req.org_id, v_p->>'kind', v_name, coalesce(max(c.sort_order), 0) + 1
        from public.categories c
        where c.org_id = p_req.org_id and c.kind = v_p->>'kind';
    when 'category_hide', 'category_show' then
        -- The state is part of the match: a concurrent request that already did it leaves no row to change
        update public.categories set hidden = (p_req.kind = 'category_hide')
        where id = (v_p->>'id')::bigint and org_id = p_req.org_id and hidden = (p_req.kind = 'category_show');
        if not found then
            raise exception '다른 요청이 먼저 반영되었습니다. 화면을 새로고침해 주세요';
        end if;
    when 'event_add' then
        insert into public.events (org_id, fiscal_year_id, name) values (p_req.org_id, p_req.fiscal_year_id, v_name);
    when 'event_hide', 'event_show' then
        update public.events set hidden = (p_req.kind = 'event_hide')
        where id = (v_p->>'id')::bigint and fiscal_year_id = p_req.fiscal_year_id and hidden = (p_req.kind = 'event_show');
        if not found then
            raise exception '다른 요청이 먼저 반영되었습니다. 화면을 새로고침해 주세요';
        end if;
    when 'org_name' then
        update public.organizations set name = v_name where id = p_req.org_id;
    when 'overdue_days' then
        -- Takes effect at once, also for transactions already waiting for approval
        update public.organizations set overdue_days = (v_p->>'days')::smallint where id = p_req.org_id;
    when 'cabinet_name' then
        update public.fiscal_years set cabinet_name = v_name where id = p_req.fiscal_year_id;
    end case;
end;
$$;

-- Loads a request for a state change, locked; unreadable ids look the same as missing ones
create or replace function private.lock_request(p_id bigint)
returns public.change_requests
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_req public.change_requests;
begin
    select * into v_req from public.change_requests where id = p_id for update;
    if not found or not private.can_read_year(v_req.fiscal_year_id) then
        raise exception '변경 요청을 찾을 수 없습니다';
    end if;
    if not private.can_write_year(v_req.fiscal_year_id) then
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    return v_req;
end;
$$;

-- Ask for a change in a writable year; it enters the approval flow at once
create or replace function public.request_change(p_fiscal_year_id bigint, p_kind text, p_payload jsonb)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_req public.change_requests;
begin
    select y.org_id into v_req.org_id from public.fiscal_years y where y.id = p_fiscal_year_id;
    if not found or v_uid is null or not private.can_write_year(p_fiscal_year_id) then
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    v_req.fiscal_year_id := p_fiscal_year_id;
    v_req.kind := p_kind;
    v_req.payload := coalesce(p_payload, '{}');
    perform private.check_request(v_req);
    insert into public.change_requests (org_id, fiscal_year_id, kind, payload, status, author_id)
    values (v_req.org_id, p_fiscal_year_id, p_kind, v_req.payload,
            private.first_status(p_fiscal_year_id, v_uid), v_uid)
    returning id into v_req.id;
    return v_req.id;
end;
$$;

-- Sign the step the caller holds; the final approval applies the change.
-- p_expected_updated_at is the row version the screen showed: a request changed since then is refused.
create or replace function public.sign_request(p_id bigint, p_expected_updated_at timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_req public.change_requests := private.lock_request(p_id);
    v_step text;
    v_status text;
begin
    if v_req.updated_at is distinct from p_expected_updated_at then
        raise exception '변경 요청이 바뀌었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    v_step := private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id);
    if v_step is null then
        raise exception '지금 이 요청에 서명할 차례가 아닙니다';
    end if;
    insert into public.request_signoffs (request_id, step, user_id) values (p_id, v_step, v_uid);
    v_status := case when v_step = 'confirm'
                     then private.after_confirm(v_req.fiscal_year_id, v_req.author_id, v_uid)
                     else 'approved' end;
    if v_status = 'approved' then
        perform private.apply_request(v_req);
        update public.change_requests
        set status = 'approved', decided_at = now(), updated_at = now()
        where id = p_id;
    else
        update public.change_requests
        set status = v_status, stage_entered_at = now(), updated_at = now()
        where id = p_id;
    end if;
    return v_status;
end;
$$;

-- Turn a request down with a reason; whoever may sign it now may reject it. A rejected request ends here.
create or replace function public.reject_request(p_id bigint, p_reason text, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_req public.change_requests := private.lock_request(p_id);
begin
    if v_req.updated_at is distinct from p_expected_updated_at then
        raise exception '변경 요청이 바뀌었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if btrim(coalesce(p_reason, ''), E' \t\r\n') = '' then
        raise exception '반려 사유를 적어 주세요';
    end if;
    if private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id) is null then
        raise exception '지금 이 요청을 반려할 차례가 아닙니다';
    end if;
    insert into public.request_signoffs (request_id, step, user_id, reason) values (p_id, 'reject', auth.uid(), p_reason);
    update public.change_requests
    set status = 'rejected', rejected_reason = p_reason, decided_at = now(), updated_at = now()
    where id = p_id;
end;
$$;

-- The author withdraws a request that is not decided yet
create or replace function public.cancel_request(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_req public.change_requests := private.lock_request(p_id);
begin
    if v_req.author_id <> auth.uid() or v_req.status not in ('confirming', 'approving') then
        raise exception '작성자가 결정 전에만 취소할 수 있습니다';
    end if;
    update public.change_requests set status = 'cancelled', decided_at = now(), updated_at = now() where id = p_id;
end;
$$;

-- What the caller may do with a request now, for the screen's buttons (the RPCs check again)
create or replace function public.request_actions(p_id bigint)
returns text[]
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
    v_req public.change_requests;
    v_step text;
    v_actions text[] := '{}';
begin
    select * into v_req from public.change_requests where id = p_id;  -- RLS: only requests the caller can read
    if not found or not private.can_write_year(v_req.fiscal_year_id) then
        return v_actions;
    end if;
    v_step := private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id);
    if v_step is not null then
        v_actions := v_actions || array[v_step, 'reject'];
    end if;
    if v_req.author_id = auth.uid() and v_req.status in ('confirming', 'approving') then
        v_actions := v_actions || array['cancel'];
    end if;
    return v_actions;
end;
$$;

-- Requests in a year waiting for the caller's signature
create or replace function public.my_request_inbox(p_fiscal_year_id bigint)
returns setof public.change_requests
language sql
stable
security invoker
set search_path = ''
as $$
    select r.*
    from public.change_requests r
    where r.fiscal_year_id = p_fiscal_year_id
      and r.status in ('confirming', 'approving')
      and private.flow_step(r.fiscal_year_id, r.status, r.author_id) is not null
    order by r.stage_entered_at;
$$;

-- Execute rights: flow_step is called by invoker functions (screens), the rest only inside definer RPCs
revoke all on function private.flow_step(bigint, text, uuid) from public, anon;
revoke all on function private.first_status(bigint, uuid) from public, anon, authenticated;
revoke all on function private.after_confirm(bigint, uuid, uuid) from public, anon, authenticated;
revoke all on function private.check_request(public.change_requests) from public, anon, authenticated;
revoke all on function private.apply_request(public.change_requests) from public, anon, authenticated;
revoke all on function private.lock_request(bigint) from public, anon, authenticated;
grant execute on function private.flow_step(bigint, text, uuid) to authenticated, service_role;
grant execute on function private.first_status(bigint, uuid) to service_role;
grant execute on function private.after_confirm(bigint, uuid, uuid) to service_role;

revoke all on function public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean, bigint)
    from public, anon;
revoke all on function public.request_change(bigint, text, jsonb) from public, anon;
revoke all on function public.sign_request(bigint, timestamptz) from public, anon;
revoke all on function public.reject_request(bigint, text, timestamptz) from public, anon;
revoke all on function public.cancel_request(bigint) from public, anon;
revoke all on function public.request_actions(bigint) from public, anon;
revoke all on function public.my_request_inbox(bigint) from public, anon;
grant execute on function public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean, bigint)
    to authenticated;
grant execute on function public.request_change(bigint, text, jsonb) to authenticated;
grant execute on function public.sign_request(bigint, timestamptz) to authenticated;
grant execute on function public.reject_request(bigint, text, timestamptz) to authenticated;
grant execute on function public.cancel_request(bigint) to authenticated;
grant execute on function public.request_actions(bigint) to authenticated;
grant execute on function public.my_request_inbox(bigint) to authenticated;

-- Tables: signed-in users only read; writes happen inside the RPCs above
alter table public.events enable row level security;
alter table public.change_requests enable row level security;
alter table public.request_signoffs enable row level security;

revoke all on public.events, public.change_requests, public.request_signoffs, public.ledger_entries from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.events, public.change_requests, public.request_signoffs, public.ledger_entries
    from authenticated;
grant select on public.events, public.change_requests, public.request_signoffs, public.ledger_entries
    to authenticated;

drop policy if exists "readers_read_events" on public.events;
create policy "readers_read_events"
    on public.events for select to authenticated
    using ((select private.can_read_year(fiscal_year_id)));
drop policy if exists "readers_read_change_requests" on public.change_requests;
create policy "readers_read_change_requests"
    on public.change_requests for select to authenticated
    using ((select private.can_read_year(fiscal_year_id)));
drop policy if exists "readers_read_request_signoffs" on public.request_signoffs;
create policy "readers_read_request_signoffs"
    on public.request_signoffs for select to authenticated
    using (exists (select 1 from public.change_requests r where r.id = request_id));
drop policy if exists "readers_read_audit_log" on public.audit_log;
create policy "readers_read_audit_log"
    on public.audit_log for select to authenticated
    using (case table_name
               when 'transactions' then exists (select 1 from public.transactions t where t.id = row_id)
               when 'categories' then exists (select 1 from public.categories c where c.id = row_id)
               when 'events' then exists (select 1 from public.events e where e.id = row_id)
               else false
           end);

commit;
