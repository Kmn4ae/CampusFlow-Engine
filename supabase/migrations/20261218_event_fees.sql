-- Step 5-1 of the student-council ledger: event participation fees.
-- Each event of a year has one fee per kind (student who has or has not paid the 학생회비, faculty, external;
-- 0 = waived), set by an approved change request. Whether a student has paid is not stored: the screen reads it from
-- the dues records. Officers of the open year register participants: a student from the roster, anyone else by name.
-- One transfer may pay for several participants: a ledger transaction (항목 '행사 참가비', with its event) is split
-- into amounts per participant; its author links them and it is confirmed and approved as any deposit.
-- Events that are paid per head (booths) need none of this: an income with the event and no participant.
-- Participant names are personal data: same readers as the roster, and the audit log keeps no name.
-- Apply after 20261217_bank_rows.sql. Safe to run more than once.
begin;

-- The one income category that event participants may be linked to
alter table public.categories add column if not exists event_fee boolean not null default false;
update public.categories set event_fee = true where kind = 'income' and name = '행사 참가비' and not event_fee;
create unique index if not exists categories_one_event_fee on public.categories (org_id) where event_fee;

create or replace function private.seed_default_categories(p_org bigint)
returns void
language sql
security definer
set search_path = ''
as $$
    insert into public.categories (org_id, kind, name, sort_order, student_fee, event_fee)
    select p_org, d.kind, d.name, d.sort_order, d.kind = 'income' and d.name = '학생회비', d.kind = 'income' and d.name = '행사 참가비'
    from (values
        ('income', '학생회비', 1), ('income', '학교·학과 지원금', 2), ('income', '행사 참가비', 3),
        ('income', '후원·기타', 4),
        ('expense', '식비', 1), ('expense', '비품·소모품', 2), ('expense', '인쇄·홍보', 3),
        ('expense', '행사 운영', 4), ('expense', '교통·운송', 5), ('expense', '환불', 6),
        ('expense', '수수료', 7), ('expense', '기타', 8)
    ) d(kind, name, sort_order)
    on conflict (org_id, kind, name) do nothing;
$$;

create table if not exists public.event_fees (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    event_id bigint not null,
    participant_kind text not null check (participant_kind in ('student_paid', 'student_unpaid', 'faculty', 'external')),
    amount bigint not null check (amount between 0 and 100000000),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (fiscal_year_id, event_id) references public.events(fiscal_year_id, id),
    unique (event_id, participant_kind)
);

-- A student is picked from the roster (the name stays there); faculty and outsiders are known by name only
create table if not exists public.event_participants (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    event_id bigint not null,
    kind text not null check (kind in ('student', 'faculty', 'external')),
    student_id bigint,
    name text check (btrim(name) <> '' and char_length(name) <= 50),
    created_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (fiscal_year_id, event_id) references public.events(fiscal_year_id, id),
    foreign key (org_id, student_id) references public.students(org_id, id),
    check (case when kind = 'student' then student_id is not null and name is null
                else student_id is null and name is not null end),
    unique (event_id, student_id)
);
create unique index if not exists event_participants_one_name
    on public.event_participants (event_id, kind, name) where name is not null;

-- Whose 참가비 a deposit is, and how much of it for each. The sum may not exceed the transaction's amount.
create table if not exists public.event_payments (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    participant_id bigint not null references public.event_participants(id),
    transaction_id bigint not null references public.transactions(id),
    amount bigint not null check (amount between 1 and 100000000),
    created_at timestamptz not null default now(),
    unique (transaction_id, participant_id)
);
create index if not exists event_payments_participant on public.event_payments (participant_id);

alter table public.change_requests drop constraint if exists change_requests_kind_check;
alter table public.change_requests add constraint change_requests_kind_check
    check (kind in ('category_add', 'category_hide', 'category_show', 'event_add', 'event_hide', 'event_show',
                    'org_name', 'overdue_days', 'cabinet_name', 'cohort_fee', 'student_cohort', 'legacy_payments',
                    'event_fee'));

