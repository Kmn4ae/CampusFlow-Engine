-- Step 3 of the student-council ledger: the student roster and student fees.
-- Students are per organization (학번, name, 학적 상태 only: no phone or other columns). The roster comes from the
-- department's spreadsheet (column mapping happens in the browser) and is merged by 학번 by any officer of the open
-- year. Each 학번 year (cohort) has one fee. A deposit is one ledger transaction of the 학생회비 category; its author
-- links it to students (amount per student) and the links are confirmed and approved with the transaction.
-- Payments from before the app (legacy) and fee amounts go through the change-request approval flow.
-- Only officers of the open or pending year read the roster; past officers do not.
-- Apply after 20261215_evidence.sql. Safe to run more than once.
begin;

-- The one income category that student payments may be linked to
alter table public.categories add column if not exists student_fee boolean not null default false;
update public.categories set student_fee = true where kind = 'income' and name = '학생회비' and not student_fee;
create unique index if not exists categories_one_student_fee on public.categories (org_id) where student_fee;

create or replace function private.seed_default_categories(p_org bigint)
returns void
language sql
security definer
set search_path = ''
as $$
    insert into public.categories (org_id, kind, name, sort_order, student_fee)
    select p_org, d.kind, d.name, d.sort_order, d.kind = 'income' and d.name = '학생회비'
    from (values
        ('income', '학생회비', 1), ('income', '학교·학과 지원금', 2), ('income', '행사 참가비', 3),
        ('income', '후원·기타', 4),
        ('expense', '식비', 1), ('expense', '비품·소모품', 2), ('expense', '인쇄·홍보', 3),
        ('expense', '행사 운영', 4), ('expense', '교통·운송', 5), ('expense', '환불', 6),
        ('expense', '수수료', 7), ('expense', '기타', 8)
    ) d(kind, name, sort_order)
    on conflict (org_id, kind, name) do nothing;
$$;

-- 학적 상태: enrolled 재학, leave 휴학, graduated 졸업, withdrawn 제적·자퇴, unknown 상태 확인 필요
-- (was on the roster, missing from the latest one). Only the current value is kept; the audit log has the history.
create table if not exists public.students (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    student_no text not null check (student_no ~ '^[0-9]{4,15}$'),
    name text not null check (btrim(name) <> '' and char_length(name) <= 50),
    status text not null check (status in ('enrolled', 'leave', 'graduated', 'withdrawn', 'unknown')),
    cohort smallint not null check (cohort between 2000 and 2100),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    unique (org_id, student_no),
    unique (org_id, id)
);

create table if not exists public.cohort_fees (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    cohort smallint not null check (cohort between 2000 and 2100),
    amount bigint not null check (amount between 1 and 100000000),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    unique (org_id, cohort)
);

-- ledger: part of a 학생회비 deposit (follows its transaction while it is a draft, counts once approved).
-- legacy: paid before the app, added by an approved change request; a correction is another (negative) entry.
create table if not exists public.student_payments (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    student_id bigint not null,
    source text not null check (source in ('ledger', 'legacy')),
    transaction_id bigint references public.transactions(id),
    amount bigint not null check (abs(amount) between 1 and 100000000),
    basis text check (basis in ('excel', 'bank', 'none')),
    request_id bigint references public.change_requests(id),
    created_at timestamptz not null default now(),
    foreign key (org_id, student_id) references public.students(org_id, id),
    check (source <> 'ledger'
           or (amount > 0 and transaction_id is not null and basis is null and request_id is null)),
    check (source <> 'legacy'
           or (amount <> 0 and transaction_id is null and basis is not null and request_id is not null))
);
create unique index if not exists student_payments_one_link
    on public.student_payments (transaction_id, student_id) where source = 'ledger';
create index if not exists student_payments_student on public.student_payments (student_id);

-- Change requests: fee per cohort, a student's cohort, and a list of past payments
alter table public.change_requests drop constraint if exists change_requests_kind_check;
alter table public.change_requests add constraint change_requests_kind_check
    check (kind in ('category_add', 'category_hide', 'category_show', 'event_add', 'event_hide', 'event_show',
                    'org_name', 'overdue_days', 'cabinet_name', 'cohort_fee', 'student_cohort', 'legacy_payments'));

-- Audit: link rows of a draft are deleted when the draft changes, so deletions are logged too
alter table public.audit_log drop constraint if exists audit_log_op_check;
alter table public.audit_log add constraint audit_log_op_check check (op in ('INSERT', 'UPDATE', 'DELETE'));

create or replace function private.write_audit_log()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if tg_op = 'DELETE' then
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, old.id, tg_op, to_jsonb(old), null, auth.uid());
    else
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, new.id, tg_op,
                case when tg_op = 'UPDATE' then to_jsonb(old) end, to_jsonb(new), auth.uid());
    end if;
    return null;
end;
$$;

