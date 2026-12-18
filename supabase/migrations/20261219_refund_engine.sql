-- Step 5-2 of the student-council ledger: refunds of the 학생회비 and several documents on one transaction.
-- A refund is an ordinary expense of the 학생 환불 category ('환불'); it is linked to the student it is paid to and
-- confirmed and approved as any expense. There is no second approval: only a linked transaction that is approved
-- (and a record, not a 취소 요청) counts as a refund, as for student_payments and event_payments. The amount that is
-- paid out is the transaction's amount; the screen's calculation (rate table, deductions) is stored with it as a
-- snapshot, and a difference between the two needs a reason in the snapshot.
-- The refund rules of a year are a versioned policy (fee_policies), set by an approved change request and never
-- changed afterwards: the policy in force is the newest version of the latest year up to the refund's own.
-- Refunds are bounded by what the student has paid: legacy and approved deposit links minus approved refunds,
-- checked when the link is set, when the transaction is submitted and again just before it is approved.
-- A transaction may carry more documents than its one receipt (학적변동확인서, 통장사본 …): transaction_evidences.
-- Those are as personal as the roster and are read by roster readers only, in the table and in Storage.
-- Apply after 20261218_event_fees.sql. Safe to run more than once. Do not run earlier migrations again afterwards
-- (the kind and status constraints, the audit policy and the functions below would go back).
--
-- JSON contracts (the screen builds them; the DB checks the shape and the ranges, never the arithmetic):
--   change request 'fee_policy' payload { "policy": P } with P exactly:
--     { "regular":  { "rates": [1, 0.7, 0.5, 0.35, 0.2, 0.1, 0] },   -- rate by semesters used: index n, the last
--       "transfer": { "rates": [1, 0.7, 0.4, 0.15, 0] },              -- entry applies to that many or more
--       "early_days": 14, "rounding_unit": 1000,
--       "personal_items": [ { "name": "과잠", "unit_cost": 50000 } ] }
--     rates: 2..21 numbers in [0, 1] with at most 3 decimals, never rising; early_days 0..365 (what it means is the
--     screen's); rounding_unit 1..1000000; personal_items 0..20 distinct names (1..30 chars), unit_cost 0..10,000,000
--   change request 'student_entry_type' payload { "student_id", "entry_type": "regular" | "transfer" }
--   set_refund_link p_link { "student_id", "policy_id" (optional: the policy in force), "reason", "consumed_semesters",
--     "deducted_items": [ { "name", "qty" 1..100, "unit_cost" } ] (0..20), "applied_rate" [0, 1] 3 decimals,
--     "calculated_amount", "applied_rule_snapshot" }. The snapshot is flat: at most 20 keys named a-z and _, values
--     numbers, booleans, rate arrays like a policy's (2..21 numbers in [0, 1], not rising), or the two texts
--     'reason' (at most 200 characters, no names or accounts: the audit log drops it) and 'entry_type'. A transaction amount other than calculated_amount needs
--     a non-blank 'reason'. NULL (or JSON null) as p_link removes the link: unlike set_payment_links, which refuses it.
begin;

-- The one expense category that refunds of students are linked to
alter table public.categories add column if not exists student_refund boolean not null default false;
update public.categories set student_refund = true where kind = 'expense' and name = '환불' and not student_refund;
create unique index if not exists categories_one_student_refund on public.categories (org_id) where student_refund;

-- 일반 입학(regular) or 편입(transfer) picks the rate table; 전출(transferred_out) is a 학적 status of its own
alter table public.students add column if not exists entry_type text not null default 'regular';
do $$
declare
    c record;
begin
    for c in select con.conname from pg_constraint con
             where con.conrelid = 'public.students'::regclass and con.contype = 'c'
               and (pg_get_constraintdef(con.oid) like '%status%' or pg_get_constraintdef(con.oid) like '%entry_type%')
    loop
        execute format('alter table public.students drop constraint %I', c.conname);
    end loop;
end $$;
alter table public.students add constraint students_status_check
    check (status in ('enrolled', 'leave', 'graduated', 'withdrawn', 'transferred_out', 'unknown'));
alter table public.students add constraint students_entry_type_check check (entry_type in ('regular', 'transfer'));

alter table public.change_requests drop constraint if exists change_requests_kind_check;
alter table public.change_requests add constraint change_requests_kind_check
    check (kind in ('category_add', 'category_hide', 'category_show', 'event_add', 'event_hide', 'event_show',
                    'org_name', 'overdue_days', 'cabinet_name', 'cohort_fee', 'student_cohort', 'legacy_payments',
                    'event_fee', 'student_entry_type', 'fee_policy'));

-- Refund rules of a year, one row per version; the newest version is the one in force. Never changed or removed.
create table if not exists public.fee_policies (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    version integer not null check (version >= 1),
    policy jsonb not null check (jsonb_typeof(policy) = 'object'),
    request_id bigint references public.change_requests(id),
    created_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    unique (org_id, id),
    unique (org_id, fiscal_year_id, version)
);

-- The refund a transaction pays to a student. No status of its own: it counts while its transaction is approved.
create table if not exists public.student_refunds (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    student_id bigint not null,
    transaction_id bigint not null unique references public.transactions(id),
    policy_id bigint,
    reason text not null check (reason in ('withdrawn', 'transferred_out', 'admission_canceled', 'overpayment')),
    consumed_semesters smallint not null default 0 check (consumed_semesters between 0 and 20),
    deducted_items jsonb not null default '[]' check (jsonb_typeof(deducted_items) = 'array'),
    applied_rate numeric(4, 3) not null check (applied_rate between 0 and 1),
    calculated_amount bigint not null check (calculated_amount between 0 and 100000000),
    applied_rule_snapshot jsonb not null check (jsonb_typeof(applied_rule_snapshot) = 'object'),
    created_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, student_id) references public.students(org_id, id),
    foreign key (org_id, policy_id) references public.fee_policies(org_id, id)
);
create index if not exists student_refunds_student on public.student_refunds (student_id);