-- Participant names are personal data: the log never holds one
create or replace function private.write_participant_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if tg_op = 'DELETE' then
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, old.id, tg_op, to_jsonb(old) - 'name', null, auth.uid());
    else
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, new.id, tg_op, null, to_jsonb(new) - 'name', auth.uid());
    end if;
    return null;
end;
$$;

-- Participants and links are never changed, only removed; a link only while its transaction is not submitted
create or replace function private.guard_event_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if tg_op = 'UPDATE' or not exists (
        select 1 from public.transactions t
        where t.id = old.transaction_id and t.status in ('draft', 'rejected', 'cancelled')
    ) then
        raise exception '% 기록은 수정하거나 삭제할 수 없습니다', tg_table_name;
    end if;
    return old;
end;
$$;

drop trigger if exists event_fees_audit on public.event_fees;
create trigger event_fees_audit after insert or update on public.event_fees
    for each row execute function private.write_audit_log();
drop trigger if exists event_participants_audit on public.event_participants;
create trigger event_participants_audit after insert or delete on public.event_participants
    for each row execute function private.write_participant_audit();
drop trigger if exists event_payments_audit on public.event_payments;
create trigger event_payments_audit after insert or delete on public.event_payments
    for each row execute function private.write_audit_log();
drop trigger if exists event_fees_no_delete on public.event_fees;
create trigger event_fees_no_delete before delete on public.event_fees
    for each row execute function private.forbid_change();
drop trigger if exists event_fees_no_truncate on public.event_fees;
create trigger event_fees_no_truncate before truncate on public.event_fees
    for each statement execute function private.forbid_change();
drop trigger if exists event_participants_no_update on public.event_participants;
create trigger event_participants_no_update before update on public.event_participants
    for each row execute function private.forbid_change();
drop trigger if exists event_participants_no_truncate on public.event_participants;
create trigger event_participants_no_truncate before truncate on public.event_participants
    for each statement execute function private.forbid_change();
drop trigger if exists event_payments_guard on public.event_payments;
create trigger event_payments_guard before update or delete on public.event_payments
    for each row execute function private.guard_event_payment();
drop trigger if exists event_payments_no_truncate on public.event_payments;
create trigger event_payments_no_truncate before truncate on public.event_payments
    for each statement execute function private.forbid_change();

-- Register participants of an event (any officer of its open year). p_rows: [{kind: 'student', student_id} |
-- {kind: 'faculty' | 'external', name}]. Someone already registered is skipped. Returns how many were added.
create or replace function public.add_event_participants(p_event_id bigint, p_rows jsonb)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_event public.events;
    v_line bigint;
    v_added integer;
begin
    select * into v_event from public.events e where e.id = p_event_id;
    if not found or not private.can_write_year(v_event.fiscal_year_id) then
        raise exception '행사 참가자를 고칠 권한이 없습니다';
    end if;
    if v_event.hidden then
        raise exception '숨긴 행사에는 참가자를 넣을 수 없습니다';
    end if;
    if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 500 then
        raise exception '참가자는 한 번에 1~500명까지 넣을 수 있습니다';
    end if;
    -- Messages name the line, not the value: error text may reach server logs
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(e.r) <> 'object'
       or coalesce(e.r->>'kind', '') not in ('student', 'faculty', 'external')
       or case when e.r->>'kind' = 'student'
               then not exists (
                        select 1 from public.students s
                        where s.id = case when e.r->>'student_id' ~ '^[0-9]{1,18}$' then (e.r->>'student_id')::bigint end
                          and s.org_id = v_event.org_id)
               else jsonb_typeof(e.r->'name') is distinct from 'string'
                    or btrim(e.r->>'name', E' \t\r\n') = ''
                    or char_length(btrim(e.r->>'name', E' \t\r\n')) > 50 end
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 참가자가 올바르지 않습니다(학생은 명단에서, 교수·외부는 1~50자 이름)', v_line;
    end if;
    insert into public.event_participants (org_id, fiscal_year_id, event_id, kind, student_id, name)
    select v_event.org_id, v_event.fiscal_year_id, v_event.id, e.r->>'kind',
           case when e.r->>'kind' = 'student' then (e.r->>'student_id')::bigint end,
           case when e.r->>'kind' <> 'student' then btrim(e.r->>'name', E' \t\r\n') end
    from jsonb_array_elements(p_rows) e(r)
    on conflict do nothing;
    get diagnostics v_added = row_count;
    return v_added;
