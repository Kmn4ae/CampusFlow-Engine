-- Three fixes from the 2026-12-22 audit. Function bodies only: no table, policy, signature or grant changes.
--   1. reorder_categories locks its rows for no key update. for update also waits for the key-share lock a budget line
--      holds on its category, so a reorder and a budget save could deadlock.
--   2. A write refused because the close of the year has been requested says so. Thirteen functions answered with a
--      permission or not-found text; private.refuse_if_frozen names the freeze, to active officers of that year only.
--   3. approve_budget looks at the seat again once it holds the year row: it may have waited for an invite that filled it.
-- Run after 20261227. Do not run earlier migrations again (these functions would return to their old bodies).
-- Safe to rerun.
begin;

-- Before a write is refused: names the freeze as the reason, but only to an active officer of that year. Anyone else
-- gets the refusal they always got, so nobody learns from it that another organization is closing its year.
create or replace function private.refuse_if_frozen(p_year bigint)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
    if exists (
        select 1
        from public.fiscal_year_closings c
        join public.memberships m on m.fiscal_year_id = c.fiscal_year_id
        where c.fiscal_year_id = p_year
          and c.status = 'requested'
          and m.user_id = auth.uid()
          and m.status = 'active'
    ) then
        raise exception '마감 요청 중에는 장부를 바꿀 수 없습니다';
    end if;
end;
$$;

revoke all on function private.refuse_if_frozen(bigint) from public, anon, authenticated;

-- Loads a transaction for a state change, locked, and checks the year is writable by the caller
create or replace function private.lock_transaction(p_id bigint)
returns public.transactions
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions;
begin
    select * into v_tx from public.transactions where id = p_id for update;
    if not found or not private.can_read_year(v_tx.fiscal_year_id)
       or (v_tx.submitted_at is null and v_tx.author_id <> auth.uid()) then
        raise exception '거래를 찾을 수 없습니다';
    end if;
    if not private.can_write_year(v_tx.fiscal_year_id) then
        perform private.refuse_if_frozen(v_tx.fiscal_year_id);
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    return v_tx;
end;
$$;

-- Locks an approved row for a correction and drops an unsubmitted correction its departed author left behind
create or replace function private.lock_original(p_id bigint)
returns public.transactions
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_orig public.transactions;
begin
    select * into v_orig from public.transactions where id = p_id for update;
    if not found or not private.can_revise(v_orig) then
        perform private.refuse_if_frozen(v_orig.fiscal_year_id);
        raise exception '승인된 거래의 작성자(또는 작성자가 물러난 경우 그 연도 임원)만 수정·취소를 요청할 수 있습니다';
    end if;
    update public.transactions r
    set status = 'cancelled', decided_at = now(), updated_at = now()
    where r.replaces_id = p_id and private.is_abandoned(r);
    return v_orig;
end;
$$;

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
        perform private.refuse_if_frozen(p_fiscal_year_id);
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
        -- A refund link lasts only while the row stays in the 학생 환불 category (which is an expense one)
        if not exists (select 1 from public.categories c where c.id = p_category_id and c.student_refund) then
            delete from public.student_refunds where transaction_id = p_id;
        end if;
    end if;
    return p_id;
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
        perform private.refuse_if_frozen(v_req.fiscal_year_id);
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
        perform private.refuse_if_frozen(p_fiscal_year_id);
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