-- More documents of one transaction (the receipt of transactions.evidence_path stays as it is)
create table if not exists public.transaction_evidences (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    transaction_id bigint not null references public.transactions(id),
    label text not null default '' check (char_length(label) <= 50),
    path text not null check (path <> ''),
    file_hash text not null,
    created_at timestamptz not null default now(),
    unique (transaction_id, path)
);
create index if not exists transaction_evidences_path on public.transaction_evidences (path);

-- A refund's free text (the reason of an adjustment) and a document's label may name someone: the log keeps neither
create or replace function private.write_refund_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if tg_op = 'DELETE' then
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, old.id, tg_op, to_jsonb(old) #- '{applied_rule_snapshot,reason}', null, auth.uid());
    else
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, new.id, tg_op, null, to_jsonb(new) #- '{applied_rule_snapshot,reason}', auth.uid());
    end if;
    return null;
end;
$$;
create or replace function private.write_evidence_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if tg_op = 'DELETE' then
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, old.id, tg_op, to_jsonb(old) - 'label', null, auth.uid());
    else
        insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
        values (tg_table_name, new.id, tg_op, null, to_jsonb(new) - 'label', auth.uid());
    end if;
    return null;
end;
$$;

-- Links and extra documents are never changed, only removed, and only while their transaction is not submitted
create or replace function private.guard_refund_row()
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

drop trigger if exists fee_policies_audit on public.fee_policies;
create trigger fee_policies_audit after insert on public.fee_policies
    for each row execute function private.write_audit_log();
drop trigger if exists student_refunds_audit on public.student_refunds;
create trigger student_refunds_audit after insert or delete on public.student_refunds
    for each row execute function private.write_refund_audit();
drop trigger if exists transaction_evidences_audit on public.transaction_evidences;
create trigger transaction_evidences_audit after insert or delete on public.transaction_evidences
    for each row execute function private.write_evidence_audit();
drop trigger if exists fee_policies_no_change on public.fee_policies;
create trigger fee_policies_no_change before update or delete on public.fee_policies
    for each row execute function private.forbid_change();
drop trigger if exists fee_policies_no_truncate on public.fee_policies;
create trigger fee_policies_no_truncate before truncate on public.fee_policies
    for each statement execute function private.forbid_change();
drop trigger if exists student_refunds_guard on public.student_refunds;
create trigger student_refunds_guard before update or delete on public.student_refunds
    for each row execute function private.guard_refund_row();
drop trigger if exists student_refunds_no_truncate on public.student_refunds;
create trigger student_refunds_no_truncate before truncate on public.student_refunds
    for each statement execute function private.forbid_change();
drop trigger if exists transaction_evidences_guard on public.transaction_evidences;
create trigger transaction_evidences_guard before update or delete on public.transaction_evidences
    for each row execute function private.guard_refund_row();
drop trigger if exists transaction_evidences_no_truncate on public.transaction_evidences;
create trigger transaction_evidences_no_truncate before truncate on public.transaction_evidences
    for each statement execute function private.forbid_change();

