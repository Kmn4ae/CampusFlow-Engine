-- 6-3A: budgets (예산 편성·추경·실시간 집행률), a comparison layer on top of the ledger.
--
-- Nothing in the ledger (transactions, categories, events) changes. Two new tables hold a budget per fiscal year as
-- numbered versions; the execution rate is computed on demand from the approved ledger, nothing is copied or stored.
--
--   budgets        one row per version of a year's budget: draft -> approved -> superseded. At most one draft and one
--                  approved per year. A new approval retires the previous approved version (추경 = a new version).
--   budget_lines   (category, optional event) -> planned amount. EXPENSE categories only.
--
-- Who writes: the year's active 총무 / 학회장 / 부학회장 (a role with can_confirm, can_approve or can_proxy_approve) edit
-- the draft; only the 학회장 seat (the 부학회장 while the seat is empty) approves, and may approve a draft they wrote
-- themselves (decision of 2026-12-21: a budget is a baseline, not a payout; every version stays in the history).
-- Both RPCs need private.can_write_year(year): an open year without a requested close (the 6-1 freeze).
-- Who reads: everyone who can read the year (same as the ledger), drafts included.
--
-- Execution (get_budget_execution), all from approved ledger rows of the year, kind = 'expense', action = 'record':
--   * confirmed  = status 'approved'
--   * in flight  = status 'confirming' or 'approving'. A pending revision of an approved row counts only the DIFFERENCE:
--                  +new amount on its own (category, event), -original amount on the original's (the original is still
--                  inside "confirmed"). So the total never counts one payout twice, and a revision that moves a payout to
--                  another category shows on both lines. The in-flight sum can therefore be negative.
--   * matching   a payout goes to the line of its category AND its event when that line exists; otherwise to the
--                  category's "no event" line when that exists (the common line holds what has no own line);
--                  otherwise it is reported as unbudgeted (예산 외 집행), never dropped.
--   * remaining  = planned - confirmed - in flight; rate = confirmed / planned (NULL when planned is 0).
--
-- Rows of an approved or superseded budget never change (only approved -> superseded, once); the lines of a draft are
-- replaced as a whole by upsert_budget_draft. Nothing is ever deleted otherwise and TRUNCATE is refused.
-- Audit: write_audit_log() on inserts and updates of both tables. shortcut: deleting a draft's lines (the replacement) is
-- not logged, because write_audit_log() logs new.id and a delete has none; the approved version is immutable and its
-- insertion is logged, upgrade with a delete-aware trigger function if drafts must be reconstructed.
--
-- Existing projects: run this file once. Do not run 20261211..20261224 again afterwards (the audit_log policy goes back
-- to the old body).
begin;

create table if not exists public.budgets (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    version_no integer not null check (version_no >= 1),
    title text not null check (btrim(title) <> '' and char_length(title) <= 100),
    status text not null default 'draft' check (status in ('draft', 'approved', 'superseded')),
    note text not null default '' check (char_length(note) <= 1000),
    created_by uuid not null references auth.users(id),
    updated_by uuid not null references auth.users(id),
    approved_by uuid references auth.users(id),
    approved_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    unique (fiscal_year_id, version_no),
    unique (org_id, fiscal_year_id, id), -- the lines' composite FK
    -- approved and superseded versions carry who approved and when; a draft carries neither
    constraint budgets_approval_consistent
        check ((status = 'approved' or status = 'superseded') = (approved_by is not null and approved_at is not null))
);
-- One draft and one approved version per year (upsert_budget_draft needs exactly one target)
create unique index if not exists budgets_one_approved on public.budgets (fiscal_year_id) where status = 'approved';
create unique index if not exists budgets_one_draft on public.budgets (fiscal_year_id) where status = 'draft';

create table if not exists public.budget_lines (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    budget_id bigint not null,
    category_id bigint not null,
    event_id bigint,
    planned_amount_krw bigint not null check (planned_amount_krw between 0 and 100000000000),
    rationale text not null default '' check (char_length(rationale) <= 500),
    -- the budget is of this org and year; the category is of this org; the event (when given) is of this year
    foreign key (org_id, fiscal_year_id, budget_id) references public.budgets(org_id, fiscal_year_id, id),
    foreign key (org_id, category_id) references public.categories(org_id, id),
    foreign key (fiscal_year_id, event_id) references public.events(fiscal_year_id, id),
    -- one line per (category, event); the "no event" line is one too (NULLs count as equal)
    unique nulls not distinct (budget_id, category_id, event_id)
);

alter table public.budgets enable row level security;
alter table public.budget_lines enable row level security;
revoke all on public.budgets, public.budget_lines from anon;
revoke insert, update, delete, truncate, references, trigger on public.budgets, public.budget_lines from authenticated;
grant select on public.budgets, public.budget_lines to authenticated;
drop policy if exists "readers_read_budgets" on public.budgets;
create policy "readers_read_budgets"
    on public.budgets for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));