-- Names are personal data: the student log keeps only that a name changed, never a name
create or replace function private.write_student_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
    values (tg_table_name, new.id, tg_op,
            case when tg_op = 'UPDATE' then to_jsonb(old) - 'name' end,
            (to_jsonb(new) - 'name')
                || case when tg_op = 'UPDATE' and old.name is distinct from new.name
                        then jsonb_build_object('name', '변경됨') else '{}'::jsonb end,
            auth.uid());
    return null;
end;
$$;

-- Payment rows are never changed; only a draft's ledger links may be removed (to be replaced)
create or replace function private.guard_student_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if tg_op = 'UPDATE' or old.source <> 'ledger' or not exists (
        select 1 from public.transactions t where t.id = old.transaction_id and t.status in ('draft', 'rejected')
    ) then
        raise exception '% 기록은 수정하거나 삭제할 수 없습니다', tg_table_name;
    end if;
    return old;
end;
$$;

drop trigger if exists students_audit on public.students;
create trigger students_audit after insert or update on public.students
    for each row execute function private.write_student_audit();
drop trigger if exists cohort_fees_audit on public.cohort_fees;
create trigger cohort_fees_audit after insert or update on public.cohort_fees
    for each row execute function private.write_audit_log();
drop trigger if exists student_payments_audit on public.student_payments;
create trigger student_payments_audit after insert or delete on public.student_payments
    for each row execute function private.write_audit_log();
drop trigger if exists students_no_delete on public.students;
create trigger students_no_delete before delete on public.students
    for each row execute function private.forbid_change();
drop trigger if exists students_no_truncate on public.students;
create trigger students_no_truncate before truncate on public.students
    for each statement execute function private.forbid_change();
drop trigger if exists cohort_fees_no_delete on public.cohort_fees;
create trigger cohort_fees_no_delete before delete on public.cohort_fees
    for each row execute function private.forbid_change();
drop trigger if exists cohort_fees_no_truncate on public.cohort_fees;
create trigger cohort_fees_no_truncate before truncate on public.cohort_fees
    for each statement execute function private.forbid_change();
drop trigger if exists student_payments_guard on public.student_payments;
create trigger student_payments_guard before update or delete on public.student_payments
    for each row execute function private.guard_student_payment();
drop trigger if exists student_payments_no_truncate on public.student_payments;
create trigger student_payments_no_truncate before truncate on public.student_payments
    for each statement execute function private.forbid_change();

-- For RLS: officers of the organization's open or pending (next, awaiting handover) year read the roster
create or replace function private.can_read_roster(p_org bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.fiscal_years y
        join public.memberships m on m.fiscal_year_id = y.id
        where y.org_id = p_org
          and y.status in ('open', 'pending')
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- Merge the department's roster by 학번 (any officer of the open year; the screen showed the same preview).
-- p_rows: [{student_no, name, status}] for the whole file. New 학번 are added with the cohort read from the
-- first p_cohort_digits digits (2: 21… = 2021, 4: 2021…); a known 학번 gets the file's name and status (its cohort
-- only changes by request); enrolled or on-leave students missing from the file become unknown. Nothing is deleted.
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
    where coalesce(e.r->>'status', '') not in ('enrolled', 'leave', 'graduated', 'withdrawn', 'unknown')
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

-- Fix one student's name or 학적 상태 (any officer of the open year). p_expected_updated_at: the row the screen showed.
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
        raise exception '학생 명단을 고칠 권한이 없습니다';
    end if;
    if v_s.updated_at is distinct from p_expected_updated_at then
        raise exception '학생 정보가 바뀌었습니다. 화면을 새로고침해 주세요';
    end if;
    if v_name = '' or char_length(v_name) > 50 then
        raise exception '이름은 1~50자로 적어 주세요';
    end if;
    if coalesce(p_status, '') not in ('enrolled', 'leave', 'graduated', 'withdrawn', 'unknown') then
        raise exception '학적 상태가 올바르지 않습니다';
    end if;
    update public.students set name = v_name, status = p_status, updated_at = now() where id = p_id;
end;
$$;