-- p is a rates table of a policy: 2..21 numbers in [0, 1], at most 3 decimals, never rising
create or replace function private.valid_rates(p jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
    select jsonb_typeof(p) = 'array' and jsonb_array_length(p) between 2 and 21
       and not exists (
           select 1 from jsonb_array_elements(p) with ordinality e(r, n)
           where jsonb_typeof(e.r) <> 'number' or (e.r #>> '{}')::numeric not between 0 and 1
              or (e.r #>> '{}')::numeric <> round((e.r #>> '{}')::numeric, 3)
              or (e.n > 1 and (e.r #>> '{}')::numeric > (p -> (e.n - 2)::int #>> '{}')::numeric))
$$;

-- p: a whole number in [lo, hi] as a JSON number
create or replace function private.json_int_between(p jsonb, lo bigint, hi bigint)
returns boolean
language sql
immutable
set search_path = ''
as $$
    select coalesce(jsonb_typeof(p) = 'number' and (p #>> '{}')::numeric = trunc((p #>> '{}')::numeric)
                    and (p #>> '{}')::numeric between lo and hi, false)
$$;

-- The shape of a policy (see the contract at the top). Messages never repeat a value.
create or replace function private.check_fee_policy(p jsonb)
returns void
language plpgsql
immutable
set search_path = ''
as $$
begin
    if jsonb_typeof(p) is distinct from 'object'
       or exists (select 1 from jsonb_object_keys(p) k
                  where k not in ('regular', 'transfer', 'early_days', 'rounding_unit', 'personal_items'))
       or not (p ?& array['regular', 'transfer', 'early_days', 'rounding_unit', 'personal_items']) then
        raise exception '환불 세칙에는 일반·편입 요율표, 신청 기한 일수, 반올림 단위, 개인 물품 목록이 모두 있어야 합니다';
    end if;
    if jsonb_typeof(p->'regular') is distinct from 'object' or jsonb_typeof(p->'transfer') is distinct from 'object'
       or exists (select 1 from jsonb_object_keys(p->'regular') k where k <> 'rates')
       or exists (select 1 from jsonb_object_keys(p->'transfer') k where k <> 'rates')
       or private.valid_rates(p->'regular'->'rates') is not true or private.valid_rates(p->'transfer'->'rates') is not true then
        raise exception '요율표는 0~1 사이의 소수 3자리 이하 숫자 2~21개로, 뒤로 갈수록 오르지 않게 적어 주세요';
    end if;
    if not private.json_int_between(p->'early_days', 0, 365) then
        raise exception '신청 기한 일수는 0~365 사이 정수로 적어 주세요';
    end if;
    if not private.json_int_between(p->'rounding_unit', 1, 1000000) then
        raise exception '반올림 단위는 1~1,000,000 사이 정수로 적어 주세요';
    end if;
    if jsonb_typeof(p->'personal_items') is distinct from 'array' or jsonb_array_length(p->'personal_items') > 20
       or exists (
           select 1 from jsonb_array_elements(p->'personal_items') e
           where jsonb_typeof(e) <> 'object'
              or exists (select 1 from jsonb_object_keys(e) k where k not in ('name', 'unit_cost'))
              or jsonb_typeof(e->'name') is distinct from 'string'
              or btrim(e->>'name', E' \t\r\n') = '' or char_length(e->>'name') > 30
              or not private.json_int_between(e->'unit_cost', 0, 10000000)) then
        raise exception '개인 물품은 20개까지, 이름 1~30자와 0~10,000,000원 사이의 단가를 적어 주세요';
    end if;
    if (select count(distinct e->>'name') from jsonb_array_elements(p->'personal_items') e)
       <> jsonb_array_length(p->'personal_items') then
        raise exception '같은 이름의 개인 물품이 두 번 있습니다';
    end if;
end;
$$;

-- The policy in force for a refund of year p_year_id: the newest version of the latest year (up to that one) that has any
create or replace function private.current_fee_policy(p_org bigint, p_year_id bigint)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
    select f.id from public.fee_policies f
    join public.fiscal_years y on y.id = f.fiscal_year_id
    join public.fiscal_years t on t.id = p_year_id and t.org_id = p_org
    where f.org_id = p_org and y.year <= t.year
    order by y.year desc, f.version desc
    limit 1
$$;

-- What a student has paid and not had back: 과거 납부 (negative adjustments too) and the links of approved deposits,
-- minus the refunds of approved transactions. p_exclude_tx: the original a correction replaces, still approved
-- until the correction is; its refund is not counted. shortcut: a 학생회비 correction, a deposit void or a past-payment request
-- that lowers the balance after a refund was approved, or is approved at the very moment a refund is, is not blocked or
-- serialized here, upgrade (lock the student in those paths too) when it happens in practice.
create or replace function private.student_net_paid(p_student bigint, p_exclude_tx bigint)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
    select coalesce((select sum(sp.amount) from public.student_payments sp
                     where sp.student_id = p_student
                       and (sp.source = 'legacy'
                            or exists (select 1 from public.transactions t
                                       where t.id = sp.transaction_id and t.status = 'approved' and t.action = 'record'))), 0)
         - coalesce((select sum(t.amount) from public.student_refunds r
                     join public.transactions t on t.id = r.transaction_id
                     where r.student_id = p_student and t.status = 'approved' and t.action = 'record'
                       and t.id is distinct from p_exclude_tx), 0)
$$;

-- Lock the student, then compare the refund with the balance. Every caller has locked its transaction first.
create or replace function private.check_refund_balance(p_tx public.transactions, p_student bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
    perform 1 from public.students s where s.id = p_student for update;
    if p_tx.amount > private.student_net_paid(p_student, p_tx.replaces_id) then
        raise exception '환불 금액이 이 학생의 순납부액(낸 금액에서 이미 환불한 금액을 뺀 값)보다 큽니다';
    end if;
end;
$$;

-- Link the caller's draft or rejected 학생 환불 expense to the student it is paid to. p_link NULL removes the link.
create or replace function public.set_refund_link(p_transaction_id bigint, p_link jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_transaction_id);
    v_p jsonb := p_link;
    v_student bigint;
    v_policy bigint;
    v_snap jsonb;
begin
    if v_tx.author_id is distinct from auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 환불 학생을 연결할 수 있습니다';
    end if;
    -- NULL (or JSON null) removes the link on purpose
    if v_p is null or jsonb_typeof(v_p) = 'null' then
        delete from public.student_refunds where transaction_id = p_transaction_id;
        return;
    end if;
    if v_tx.action <> 'record' or not exists (
        select 1 from public.categories c where c.id = v_tx.category_id and c.student_refund
    ) then
        raise exception '학생 환불 항목의 지출 거래에만 학생을 연결할 수 있습니다';
    end if;
    -- Messages say what is wrong, never the value: error text may reach server logs
    if jsonb_typeof(v_p) <> 'object'
       or exists (select 1 from jsonb_object_keys(v_p) k
                  where k not in ('student_id', 'policy_id', 'reason', 'consumed_semesters', 'deducted_items',
                                  'applied_rate', 'calculated_amount', 'applied_rule_snapshot'))
       or not (v_p ?& array['student_id', 'reason', 'consumed_semesters', 'deducted_items', 'applied_rate',
                            'calculated_amount', 'applied_rule_snapshot']) then
        raise exception '환불 연결 정보의 항목이 올바르지 않습니다';
    end if;
    if coalesce(v_p->>'student_id', '') !~ '^[0-9]{1,18}$' or jsonb_typeof(v_p->'student_id') <> 'number' then
        raise exception '환불받는 학생을 고르세요';
    end if;
    v_student := (v_p->>'student_id')::bigint;
    if v_p ? 'policy_id' and jsonb_typeof(v_p->'policy_id') <> 'null' then
        if not private.json_int_between(v_p->'policy_id', 1, 999999999999999999) then
            raise exception '환불 세칙을 확인하세요';
        end if;
        v_policy := (v_p->>'policy_id')::numeric::bigint;
        if v_policy is distinct from private.current_fee_policy(v_tx.org_id, v_tx.fiscal_year_id) then
            raise exception '환불 세칙이 바뀌었거나 이 조직의 세칙이 아닙니다. 화면을 새로고침해 다시 계산해 주세요';
        end if;
    end if;
    if jsonb_typeof(v_p->'reason') is distinct from 'string'
       or v_p->>'reason' not in ('withdrawn', 'transferred_out', 'admission_canceled', 'overpayment') then
        raise exception '환불 사유를 고르세요(자퇴·전출·입학 취소·오입금)';
    end if;
    if not private.json_int_between(v_p->'consumed_semesters', 0, 20) then
        raise exception '등록한 학기 수는 0~20 사이 정수로 적어 주세요';
    end if;
    if jsonb_typeof(v_p->'applied_rate') is distinct from 'number'
       or (v_p->>'applied_rate')::numeric not between 0 and 1
       or (v_p->>'applied_rate')::numeric <> round((v_p->>'applied_rate')::numeric, 3) then
        raise exception '적용 환불율은 0~1 사이 소수 3자리 이하로 적어 주세요';
    end if;
    if not private.json_int_between(v_p->'calculated_amount', 0, 100000000) then
        raise exception '계산된 환불 금액은 0원 이상 1억 원 이하의 정수로 적어 주세요';
    end if;
    if jsonb_typeof(v_p->'deducted_items') is distinct from 'array' or jsonb_array_length(v_p->'deducted_items') > 20
       or exists (
           select 1 from jsonb_array_elements(v_p->'deducted_items') e
           where jsonb_typeof(e) <> 'object'
              or exists (select 1 from jsonb_object_keys(e) k where k not in ('name', 'qty', 'unit_cost'))
              or jsonb_typeof(e->'name') is distinct from 'string'
              or btrim(e->>'name', E' \t\r\n') = '' or char_length(e->>'name') > 30
              or not private.json_int_between(e->'qty', 1, 100)
              or not private.json_int_between(e->'unit_cost', 0, 10000000)) then
        raise exception '공제 항목은 20개까지, 이름 1~30자·수량 1~100·단가 0~10,000,000원으로 적어 주세요';
    end if;
    v_snap := v_p->'applied_rule_snapshot';
    -- Flat on purpose: numbers, flags and number lists carry no name; the one free text is the adjustment's reason
    if jsonb_typeof(v_snap) <> 'object' or (select count(*) from jsonb_object_keys(v_snap)) > 20
       or exists (
           select 1 from jsonb_each(v_snap) e
           where e.key !~ '^[a-z_]{1,30}$'
              or not coalesce(case e.key
                      when 'reason' then jsonb_typeof(e.value) = 'string' and char_length(e.value #>> '{}') <= 200
                      when 'entry_type' then e.value in ('"regular"'::jsonb, '"transfer"'::jsonb)
                      else jsonb_typeof(e.value) in ('number', 'boolean')
                           or (jsonb_typeof(e.value) = 'array' and private.valid_rates(e.value))
                    end, false)) then
        raise exception '환불 계산 기록의 형식이 올바르지 않습니다';
    end if;
    -- The amount paid out is the transaction's; a difference from the calculation must say why
    if v_tx.amount <> (v_p->>'calculated_amount')::numeric::bigint
       and btrim(coalesce(v_snap->>'reason', ''), E' \t\r\n') = '' then
        raise exception '계산된 금액과 다른 금액으로 환불하려면 사유를 적어 주세요';
    end if;
    -- The student's lock comes after the transaction's, in every caller
    if not exists (select 1 from public.students s where s.id = v_student and s.org_id = v_tx.org_id) then
        raise exception '이 조직의 학생을 찾을 수 없습니다';
    end if;
    perform private.check_refund_balance(v_tx, v_student);

    delete from public.student_refunds where transaction_id = p_transaction_id;
    insert into public.student_refunds (
        org_id, fiscal_year_id, student_id, transaction_id, policy_id, reason, consumed_semesters,
        deducted_items, applied_rate, calculated_amount, applied_rule_snapshot)
    values (
        v_tx.org_id, v_tx.fiscal_year_id, v_student, p_transaction_id, v_policy, v_p->>'reason',
        (v_p->>'consumed_semesters')::numeric::smallint, v_p->'deducted_items', (v_p->>'applied_rate')::numeric,
        (v_p->>'calculated_amount')::numeric::bigint, v_snap);
end;
$$;

-- Attach one more document (label: 학적변동확인서, 통장사본 …) to the caller's draft or rejected transaction, up to 10.
-- The file must be in the caller's evidence folder, or already be a document of the row this one corrects.
create or replace function public.add_transaction_evidence(
    p_transaction_id bigint, p_path text, p_hash text, p_label text default '')
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions := private.lock_transaction(p_transaction_id);
    v_path text := coalesce(p_path, '');
    v_hash text := btrim(coalesce(p_hash, ''), E' \t\r\n');
    v_label text := btrim(coalesce(p_label, ''), E' \t\r\n');
    v_id bigint;
begin
    if v_tx.author_id is distinct from v_uid or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 증빙을 붙일 수 있습니다';
    end if;
    if char_length(v_label) > 50 then
        raise exception '증빙 이름은 50자까지 적을 수 있습니다';
    end if;
    if v_hash = '' or char_length(v_hash) > 128 then
        raise exception '파일 해시가 올바르지 않습니다';
    end if;
    if not (v_path like v_uid::text || '/evidence/_%' and position('..' in v_path) = 0)
       and not exists (
           select 1 from public.transaction_evidences o
           where o.transaction_id = v_tx.replaces_id and o.path = v_path) then
        -- the owner's evidence folder only (Storage checks foldername(name)[1] = uid): never a personal receipt image
        raise exception '내가 올린 증빙 파일만 붙일 수 있습니다';
    end if;
    if exists (select 1 from public.transaction_evidences e where e.transaction_id = p_transaction_id and e.path = v_path) then
        raise exception '이미 붙인 파일입니다';
    end if;
    -- The transaction is locked, so two adds cannot both see room for the tenth
    if (select count(*) from public.transaction_evidences e where e.transaction_id = p_transaction_id) >= 10 then
        raise exception '추가 증빙은 거래 하나에 10개까지 붙일 수 있습니다';
    end if;
    insert into public.transaction_evidences (org_id, transaction_id, label, path, file_hash)
    values (v_tx.org_id, p_transaction_id, v_label, v_path, v_hash)
    returning id into v_id;
    return v_id;
end;
$$;

-- Take one of those documents off again (before submitting)
create or replace function public.remove_transaction_evidence(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_e public.transaction_evidences;
    v_tx public.transactions;
begin
    select * into v_e from public.transaction_evidences e where e.id = p_id;
    if not found then
        raise exception '증빙을 찾을 수 없습니다';
    end if;
    v_tx := private.lock_transaction(v_e.transaction_id);
    if v_tx.author_id is distinct from auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래의 증빙만 뗄 수 있습니다';
    end if;
    delete from public.transaction_evidences where id = p_id;
end;
$$;

-- Storage RLS (evaluated as the signed-in caller). A receipt (transactions.evidence_path) is read as before; an extra
-- document only by roster readers who can read its transaction. Unsubmitted rows stay the author's.
create or replace function private.can_read_evidence(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1 from public.transactions t
        where t.evidence_path <> '' and t.evidence_path = p_name and private.can_read_year(t.fiscal_year_id)
          and (t.submitted_at is not null or t.author_id = (select auth.uid()))
    ) or exists (
        select 1 from public.transaction_evidences e
        join public.transactions t on t.id = e.transaction_id
        where e.path = p_name and private.can_read_roster(t.org_id) and private.can_read_year(t.fiscal_year_id)
          and (t.submitted_at is not null or t.author_id = (select auth.uid()))
    )
$$;

-- An attached file (receipt or extra document) may not be overwritten or deleted, not even by its owner.
create or replace function private.is_attached_evidence(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (select 1 from public.transactions t where t.evidence_path <> '' and t.evidence_path = p_name)
        or exists (select 1 from public.transaction_evidences e where e.path = p_name)
$$;

create or replace function private.seed_default_categories(p_org bigint)
returns void
language sql
security definer
set search_path = ''
as $$
    insert into public.categories (org_id, kind, name, sort_order, student_fee, event_fee, student_refund)
    select p_org, d.kind, d.name, d.sort_order, d.kind = 'income' and d.name = '학생회비', d.kind = 'income' and d.name = '행사 참가비',
           d.kind = 'expense' and d.name = '환불'
    from (values
        ('income', '학생회비', 1), ('income', '학교·학과 지원금', 2), ('income', '행사 참가비', 3),
        ('income', '후원·기타', 4),
        ('expense', '식비', 1), ('expense', '비품·소모품', 2), ('expense', '인쇄·홍보', 3),
        ('expense', '행사 운영', 4), ('expense', '교통·운송', 5), ('expense', '환불', 6),
        ('expense', '수수료', 7), ('expense', '기타', 8)
    ) d(kind, name, sort_order)
    on conflict (org_id, kind, name) do nothing;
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
        -- A refund link lasts only while the row stays in the 학생 환불 category (which is an expense one)
        if not exists (select 1 from public.categories c where c.id = p_category_id and c.student_refund) then
            delete from public.student_refunds where transaction_id = p_id;
        end if;
    end if;
    return p_id;
end;
$$;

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
    v_refund_id bigint;
    v_refund_student bigint;
    v_refund_calc bigint;
    v_refund_reason text;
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
    -- A 학생 환불 expense needs its student, its documents and a fit with what the student has paid. Links, amount and
    -- documents are frozen from here, so sign_transaction only has to look at the balance again.
    select r.id, r.student_id, r.calculated_amount, r.applied_rule_snapshot->>'reason'
    into v_refund_id, v_refund_student, v_refund_calc, v_refund_reason
    from public.student_refunds r where r.transaction_id = p_id;
    if v_tx.kind = 'expense' and v_tx.action = 'record' and exists (
        select 1 from public.categories c where c.id = v_tx.category_id and c.student_refund
    ) then
        if v_refund_id is null then
            raise exception '학생 환불은 환불받는 학생을 연결해야 제출할 수 있습니다';
        end if;
        if v_tx.evidence_path = '' and not exists (select 1 from public.transaction_evidences e where e.transaction_id = p_id) then
            raise exception '학생 환불에는 증빙(학적변동확인서 등)을 붙여야 제출할 수 있습니다';
        end if;
        -- the amount may have changed after the link was set: a difference from the calculation still needs its reason
        if v_tx.amount <> v_refund_calc and btrim(coalesce(v_refund_reason, ''), E' \t\r\n') = '' then
            raise exception '계산된 금액과 다른 금액으로 환불하려면 사유를 적어 주세요';
        end if;
        perform private.check_refund_balance(v_tx, v_refund_student);
    elsif v_refund_id is not null then
        raise exception '학생 환불 항목의 지출 거래에만 학생을 연결할 수 있습니다';
    end if;
    v_status := private.first_status(v_tx.fiscal_year_id, v_tx.author_id);
    update public.transactions
    set status = v_status, rejected_reason = '', stage_entered_at = now(), submitted_at = now(),
        decided_at = null, updated_at = now()
    where id = p_id;
    return v_status;
end;
$$;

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
        if p_req.kind = 'category_hide' and exists (select 1 from public.categories c where c.id = v_id and c.student_refund) then
            raise exception '학생 환불 항목은 숨길 수 없습니다';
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
    when 'student_entry_type' then
        -- Student requests carry internal ids only, nothing else
        if exists (select 1 from jsonb_object_keys(v_p) k where k not in ('student_id', 'entry_type')) then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        if coalesce(v_p->>'entry_type', '') not in ('regular', 'transfer') then
            raise exception '입학 구분(일반·편입)을 고르세요';
        end if;
        if not exists (select 1 from public.students s where s.id = v_student and s.org_id = p_req.org_id) then
            raise exception '이 조직의 학생을 찾을 수 없습니다';
        end if;
        if exists (select 1 from public.students s where s.id = v_student and s.entry_type = v_p->>'entry_type') then
            raise exception '지금과 같은 값입니다';
        end if;
    when 'fee_policy' then
        if exists (select 1 from jsonb_object_keys(v_p) k where k <> 'policy') then
            raise exception '변경 요청에 필요 없는 값이 들어 있습니다';
        end if;
        perform private.check_fee_policy(v_p->'policy');
        if exists (
            select 1 from public.fee_policies f
            where f.org_id = p_req.org_id and f.fiscal_year_id = p_req.fiscal_year_id and f.policy = v_p->'policy'
              and f.version = (select max(g.version) from public.fee_policies g
                               where g.org_id = f.org_id and g.fiscal_year_id = f.fiscal_year_id)
        ) then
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
    when 'student_entry_type' then
        update public.students set entry_type = v_p->>'entry_type', updated_at = now()
        where id = (v_p->>'student_id')::bigint and org_id = p_req.org_id;
    when 'fee_policy' then
        -- Versions only grow. shortcut: two approvals of one year at the same instant take the same number and the second fails on the unique key, upgrade (lock the year row) if that happens
        insert into public.fee_policies (org_id, fiscal_year_id, version, policy, request_id)
        select p_req.org_id, p_req.fiscal_year_id, coalesce(max(f.version), 0) + 1, v_p->'policy', p_req.id
        from public.fee_policies f
        where f.org_id = p_req.org_id and f.fiscal_year_id = p_req.fiscal_year_id;
    end case;
end;
$$;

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
    v_refund_student bigint;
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
    v_status := private.sign_outcome(v_tx, v_step);
    if v_status = 'approved' and v_tx.duplicate_suspect then
        raise exception '중복 의심을 해제해야 승인할 수 있습니다';
    end if;
    -- Two refunds of one student approved at once must not both fit: the student row is locked, then the balance is
    -- read again (submit looked at it before; payments may have been revised meanwhile)
    if v_status = 'approved' and v_tx.action = 'record' then
        select r.student_id into v_refund_student from public.student_refunds r where r.transaction_id = p_id;
        if found then
            perform private.check_refund_balance(v_tx, v_refund_student);
        elsif v_tx.kind = 'expense' and exists (
            select 1 from public.categories c where c.id = v_tx.category_id and c.student_refund
        ) then
            -- a refund that was waiting for approval before 20261219 has no student, so it cannot count against a balance
            raise exception '학생이 연결되지 않은 환불은 승인할 수 없습니다. 반려한 뒤 환불받는 학생을 연결해 다시 제출해 주세요';
        end if;
    end if;
    insert into public.transaction_signoffs (transaction_id, step, user_id) values (p_id, v_step, v_uid);

    if v_step = 'audit' then
        -- The first audit records the 학회장's warning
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


-- Tables: signed-in users only read; writes happen inside the RPCs above and approved change requests
alter table public.fee_policies enable row level security;
alter table public.student_refunds enable row level security;
alter table public.transaction_evidences enable row level security;

revoke all on public.fee_policies, public.student_refunds, public.transaction_evidences from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.fee_policies, public.student_refunds, public.transaction_evidences from authenticated;
grant select on public.fee_policies, public.student_refunds, public.transaction_evidences to authenticated;

drop policy if exists "members_read_fee_policies" on public.fee_policies;
create policy "members_read_fee_policies"
    on public.fee_policies for select to authenticated
    using ((select private.is_org_member(org_id)));
-- A refund of someone's unsubmitted draft stays hidden with that draft
drop policy if exists "roster_readers_read_student_refunds" on public.student_refunds;
create policy "roster_readers_read_student_refunds"
    on public.student_refunds for select to authenticated
    using ((select private.can_read_roster(org_id))
           and exists (select 1 from public.transactions t where t.id = transaction_id));
-- Extra documents (통장사본, 학적변동확인서) are as personal as the roster
drop policy if exists "roster_readers_read_transaction_evidences" on public.transaction_evidences;
create policy "roster_readers_read_transaction_evidences"
    on public.transaction_evidences for select to authenticated
    using ((select private.can_read_roster(org_id))
           and exists (select 1 from public.transactions t where t.id = transaction_id));

-- Requests about students follow the roster (as in 20261216), now also the entry type
drop policy if exists "readers_read_change_requests" on public.change_requests;
create policy "readers_read_change_requests"
    on public.change_requests for select to authenticated
    using ((select private.can_read_year(fiscal_year_id))
           and (kind not in ('student_cohort', 'legacy_payments', 'student_entry_type')
                or (select private.can_read_roster(org_id))));

-- History follows the row it describes; removed links are judged from the logged row itself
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
               when 'fee_policies' then exists (select 1 from public.fee_policies f where f.id = row_id)
               when 'student_refunds' then
                   private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
                   and exists (select 1 from public.transactions t
                               where t.id = (coalesce(new_row, old_row)->>'transaction_id')::bigint)
               when 'transaction_evidences' then
                   private.can_read_roster((coalesce(new_row, old_row)->>'org_id')::bigint)
                   and exists (select 1 from public.transactions t
                               where t.id = (coalesce(new_row, old_row)->>'transaction_id')::bigint)
               else false
           end);

revoke all on function private.write_refund_audit() from public, anon, authenticated;
revoke all on function private.write_evidence_audit() from public, anon, authenticated;
revoke all on function private.guard_refund_row() from public, anon, authenticated;
revoke all on function private.valid_rates(jsonb) from public, anon, authenticated;
revoke all on function private.json_int_between(jsonb, bigint, bigint) from public, anon, authenticated;
revoke all on function private.check_fee_policy(jsonb) from public, anon, authenticated;
revoke all on function private.current_fee_policy(bigint, bigint) from public, anon, authenticated;
revoke all on function private.student_net_paid(bigint, bigint) from public, anon, authenticated;
revoke all on function private.check_refund_balance(public.transactions, bigint) from public, anon, authenticated;
revoke all on function public.set_refund_link(bigint, jsonb) from public, anon;
revoke all on function public.add_transaction_evidence(bigint, text, text, text) from public, anon;
revoke all on function public.remove_transaction_evidence(bigint) from public, anon;
grant execute on function public.set_refund_link(bigint, jsonb) to authenticated;
grant execute on function public.add_transaction_evidence(bigint, text, text, text) to authenticated;
grant execute on function public.remove_transaction_evidence(bigint) to authenticated;

commit;