drop policy if exists "readers_read_budget_lines" on public.budget_lines;
create policy "readers_read_budget_lines"
    on public.budget_lines for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

-- Budget rows: who the year, version and author are never changes. A draft may be edited and approved; an approved
-- version may only become superseded (nothing else changes with it); a superseded one never changes.
create or replace function private.guard_budget()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if new.org_id <> old.org_id or new.fiscal_year_id <> old.fiscal_year_id or new.version_no <> old.version_no
       or new.created_by <> old.created_by or new.created_at <> old.created_at then
        raise exception '예산의 조직·연도·버전·작성자는 바꿀 수 없습니다';
    end if;
    if old.status = 'draft' then
        if new.status = 'draft' then
            if new.approved_by is not null or new.approved_at is not null then
                raise exception '승인 정보는 승인할 때만 채워집니다';
            end if;
            return new;
        elsif new.status = 'approved' then
            -- approving changes the status and the approval stamp, never the content
            if to_jsonb(new) - 'status' - 'approved_by' - 'approved_at' - 'updated_by' - 'updated_at'
               is distinct from to_jsonb(old) - 'status' - 'approved_by' - 'approved_at' - 'updated_by' - 'updated_at' then
                raise exception '승인하면서 예산 내용을 바꿀 수 없습니다';
            end if;
            return new;
        end if;
        raise exception '임시 예산은 승인으로만 넘어갈 수 있습니다';
    elsif old.status = 'approved' then
        if new.status = 'superseded'
           and to_jsonb(new) - 'status' - 'updated_by' - 'updated_at' = to_jsonb(old) - 'status' - 'updated_by' - 'updated_at' then
            return new;
        end if;
        raise exception '승인된 예산은 수정할 수 없습니다(새 버전으로 추경하세요)';
    end if;
    raise exception '대체된 예산은 수정할 수 없습니다';
end;
$$;

-- Lines: only the lines of a draft may be written, and only whole (insert / delete, never update)
create or replace function private.guard_budget_line()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if tg_op = 'UPDATE' then
        raise exception '예산 항목은 수정하지 않고 통째로 바꿉니다';
    end if;
    if (select b.status from public.budgets b where b.id = coalesce(new.budget_id, old.budget_id)) is distinct from 'draft' then
        raise exception '승인되었거나 대체된 예산의 항목은 바꿀 수 없습니다';
    end if;
    return coalesce(new, old);
end;
$$;
revoke all on function private.guard_budget() from public, anon, authenticated;
revoke all on function private.guard_budget_line() from public, anon, authenticated;

drop trigger if exists budgets_guard on public.budgets;
create trigger budgets_guard before update on public.budgets
    for each row execute function private.guard_budget();
drop trigger if exists budget_lines_guard on public.budget_lines;
create trigger budget_lines_guard before insert or update or delete on public.budget_lines
    for each row execute function private.guard_budget_line();
drop trigger if exists budgets_audit on public.budgets;
create trigger budgets_audit after insert or update on public.budgets
    for each row execute function private.write_audit_log();
drop trigger if exists budget_lines_audit on public.budget_lines;
create trigger budget_lines_audit after insert or update on public.budget_lines
    for each row execute function private.write_audit_log();
drop trigger if exists budgets_no_delete on public.budgets;
create trigger budgets_no_delete before delete on public.budgets
    for each row execute function private.forbid_change();
drop trigger if exists budgets_no_truncate on public.budgets;
create trigger budgets_no_truncate before truncate on public.budgets
    for each statement execute function private.forbid_change();
drop trigger if exists budget_lines_no_truncate on public.budget_lines;
create trigger budget_lines_no_truncate before truncate on public.budget_lines
    for each statement execute function private.forbid_change();

-- History follows the row it describes: add the budgets and budget_lines branches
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
               else false
           end);

-- Save the year's draft (creating version max + 1 when there is none) and replace its lines as a whole.
-- p_lines: [{category_id, event_id?, planned_amount_krw, rationale?}], at most 500, expense categories of this org,
-- events of this year, no (category, event) twice. Errors name the line number, never a value.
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
    -- shortcut: the seat was checked before this wait; a seat change an operator commits during the wait is not seen (same gap as the other write RPCs, supabase/SECURITY.md), re-check the seat here if membership changes ever move into the app
    perform 1 from public.fiscal_years y where y.id = b.fiscal_year_id for no key update;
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