-- Link the caller's draft or rejected 학생회비 deposit to students: [{student_id, amount}], replacing the links it
-- had ([] removes them). The total may be less than the deposit (the rest shows as 미연결 입금), never more.
create or replace function public.set_payment_links(p_id bigint, p_links jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
    v_links jsonb := p_links;
begin
    if v_tx.author_id is distinct from auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 학생을 연결할 수 있습니다';
    end if;
    -- [] clears on purpose; a missing list never does
    if jsonb_typeof(v_links) is distinct from 'array' or jsonb_array_length(v_links) > 100 then
        raise exception '연결할 학생은 100명까지입니다';
    end if;
    if jsonb_array_length(v_links) > 0 then
        -- a void row (취소 요청) keeps its original's 학생회비 category: links belong to record rows only
        if v_tx.kind <> 'income' or v_tx.action <> 'record' or not exists (
            select 1 from public.categories c where c.id = v_tx.category_id and c.student_fee
        ) then
            raise exception '학생회비 항목의 수입 거래에만 학생을 연결할 수 있습니다';
        end if;
        if exists (
            select 1 from jsonb_array_elements(v_links) e
            where coalesce(e->>'student_id', '') !~ '^[0-9]{1,18}$'
               or not coalesce(case when e->>'amount' ~ '^[0-9]{1,9}$'
                                    then (e->>'amount')::bigint between 1 and 100000000 end, false)
        ) then
            raise exception '학생별 금액은 1원 이상 1억 원 이하의 정수로 적어 주세요';
        end if;
        if exists (
            select 1 from jsonb_array_elements(v_links) e
            where not exists (select 1 from public.students s
                              where s.id = (e->>'student_id')::bigint and s.org_id = v_tx.org_id)
        ) then
            raise exception '이 조직의 학생을 찾을 수 없습니다';
        end if;
        if (select count(distinct (e->>'student_id')::bigint) from jsonb_array_elements(v_links) e)
           <> jsonb_array_length(v_links) then
            raise exception '같은 학생을 두 번 연결할 수 없습니다';
        end if;
        if (select sum((e->>'amount')::bigint) from jsonb_array_elements(v_links) e) > v_tx.amount then
            raise exception '학생별 연결 금액의 합이 거래 금액보다 큽니다';
        end if;
    end if;
    delete from public.student_payments where transaction_id = p_id and source = 'ledger';
    insert into public.student_payments (org_id, student_id, source, transaction_id, amount)
    select v_tx.org_id, (e->>'student_id')::bigint, 'ledger', p_id, (e->>'amount')::bigint
    from jsonb_array_elements(v_links) e;
end;
$$;

-- Save a draft: as in 20261213, and a row that is no longer a 학생회비 deposit drops its student links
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
    end if;
    return p_id;
end;
$$;

-- Submit: as in 20261212, and student links must still fit (a 학생회비 deposit whose amount covers them)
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
    v_status := private.first_status(v_tx.fiscal_year_id, v_tx.author_id);
    update public.transactions
    set status = v_status, rejected_reason = '', stage_entered_at = now(), submitted_at = now(),
        decided_at = null, updated_at = now()
    where id = p_id;
    return v_status;
end;
$$;

-- Requests: as in 20261213, plus fee per cohort, a student's cohort and past payments; 학생회비 cannot be hidden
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
    end case;
end;
$$;

-- Tables: signed-in users only read; writes happen inside the RPCs above and approved change requests
alter table public.students enable row level security;
alter table public.cohort_fees enable row level security;
alter table public.student_payments enable row level security;

revoke all on public.students, public.cohort_fees, public.student_payments from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.students, public.cohort_fees, public.student_payments from authenticated;
grant select on public.students, public.cohort_fees, public.student_payments to authenticated;

drop policy if exists "roster_readers_read_students" on public.students;
create policy "roster_readers_read_students"
    on public.students for select to authenticated
    using ((select private.can_read_roster(org_id)));
drop policy if exists "members_read_cohort_fees" on public.cohort_fees;
create policy "members_read_cohort_fees"
    on public.cohort_fees for select to authenticated
    using ((select private.is_org_member(org_id)));
-- A link of someone's unsubmitted draft stays hidden with that draft
drop policy if exists "roster_readers_read_student_payments" on public.student_payments;
create policy "roster_readers_read_student_payments"
    on public.student_payments for select to authenticated
    using ((select private.can_read_roster(org_id))
           and (transaction_id is null or exists (select 1 from public.transactions t where t.id = transaction_id)));

-- Requests about students (their payload and reasons may concern a student) follow the roster: officers of a
-- closed year still read that year's other requests, not these. request_signoffs follows through its exists check.
drop policy if exists "readers_read_change_requests" on public.change_requests;
create policy "readers_read_change_requests"
    on public.change_requests for select to authenticated
    using ((select private.can_read_year(fiscal_year_id))
           and (kind not in ('student_cohort', 'legacy_payments') or (select private.can_read_roster(org_id))));

-- History follows the row it describes; deleted draft links are judged from the logged row itself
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
               else false
           end);

revoke all on function private.write_student_audit() from public, anon, authenticated;
revoke all on function private.guard_student_payment() from public, anon, authenticated;
revoke all on function private.can_read_roster(bigint) from public, anon;
revoke all on function public.import_roster(bigint, jsonb, integer) from public, anon;
revoke all on function public.update_student(bigint, text, text, timestamptz) from public, anon;
revoke all on function public.set_payment_links(bigint, jsonb) from public, anon;
grant execute on function private.can_read_roster(bigint) to authenticated, service_role;
grant execute on function public.import_roster(bigint, jsonb, integer) to authenticated;
grant execute on function public.update_student(bigint, text, text, timestamptz) to authenticated;
grant execute on function public.set_payment_links(bigint, jsonb) to authenticated;

commit;