end;
$$;

-- Remove a participant registered by mistake. Refused once a payment of theirs is linked to a live transaction.
create or replace function public.remove_event_participant(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_p public.event_participants;
begin
    -- The lock makes a concurrent set_event_payments (which share-locks the row) wait
    select * into v_p from public.event_participants p where p.id = p_id for update;
    if not found or not private.can_write_year(v_p.fiscal_year_id) then
        raise exception '행사 참가자를 고칠 권한이 없습니다';
    end if;
    if exists (
        select 1 from public.event_payments ep join public.transactions t on t.id = ep.transaction_id
        where ep.participant_id = p_id and t.status <> 'cancelled'
    ) then
        raise exception '납부가 연결된 참가자는 뺄 수 없습니다';
    end if;
    delete from public.event_payments where participant_id = p_id;
    delete from public.event_participants where id = p_id;
end;
$$;

-- Split the caller's draft or rejected deposit among participants of its event: [{participant_id, amount}].
-- Replaces the whole list; [] removes it. Same rules as set_payment_links.
create or replace function public.set_event_payments(p_transaction_id bigint, p_links jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_transaction_id);
    v_links jsonb := p_links;
    v_found bigint;
begin
    if v_tx.author_id is distinct from auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 참가자를 연결할 수 있습니다';
    end if;
    -- [] clears on purpose; a missing list never does
    if jsonb_typeof(v_links) is distinct from 'array' or jsonb_array_length(v_links) > 100 then
        raise exception '연결할 참가자는 100명까지입니다';
    end if;
    if jsonb_array_length(v_links) > 0 then
        if v_tx.kind <> 'income' or v_tx.action <> 'record' or not exists (
            select 1 from public.categories c where c.id = v_tx.category_id and c.event_fee
        ) then
            raise exception '행사 참가비 항목의 수입 거래에만 참가자를 연결할 수 있습니다';
        end if;
        if exists (
            select 1 from jsonb_array_elements(v_links) e
            where coalesce(e->>'participant_id', '') !~ '^[0-9]{1,18}$'
               or not coalesce(case when e->>'amount' ~ '^[0-9]{1,9}$'
                                    then (e->>'amount')::bigint between 1 and 100000000 end, false)
        ) then
            raise exception '참가자별 금액은 1원 이상 1억 원 이하의 정수로 적어 주세요';
        end if;
        if (select count(distinct (e->>'participant_id')::bigint) from jsonb_array_elements(v_links) e)
           <> jsonb_array_length(v_links) then
            raise exception '같은 참가자를 두 번 연결할 수 없습니다';
        end if;
        -- The share lock makes a concurrent remove_event_participant wait
        perform 1 from public.event_participants p
        where p.id in (select (e->>'participant_id')::bigint from jsonb_array_elements(v_links) e)
          and p.org_id = v_tx.org_id and p.event_id = v_tx.event_id
        for share;
        get diagnostics v_found = row_count;
        if v_found <> jsonb_array_length(v_links) then
            raise exception '이 거래의 행사에 등록된 참가자를 고르세요';
        end if;
        if (select sum((e->>'amount')::bigint) from jsonb_array_elements(v_links) e) > v_tx.amount then
            raise exception '참가자별 연결 금액의 합이 거래 금액보다 큽니다';
        end if;
    end if;
    delete from public.event_payments where transaction_id = p_transaction_id;
    insert into public.event_payments (org_id, participant_id, transaction_id, amount)
    select v_tx.org_id, (e->>'participant_id')::bigint, p_transaction_id, (e->>'amount')::bigint
    from jsonb_array_elements(v_links) e;
end;
$$;

-- Save a draft: as in 20261216, and a row that is no longer this event's 참가비 deposit drops its participants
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
        if not (p_kind = 'income' and exists (
            select 1 from public.categories c where c.id = p_category_id and c.student_fee
        )) then
            delete from public.student_payments where transaction_id = p_id and source = 'ledger';
        end if;
        -- An event-fee link lasts only while the row stays a 참가비 deposit of the participant's event
        delete from public.event_payments ep
        where ep.transaction_id = p_id
          and not (p_kind = 'income'
                   and exists (select 1 from public.categories c where c.id = p_category_id and c.event_fee)
                   and exists (select 1 from public.event_participants p
                               where p.id = ep.participant_id and p.event_id = p_event_id));
    end if;
    return p_id;
end;
$$;

-- Submit: as in 20261216, and every participant link must still fit
create or replace function public.submit_transaction(p_id bigint)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
    v_status text;
    v_linked bigint;
    v_event_linked bigint;
begin
    if v_tx.author_id <> auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 임시저장·반려 상태에서만 제출할 수 있습니다';
    end if;
    select sum(sp.amount) into v_linked from public.student_payments sp
    where sp.transaction_id = p_id and sp.source = 'ledger';
    if v_linked is not null then
        -- a void row (취소 요청) keeps its original's 학생회비 category: links belong to record rows only
        if v_tx.kind <> 'income' or v_tx.action <> 'record' or not exists (
            select 1 from public.categories c where c.id = v_tx.category_id and c.student_fee
        ) then
            raise exception '학생회비 항목의 수입 거래에만 학생을 연결할 수 있습니다';
        end if;
        if v_linked > v_tx.amount then
            raise exception '학생별 연결 금액의 합이 거래 금액보다 큽니다';
        end if;
    end if;
    -- Links and amount are frozen from here to approval, so this check covers approval too
    select sum(ep.amount) into v_event_linked from public.event_payments ep where ep.transaction_id = p_id;
    if v_event_linked is not null then
        if v_tx.kind <> 'income' or v_tx.action <> 'record' or not exists (
            select 1 from public.categories c where c.id = v_tx.category_id and c.event_fee
        ) or exists (
            select 1 from public.event_payments ep
            join public.event_participants p on p.id = ep.participant_id
            where ep.transaction_id = p_id and p.event_id is distinct from v_tx.event_id
        ) then
            raise exception '행사 참가비 항목의 수입 거래에만, 그 행사의 참가자를 연결할 수 있습니다';
        end if;
        if v_event_linked > v_tx.amount then
            raise exception '참가자별 연결 금액의 합이 거래 금액보다 큽니다';
        end if;
    end if;
    v_status := private.first_status(v_tx.fiscal_year_id, v_tx.author_id);
    update public.transactions
    set status = v_status, rejected_reason = '', stage_entered_at = now(), submitted_at = now(),
        decided_at = null, updated_at = now()
    where id = p_id;
    return v_status;
end;
$$;

-- Requests: as in 20261216, plus the fee of an event; 행사 참가비 cannot be hidden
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
    v_cohort int := case when v_p->>'cohort' ~ '^[0-9]{4}$' then (v_p->>'cohort')::int end;
    v_student bigint := case when v_p->>'student_id' ~ '^[0-9]{1,18}$' then (v_p->>'student_id')::bigint end;
    v_hidden boolean;
    v_fee boolean;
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
        select c.hidden, c.student_fee into v_hidden, v_fee
        from public.categories c where c.id = v_id and c.org_id = p_req.org_id;
        if not found then
            raise exception '이 조직의 항목을 찾을 수 없습니다';
        end if;
        if v_hidden = (p_req.kind = 'category_hide') then
            raise exception '이미 % 항목입니다', case when v_hidden then '숨긴' else '보이는' end;
        end if;
        -- Student payments can only be linked to deposits of this category
        if p_req.kind = 'category_hide' and v_fee then
            raise exception '학생회비 항목은 숨길 수 없습니다';
        end if;
        if p_req.kind = 'category_hide' and exists (select 1 from public.categories c where c.id = v_id and c.event_fee) then
            raise exception '행사 참가비 항목은 숨길 수 없습니다';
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
    when 'cohort_fee' then
        if exists (select 1 from jsonb_object_keys(v_p) k where k not in ('cohort', 'amount')) then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        if v_cohort is null or v_cohort not between 2000 and 2100 then
            raise exception '입학년도는 2000~2100 사이로 적어 주세요';
        end if;
        if not coalesce(case when v_p->>'amount' ~ '^[0-9]{1,9}$'
                             then (v_p->>'amount')::bigint between 1 and 100000000 end, false) then
            raise exception '회비는 1원 이상 1억 원 이하의 정수로 적어 주세요';
        end if;
        if exists (select 1 from public.cohort_fees f
                   where f.org_id = p_req.org_id and f.cohort = v_cohort and f.amount = (v_p->>'amount')::bigint) then
            raise exception '지금과 같은 값입니다';
        end if;
    when 'student_cohort' then
        -- Request payloads are readable by past officers: student requests carry internal ids only, nothing else
        if exists (select 1 from jsonb_object_keys(v_p) k where k not in ('student_id', 'cohort')) then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        if v_cohort is null or v_cohort not between 2000 and 2100 then
            raise exception '입학년도는 2000~2100 사이로 적어 주세요';
        end if;
        if not exists (select 1 from public.students s where s.id = v_student and s.org_id = p_req.org_id) then
            raise exception '이 조직의 학생을 찾을 수 없습니다';
        end if;
        if exists (select 1 from public.students s where s.id = v_student and s.cohort = v_cohort) then
            raise exception '지금과 같은 값입니다';
        end if;
    when 'legacy_payments' then
        if exists (select 1 from jsonb_object_keys(v_p) k where k not in ('rows', 'note')) then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        if jsonb_typeof(v_p->'rows') is distinct from 'array' or jsonb_array_length(v_p->'rows') not between 1 and 5000 then
            raise exception '과거 납부 목록은 1~5000명이어야 합니다';
        end if;
        if (v_p ? 'note' and jsonb_typeof(v_p->'note') <> 'string') or char_length(coalesce(v_p->>'note', '')) > 200 then
            raise exception '메모는 200자까지의 문자열로 적어 주세요';
        end if;
        if exists (
            select 1 from jsonb_array_elements(v_p->'rows') e
            where jsonb_typeof(e) <> 'object'
               or exists (select 1 from jsonb_object_keys(e) k where k not in ('student_id', 'amount', 'basis'))
               or coalesce(e->>'student_id', '') !~ '^[0-9]{1,18}$'
               or coalesce(e->>'basis', '') not in ('excel', 'bank', 'none')
               or not coalesce(case when e->>'amount' ~ '^-?[0-9]{1,9}$'
                                    then abs((e->>'amount')::bigint) between 1 and 100000000 end, false)
        ) then
            raise exception '과거 납부는 학생마다 금액(0이 아닌 정수, 1억 원 이하)과 근거를 적어 주세요';
        end if;
        if exists (
            select 1 from jsonb_array_elements(v_p->'rows') e
            where not exists (select 1 from public.students s
                              where s.id = (e->>'student_id')::bigint and s.org_id = p_req.org_id)
        ) then
            raise exception '이 조직의 학생을 찾을 수 없습니다';
        end if;
        if (select count(distinct (e->>'student_id')::bigint) from jsonb_array_elements(v_p->'rows') e)
           <> jsonb_array_length(v_p->'rows') then
            raise exception '같은 학생이 목록에 두 번 있습니다';
        end if;
    when 'event_fee' then
        if exists (select 1 from jsonb_object_keys(v_p) k where k not in ('event_id', 'kind', 'amount')) then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        if not exists (
            select 1 from public.events e
            where e.id = case when v_p->>'event_id' ~ '^[0-9]{1,18}$' then (v_p->>'event_id')::bigint end
              and e.fiscal_year_id = p_req.fiscal_year_id and not e.hidden
        ) then
            raise exception '이 연도의 행사를 고르세요';
        end if;
        if coalesce(v_p->>'kind', '') not in ('student_paid', 'student_unpaid', 'faculty', 'external') then
            raise exception '참가 대상(학생 납부·학생 미납·교수·외부)을 고르세요';
        end if;
        -- 0 = 면제
        if not coalesce(case when v_p->>'amount' ~ '^[0-9]{1,9}$'
                             then (v_p->>'amount')::bigint between 0 and 100000000 end, false) then
            raise exception '참가비는 0원 이상 1억 원 이하의 정수로 적어 주세요';
        end if;
        if exists (select 1 from public.event_fees f
                   where f.event_id = (v_p->>'event_id')::bigint and f.participant_kind = v_p->>'kind'
                     and f.amount = (v_p->>'amount')::bigint) then
            raise exception '지금과 같은 값입니다';
        end if;
    else
        raise exception '알 수 없는 변경 요청입니다';
    end case;
end;
$$;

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
    when 'cohort_fee' then
        insert into public.cohort_fees (org_id, cohort, amount)
        values (p_req.org_id, (v_p->>'cohort')::smallint, (v_p->>'amount')::bigint)
        on conflict (org_id, cohort) do update set amount = excluded.amount, updated_at = now();
    when 'student_cohort' then
        update public.students set cohort = (v_p->>'cohort')::smallint, updated_at = now()
        where id = (v_p->>'student_id')::bigint and org_id = p_req.org_id;
    when 'legacy_payments' then
        insert into public.student_payments (org_id, student_id, source, amount, basis, request_id)
        select p_req.org_id, (e->>'student_id')::bigint, 'legacy', (e->>'amount')::bigint, e->>'basis', p_req.id
        from jsonb_array_elements(v_p->'rows') e;
    when 'event_fee' then
        insert into public.event_fees (org_id, fiscal_year_id, event_id, participant_kind, amount)
        values (p_req.org_id, p_req.fiscal_year_id, (v_p->>'event_id')::bigint, v_p->>'kind', (v_p->>'amount')::bigint)
        on conflict (event_id, participant_kind) do update set amount = excluded.amount, updated_at = now();
    end case;
end;
$$;

-- Tables: signed-in users only read; writes happen inside the RPCs above and approved change requests
alter table public.event_fees enable row level security;
alter table public.event_participants enable row level security;
alter table public.event_payments enable row level security;

revoke all on public.event_fees, public.event_participants, public.event_payments from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.event_fees, public.event_participants, public.event_payments from authenticated;
grant select on public.event_fees, public.event_participants, public.event_payments to authenticated;

drop policy if exists "members_read_event_fees" on public.event_fees;
create policy "members_read_event_fees"
    on public.event_fees for select to authenticated
    using ((select private.is_org_member(org_id)));
drop policy if exists "roster_readers_read_event_participants" on public.event_participants;
create policy "roster_readers_read_event_participants"
    on public.event_participants for select to authenticated
    using ((select private.can_read_roster(org_id)));
-- A link of someone's unsubmitted draft stays hidden with that draft
drop policy if exists "roster_readers_read_event_payments" on public.event_payments;
create policy "roster_readers_read_event_payments"
    on public.event_payments for select to authenticated
    using ((select private.can_read_roster(org_id))
           and exists (select 1 from public.transactions t where t.id = transaction_id));

-- History follows the row it describes; removed participants and links are judged from the logged row itself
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
                   private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
                   and (coalesce(new_row, old_row)->>'transaction_id' is null
                        or exists (select 1 from public.transactions t
                                   where t.id = (coalesce(new_row, old_row)->>'transaction_id')::bigint))
               when 'bank_rows' then private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
               when 'event_fees' then exists (select 1 from public.event_fees f where f.id = row_id)
               when 'event_participants' then private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
               when 'event_payments' then
                   private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
                   and exists (select 1 from public.transactions t
                               where t.id = (coalesce(new_row, old_row)->>'transaction_id')::bigint)
               else false
           end);

revoke all on function private.write_participant_audit() from public, anon, authenticated;
revoke all on function private.guard_event_payment() from public, anon, authenticated;
revoke all on function public.add_event_participants(bigint, jsonb) from public, anon;
revoke all on function public.remove_event_participant(bigint) from public, anon;
revoke all on function public.set_event_payments(bigint, jsonb) from public, anon;
grant execute on function public.add_event_participants(bigint, jsonb) to authenticated;
grant execute on function public.remove_event_participant(bigint) to authenticated;
grant execute on function public.set_event_payments(bigint, jsonb) to authenticated;

commit;