-- Execution of the approved budget (see the header). NULL when the year has no approved budget.
create or replace function public.get_budget_execution(p_year bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    b public.budgets;
    v_result jsonb;
begin
    if auth.uid() is null or not private.can_read_year(p_year) then
        raise exception '이 연도의 예산을 볼 수 없습니다';
    end if;
    select * into b from public.budgets where fiscal_year_id = p_year and status = 'approved';
    if not found then
        return null;
    end if;
    with lines as (
        select l.id, l.category_id, l.event_id, l.planned_amount_krw, l.rationale,
               c.name as category_name, c.sort_order, ev.name as event_name
        from public.budget_lines l
        join public.categories c on c.id = l.category_id
        left join public.events ev on ev.id = l.event_id
        where l.budget_id = b.id
    ),
    facts as (
        -- confirmed
        select 'c' as bucket, t.category_id, t.event_id, t.amount::bigint as d
        from public.transactions t
        where t.fiscal_year_id = p_year and t.kind = 'expense' and t.status = 'approved' and t.action = 'record'
        union all
        -- in flight: the new amount ...
        select 'p', t.category_id, t.event_id, t.amount::bigint
        from public.transactions t
        where t.fiscal_year_id = p_year and t.kind = 'expense' and t.status in ('confirming', 'approving') and t.action = 'record'
        union all
        -- ... minus the original it would replace, on the original's own line (still inside "confirmed")
        select 'p', o.category_id, o.event_id, -o.amount::bigint
        from public.transactions t
        join public.transactions o on o.id = t.replaces_id
        where t.fiscal_year_id = p_year and t.status in ('confirming', 'approving') and t.action = 'record'
          and o.fiscal_year_id = p_year and o.kind = 'expense' and o.status = 'approved' and o.action = 'record'
    ),
    assigned as (
        -- its own (category, event) line first, then the category's "no event" line, else unbudgeted (line_id NULL)
        select f.bucket, f.d, coalesce(l1.id, l2.id) as line_id
        from facts f
        left join lines l1 on l1.category_id = f.category_id and f.event_id is not null and l1.event_id = f.event_id
        left join lines l2 on l2.category_id = f.category_id and l2.event_id is null
    ),
    per_line as (
        select l.*,
               coalesce(sum(a.d) filter (where a.bucket = 'c'), 0)::bigint as confirmed,
               coalesce(sum(a.d) filter (where a.bucket = 'p'), 0)::bigint as pending
        from lines l left join assigned a on a.line_id = l.id
        group by l.id, l.category_id, l.event_id, l.planned_amount_krw, l.rationale, l.category_name, l.sort_order, l.event_name
    ),
    totals as (
        select coalesce(sum(planned_amount_krw), 0)::bigint as planned,
               coalesce(sum(confirmed), 0)::bigint as confirmed,
               coalesce(sum(pending), 0)::bigint as pending
        from per_line
    )
    select jsonb_build_object(
        'budget', jsonb_build_object('id', b.id, 'version_no', b.version_no, 'title', b.title, 'note', b.note,
                                     'approved_at', b.approved_at),
        'lines', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', x.id, 'category_id', x.category_id, 'category_name', x.category_name,
                    'event_id', x.event_id, 'event_name', x.event_name,
                    'planned_krw', x.planned_amount_krw, 'rationale', x.rationale,
                    'confirmed_krw', x.confirmed, 'pending_krw', x.pending,
                    'remaining_krw', x.planned_amount_krw - x.confirmed - x.pending,
                    'execution_rate_pct', case when x.planned_amount_krw > 0
                                               then round(x.confirmed * 100.0 / x.planned_amount_krw, 1) end)
                    order by x.sort_order, x.category_id, x.event_id nulls first)
                  from per_line x), '[]'::jsonb),
        'summary', (select jsonb_build_object(
                    'planned_krw', t.planned, 'confirmed_krw', t.confirmed, 'pending_krw', t.pending,
                    'remaining_krw', t.planned - t.confirmed - t.pending,
                    'execution_rate_pct', case when t.planned > 0 then round(t.confirmed * 100.0 / t.planned, 1) end,
                    'unbudgeted_confirmed_krw', coalesce((select sum(a.d) from assigned a where a.line_id is null and a.bucket = 'c'), 0)::bigint,
                    'unbudgeted_pending_krw', coalesce((select sum(a.d) from assigned a where a.line_id is null and a.bucket = 'p'), 0)::bigint)
                  from totals t))
    into v_result;
    return v_result;
end;
$$;

revoke all on function public.upsert_budget_draft(bigint, text, text, jsonb) from public, anon;
revoke all on function public.approve_budget(bigint, timestamptz) from public, anon;
revoke all on function public.get_budget_execution(bigint) from public, anon;
grant execute on function public.upsert_budget_draft(bigint, text, text, jsonb) to authenticated;
grant execute on function public.approve_budget(bigint, timestamptz) to authenticated;
grant execute on function public.get_budget_execution(bigint) to authenticated;

commit;