-- Category display order (step 1-2 follow-up): changed directly by any officer of the open year, audited.
-- p_ids: every category of that kind in the organization (hidden ones too), in the new order.
create or replace function public.reorder_categories(p_fiscal_year_id bigint, p_kind text, p_ids bigint[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_org bigint;
    v_all bigint[];
begin
    select y.org_id into v_org from public.fiscal_years y where y.id = p_fiscal_year_id;
    if not found or auth.uid() is null or not private.can_write_year(p_fiscal_year_id) then
        perform private.refuse_if_frozen(p_fiscal_year_id);
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    if p_kind is null or p_kind not in ('income', 'expense') then
        raise exception '알 수 없는 항목 종류입니다';
    end if;
    -- Lock in id order so two concurrent reorders queue instead of deadlocking. Not for update: that also waits for the
    -- key-share lock a budget line takes on its category (foreign key), and a budget save takes those in any order.
    select coalesce(array_agg(c.id order by c.id), '{}') into v_all
    from (select id from public.categories where org_id = v_org and kind = p_kind order by id for no key update) c;
    -- Same ids as a set: a gap, a repeat, a null or another org's id makes the sorted arrays differ.
    if (select coalesce(array_agg(x order by x), '{}') from unnest(p_ids) x) is distinct from v_all then
        raise exception '항목 목록이 바뀌었습니다. 화면을 새로고침해 주세요';
    end if;
    update public.categories c set sort_order = o.ord::smallint
    from unnest(p_ids) with ordinality o(id, ord)
    where c.id = o.id and c.sort_order is distinct from o.ord::smallint;
end;
$$;

create or replace function public.import_roster(p_org bigint, p_rows jsonb, p_cohort_digits integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_line bigint;
    v_added bigint;
    v_updated bigint;
    v_unknown bigint;
begin
    -- One roster merge per organization at a time; the permission check comes after the wait, so a membership
    -- revoked or a year closed meanwhile is seen
    perform pg_advisory_xact_lock(hashtextextended('campusflow.import_roster:' || p_org, 0));
    if not exists (
        select 1 from public.fiscal_years y
        where y.org_id = p_org and y.status = 'open' and private.can_write_year(y.id)
    ) then
        perform private.refuse_if_frozen((select y.id from public.fiscal_years y where y.org_id = p_org and y.status = 'open'));
        raise exception '학생 명단을 고칠 권한이 없습니다';
    end if;
    -- An empty list would turn every enrolled student into unknown
    if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 5000 then
        raise exception '명단은 1~5000명이어야 합니다';
    end if;
    if p_cohort_digits is null or p_cohort_digits not in (2, 4) then
        raise exception '학번 앞 몇 자리가 입학년도인지(2 또는 4) 고르세요';
    end if;
    -- Messages name the line, not the value: error text may reach server logs
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(e.r) <> 'object' or coalesce(btrim(e.r->>'student_no'), '') !~ '^[0-9]{4,15}$'
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 학번이 올바르지 않습니다(숫자 4~15자리)', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(e.r->'name') is distinct from 'string'
       or btrim(e.r->>'name', E' \t\r\n') = '' or char_length(btrim(e.r->>'name', E' \t\r\n')) > 50
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 이름이 비었거나 50자를 넘습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where coalesce(e.r->>'status', '') not in ('enrolled', 'leave', 'graduated', 'withdrawn', 'transferred_out', 'unknown')
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 학적 상태가 올바르지 않습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where p_cohort_digits = 4 and left(btrim(e.r->>'student_no'), 4)::int not between 2000 and 2100
      -- only new 학번 take a cohort from the file; known students keep theirs
      and not exists (select 1 from public.students s where s.org_id = p_org and s.student_no = btrim(e.r->>'student_no'))
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 학번에서 입학년도(2000~2100)를 읽을 수 없습니다', v_line;
    end if;
    select max(e.n) into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    group by btrim(e.r->>'student_no') having count(*) > 1
    order by max(e.n) limit 1;
    if found then
        raise exception '%번째 줄의 학번이 앞줄과 겹칩니다', v_line;
    end if;

    insert into public.students (org_id, student_no, name, status, cohort)
    select p_org, r.no, r.name, r.status,
           case p_cohort_digits when 4 then left(r.no, 4)::int else 2000 + left(r.no, 2)::int end
    from (select btrim(x.student_no) as no, btrim(x.name, E' \t\r\n') as name, x.status
          from jsonb_to_recordset(p_rows) x(student_no text, name text, status text)) r
    where not exists (select 1 from public.students s where s.org_id = p_org and s.student_no = r.no);
    get diagnostics v_added = row_count;

    update public.students s set name = r.name, status = r.status, updated_at = now()
    from (select btrim(x.student_no) as no, btrim(x.name, E' \t\r\n') as name, x.status
          from jsonb_to_recordset(p_rows) x(student_no text, name text, status text)) r
    where s.org_id = p_org and s.student_no = r.no and (s.name, s.status) is distinct from (r.name, r.status);
    get diagnostics v_updated = row_count;

    update public.students s set status = 'unknown', updated_at = now()
    where s.org_id = p_org and s.status in ('enrolled', 'leave')
      and not exists (select 1 from jsonb_array_elements(p_rows) e where btrim(e->>'student_no') = s.student_no);
    get diagnostics v_unknown = row_count;

    return jsonb_build_object('added', v_added, 'updated', v_updated, 'unknown', v_unknown);
end;
$$;

create or replace function public.update_student(
    p_id bigint, p_name text, p_status text, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_s public.students;
    v_name text := btrim(coalesce(p_name, ''), E' \t\r\n');
begin
    select * into v_s from public.students where id = p_id for update;
    if not found or not private.can_read_roster(v_s.org_id) then
        raise exception '학생을 찾을 수 없습니다';
    end if;
    if not exists (
        select 1 from public.fiscal_years y
        where y.org_id = v_s.org_id and y.status = 'open' and private.can_write_year(y.id)
    ) then
        perform private.refuse_if_frozen((select y.id from public.fiscal_years y where y.org_id = v_s.org_id and y.status = 'open'));
        raise exception '학생 명단을 고칠 권한이 없습니다';
    end if;
    if v_s.updated_at is distinct from p_expected_updated_at then
        raise exception '학생 정보가 바뀌었습니다. 화면을 새로고침해 주세요';
    end if;
    if v_name = '' or char_length(v_name) > 50 then
        raise exception '이름은 1~50자로 적어 주세요';
    end if;
    if coalesce(p_status, '') not in ('enrolled', 'leave', 'graduated', 'withdrawn', 'transferred_out', 'unknown') then
        raise exception '학적 상태가 올바르지 않습니다';
    end if;
    update public.students set name = v_name, status = p_status, updated_at = now() where id = p_id;
end;
$$;

-- Add a statement, oldest row first (the API returns it that way). Any officer of the open year. Refused whole when a
-- row is malformed or the balances do not chain: balance(i) = balance(i-1) - out(i) + in(i), times never going back.
-- Rows already stored are skipped. A file that touches nothing stored and does not continue it (the first balance
-- before is no stored balance, nor the last balance a stored balance before) is refused unless p_allow_gap: a month may
-- be missing. Returns {added, skipped}.
create or replace function public.import_bank_rows(p_org bigint, p_rows jsonb, p_allow_gap boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_line bigint;
    v_added bigint;
    v_n integer;
    v_had boolean;
    v_overlap bigint;
    v_first_ts timestamptz;
    v_first_before bigint;
    v_last_ts timestamptz;
    v_last_bal bigint;
begin
    perform pg_advisory_xact_lock(hashtextextended('campusflow.import_bank_rows:' || p_org, 0));
    if not exists (
        select 1 from public.fiscal_years y
        where y.org_id = p_org and y.status = 'open' and private.can_write_year(y.id)
    ) then
        perform private.refuse_if_frozen((select y.id from public.fiscal_years y where y.org_id = p_org and y.status = 'open'));
        raise exception '은행 거래내역을 가져올 권한이 없습니다';
    end if;
    if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 5000 then
        raise exception '거래내역은 1~5000건이어야 합니다';
    end if;
    -- Messages name the line, never a value: error text may reach server logs
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(e.r) <> 'object' order by e.n limit 1;
    if found then
        raise exception '%번째 줄이 올바르지 않습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where exists (select 1 from jsonb_object_keys(e.r) k
                  where k not in ('occurred_at', 'type_label', 'counterparty', 'remit_memo',
                                  'out_amount', 'in_amount', 'balance'))
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄에 알 수 없는 항목이 있습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where coalesce(e.r->>'occurred_at', '') !~
              '^20[0-9]{2}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$'
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 거래일시가 올바르지 않습니다', v_line;
    end if;
    -- the pattern allows 02-30; a separate pass, so the cast never sees a malformed string
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where substr(e.r->>'occurred_at', 9, 2)::int > extract(day from
              make_date(substr(e.r->>'occurred_at', 1, 4)::int, substr(e.r->>'occurred_at', 6, 2)::int, 1)
              + interval '1 month - 1 day')::int
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 거래일시가 올바르지 않습니다', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where coalesce(e.r->>'out_amount', '') !~ '^[0-9]{1,12}$'
       or coalesce(e.r->>'in_amount', '') !~ '^[0-9]{1,12}$'
       or coalesce(e.r->>'balance', '') !~ '^[0-9]{1,12}$'
       -- the casts run only for rows whose three numbers already passed the pattern
       or (case when (e.r->>'out_amount') ~ '^[0-9]{1,12}$' and (e.r->>'in_amount') ~ '^[0-9]{1,12}$'
                then ((e.r->>'out_amount')::bigint > 0) = ((e.r->>'in_amount')::bigint > 0) end)
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 금액이 올바르지 않습니다(출금과 입금 중 하나만 0보다 커야 합니다)', v_line;
    end if;
    select e.n into v_line from jsonb_array_elements(p_rows) with ordinality e(r, n)
    where jsonb_typeof(coalesce(e.r->'type_label', '""')) <> 'string' or char_length(coalesce(e.r->>'type_label', '')) > 30
       or jsonb_typeof(coalesce(e.r->'counterparty', '""')) <> 'string' or char_length(coalesce(e.r->>'counterparty', '')) > 100
       or jsonb_typeof(coalesce(e.r->'remit_memo', '""')) <> 'string' or char_length(coalesce(e.r->>'remit_memo', '')) > 100
    order by e.n limit 1;
    if found then
        raise exception '%번째 줄의 적요·보낸분·송금메모가 올바르지 않습니다', v_line;
    end if;
    select c.n into v_line from (
        select e.n,
               (e.r->>'balance')::bigint as bal, (e.r->>'in_amount')::bigint as i, (e.r->>'out_amount')::bigint as o,
               (e.r->>'occurred_at')::timestamp as ts,
               lag((e.r->>'balance')::bigint) over (order by e.n) as pbal,
               lag((e.r->>'occurred_at')::timestamp) over (order by e.n) as pts
        from jsonb_array_elements(p_rows) with ordinality e(r, n)) c
    where c.pbal is not null and (c.pbal - c.o + c.i <> c.bal or c.ts < c.pts)
    order by c.n limit 1;
    if found then
        raise exception '%번째 줄에서 잔액이 앞줄과 이어지지 않거나 시간 순서가 아닙니다', v_line;
    end if;

    v_n := jsonb_array_length(p_rows);
    select (r->>'occurred_at')::timestamp at time zone 'Asia/Seoul',
           (r->>'balance')::bigint - (r->>'in_amount')::bigint + (r->>'out_amount')::bigint
      into v_first_ts, v_first_before from jsonb_array_elements(p_rows) with ordinality e(r, n) where e.n = 1;
    select (r->>'occurred_at')::timestamp at time zone 'Asia/Seoul', (r->>'balance')::bigint
      into v_last_ts, v_last_bal from jsonb_array_elements(p_rows) with ordinality e(r, n) where e.n = v_n;
    select exists (select 1 from public.bank_rows where org_id = p_org) into v_had;
    select count(*) into v_overlap
    from jsonb_to_recordset(p_rows) b(occurred_at text, out_amount bigint, in_amount bigint, balance bigint)
    join public.bank_rows s on s.org_id = p_org and s.occurred_at = (b.occurred_at::timestamp at time zone 'Asia/Seoul')
        and s.out_amount = b.out_amount and s.in_amount = b.in_amount and s.balance = b.balance;
    if v_had and v_overlap = 0 and p_allow_gap is not true and not exists (
        select 1 from public.bank_rows s
        where s.org_id = p_org
          and ((s.balance = v_first_before and s.occurred_at <= v_first_ts)
               or (s.balance - s.in_amount + s.out_amount = v_last_bal and s.occurred_at >= v_last_ts))
    ) then
        raise exception '가져온 내역이 이미 있는 내역과 이어지지 않습니다(빠진 기간이 있을 수 있습니다)';
    end if;

    insert into public.bank_rows (org_id, occurred_at, seq, type_label, counterparty, remit_memo,
                                  out_amount, in_amount, balance, imported_by)
    select p_org, b.ts, b.seq, b.type_label, b.counterparty, b.remit_memo, b.o, b.i, b.bal, (select auth.uid())
    from (select (e.r->>'occurred_at')::timestamp at time zone 'Asia/Seoul' as ts,
                 btrim(coalesce(e.r->>'type_label', '')) as type_label,
                 btrim(coalesce(e.r->>'counterparty', '')) as counterparty,
                 btrim(coalesce(e.r->>'remit_memo', '')) as remit_memo,
                 (e.r->>'out_amount')::bigint as o, (e.r->>'in_amount')::bigint as i, (e.r->>'balance')::bigint as bal,
                 row_number() over (partition by (e.r->>'occurred_at')::timestamp, (e.r->>'out_amount')::bigint,
                                    (e.r->>'in_amount')::bigint, (e.r->>'balance')::bigint order by e.n) - 1 as seq,
                 e.n as n
          from jsonb_array_elements(p_rows) with ordinality e(r, n)) b
    -- ids are handed out in the order the rows arrive here; the window above sorts its rows by amount, so without this
    -- the rows of one second would get ids by amount instead of by their place in the file (oldest first)
    order by b.n
    on conflict (org_id, occurred_at, out_amount, in_amount, balance, seq) do nothing;
    get diagnostics v_added = row_count;
    return jsonb_build_object('added', v_added, 'skipped', v_n - v_added);
end;
$$;

-- Pair a bank row with a ledger transaction: same direction (withdrawal = expense, deposit = income) and the same
-- amount, a submitted or approved record (not a draft, a rejected, cancelled or replaced one, not a void request),
-- in the open year the caller works in. Pairing again replaces the old pair. The date gap is the screen's business.
create or replace function public.link_bank_row(p_row bigint, p_tx bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    r public.bank_rows;
    t public.transactions;
begin
    select * into r from public.bank_rows where id = p_row;
    if not found or not private.can_read_roster(r.org_id) then
        raise exception '은행 내역을 찾을 수 없습니다';
    end if;
    -- Lock order transaction, then bank row: releasing the pairing (a trigger of the transaction update) takes the same order.
    -- The share lock makes a cancel or revision of the transaction wait for this pairing instead of slipping in between
    select * into t from public.transactions where id = p_tx for share;
    if not found or t.org_id <> r.org_id or not private.can_write_year(t.fiscal_year_id) then
        perform private.refuse_if_frozen(t.fiscal_year_id);
        raise exception '거래를 찾을 수 없습니다';
    end if;
    select * into r from public.bank_rows where id = p_row for update;
    if t.action <> 'record' or t.status not in ('confirming', 'approving', 'approved') then
        raise exception '제출된 거래만 연결할 수 있습니다';
    end if;
    if t.kind <> (case when r.out_amount > 0 then 'expense' else 'income' end)
       or t.amount <> (case when r.out_amount > 0 then r.out_amount else r.in_amount end) then
        raise exception '출금·입금 방향과 금액이 같은 거래만 연결할 수 있습니다';
    end if;
    begin
        update public.bank_rows set transaction_id = p_tx where id = p_row;
    exception when unique_violation then
        raise exception '이미 다른 은행 내역과 연결된 거래입니다';
    end;
end;
$$;

create or replace function public.unlink_bank_row(p_row bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    r public.bank_rows;
begin
    select * into r from public.bank_rows where id = p_row for update;
    if not found or not private.can_read_roster(r.org_id) then
        raise exception '은행 내역을 찾을 수 없습니다';
    end if;
    if not exists (
        select 1 from public.fiscal_years y
        where y.org_id = r.org_id and y.status = 'open' and private.can_write_year(y.id)
    ) then
        perform private.refuse_if_frozen((select y.id from public.fiscal_years y where y.org_id = r.org_id and y.status = 'open'));
        raise exception '은행 내역을 고칠 권한이 없습니다';
    end if;
    update public.bank_rows set transaction_id = null where id = p_row and transaction_id is not null;
end;
$$;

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
        perform private.refuse_if_frozen(v_event.fiscal_year_id);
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
        perform private.refuse_if_frozen(v_p.fiscal_year_id);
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

-- Approve a draft: the 학회장 seat (the 부학회장 while it is empty), who may be the author. The previous approved version
-- becomes superseded in the same transaction. p_expected_updated_at (optional) is the version the approver was shown:
-- when given, a draft edited since then is refused, so nobody approves lines they have not seen.
create or replace function public.approve_budget(p_budget_id bigint, p_expected_updated_at timestamptz default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    b public.budgets;
begin
    select * into b from public.budgets where id = p_budget_id;
    -- an unknown id and a missing right answer the same way, so ids cannot be probed
    if v_uid is null or not found or v_uid is distinct from coalesce(private.seat_holder(b.fiscal_year_id, 'approve'),
                                                                       private.seat_holder(b.fiscal_year_id, 'proxy')) then
        raise exception '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다';
    end if;
    -- the seat again after the lock: this may have waited for an invite that filled it
    perform 1 from public.fiscal_years y where y.id = b.fiscal_year_id for no key update;
    if v_uid is distinct from coalesce(private.seat_holder(b.fiscal_year_id, 'approve'),
                                       private.seat_holder(b.fiscal_year_id, 'proxy')) then
        raise exception '예산 승인은 학회장(공석이면 부학회장)만 할 수 있습니다';
    end if;
    if not private.can_write_year(b.fiscal_year_id) then
        raise exception '이 연도 예산은 지금 승인할 수 없습니다(열려 있고 마감 요청이 없는 연도만)';
    end if;
    select * into b from public.budgets where id = p_budget_id for update;
    if b.status <> 'draft' then
        raise exception '임시 예산만 승인할 수 있습니다';
    end if;
    if p_expected_updated_at is not null and b.updated_at is distinct from p_expected_updated_at then
        raise exception '예산 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if not exists (select 1 from public.budget_lines l where l.budget_id = b.id) then
        raise exception '항목이 없는 예산은 승인할 수 없습니다';
    end if;
    -- the old approved version first: only one approved version per year may exist at any moment
    update public.budgets set status = 'superseded', updated_by = v_uid, updated_at = now()
    where fiscal_year_id = b.fiscal_year_id and status = 'approved';
    update public.budgets set status = 'approved', approved_by = v_uid, approved_at = now(), updated_by = v_uid, updated_at = now()
    where id = b.id;
end;
$$;

commit;
