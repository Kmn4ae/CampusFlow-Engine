-- Step 4-1 of the student-council ledger: the bank statement (KB 거래내역 PDF, parsed by the API) and its pairing
-- with ledger transactions. A row is one bank transaction of the organization's account, kept as printed:
-- time to the second, 적요, 보낸분/받는분, 송금메모, withdrawal or deposit, balance after it. Not stored: account
-- number, 거래점, the PDF, its file name. Rows are never changed or deleted; only the pairing (transaction_id) moves.
-- The import checks that the balances chain in time order, so a mis-parsed file is refused whole, and the unique key
-- (time, amounts, balance, seq) makes importing an overlapping file again harmless. seq counts identical rows of one
-- file (deposit 100, withdrawal 100, deposit 100 in one second leaves two equal rows), so none is dropped as a repeat.
-- shortcut: seq assumes a second's equal rows arrive together in one file. KB statements are cut by date, so two
-- files never split one second; a file cut inside such a second would drop its equal rows as repeats. Upgrade only if
-- statements ever come in finer pieces (compare the whole second's rows before skipping).
-- Readers = those who read the roster (names are personal data). Apply after 20261216_students_fees.sql. Safe to rerun.
begin;

create table if not exists public.bank_rows (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    occurred_at timestamptz not null,
    seq integer not null default 0 check (seq between 0 and 4999),
    type_label text not null default '' check (char_length(type_label) <= 30),
    counterparty text not null default '' check (char_length(counterparty) <= 100),
    remit_memo text not null default '' check (char_length(remit_memo) <= 100),
    out_amount bigint not null check (out_amount between 0 and 999999999999),
    in_amount bigint not null check (in_amount between 0 and 999999999999),
    balance bigint not null check (balance between 0 and 999999999999),
    -- the paired ledger transaction (at most one row per transaction)
    transaction_id bigint unique references public.transactions(id),
    imported_by uuid not null references auth.users(id),
    imported_at timestamptz not null default now(),
    check ((out_amount > 0) <> (in_amount > 0)),
    unique (org_id, occurred_at, out_amount, in_amount, balance, seq)
);

-- Names and memos are personal data: the log of a pairing keeps neither
create or replace function private.write_bank_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
    values (tg_table_name, new.id, tg_op,
            to_jsonb(old) - 'counterparty' - 'remit_memo', to_jsonb(new) - 'counterparty' - 'remit_memo', auth.uid());
    return null;
end;
$$;

drop trigger if exists bank_rows_audit on public.bank_rows;
create trigger bank_rows_audit after update on public.bank_rows
    for each row when (old.transaction_id is distinct from new.transaction_id) execute function private.write_bank_audit();
drop trigger if exists bank_rows_no_delete on public.bank_rows;
create trigger bank_rows_no_delete before delete on public.bank_rows
    for each row execute function private.forbid_change();
drop trigger if exists bank_rows_no_truncate on public.bank_rows;
create trigger bank_rows_no_truncate before truncate on public.bank_rows
    for each statement execute function private.forbid_change();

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
                                    (e.r->>'in_amount')::bigint, (e.r->>'balance')::bigint order by e.n) - 1 as seq
          from jsonb_array_elements(p_rows) with ordinality e(r, n)) b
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
    select * into r from public.bank_rows where id = p_row for update;
    if not found or not private.can_read_roster(r.org_id) then
        raise exception '은행 내역을 찾을 수 없습니다';
    end if;
    -- share lock: a cancel or revision of the transaction waits for this pairing instead of slipping in between
    select * into t from public.transactions where id = p_tx for share;
    if not found or t.org_id <> r.org_id or not private.can_write_year(t.fiscal_year_id) then
        raise exception '거래를 찾을 수 없습니다';
    end if;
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
        raise exception '은행 내역을 고칠 권한이 없습니다';
    end if;
    update public.bank_rows set transaction_id = null where id = p_row and transaction_id is not null;
end;
$$;

alter table public.bank_rows enable row level security;
revoke all on public.bank_rows from anon;
revoke insert, update, delete, truncate, references, trigger on public.bank_rows from authenticated;
grant select on public.bank_rows to authenticated;

drop policy if exists "roster_readers_read_bank_rows" on public.bank_rows;
create policy "roster_readers_read_bank_rows"
    on public.bank_rows for select to authenticated
    using ((select private.can_read_roster(org_id)));

-- History follows the row it describes (1216's policy plus bank_rows, which follows the roster)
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
               else false
           end);

revoke all on function private.write_bank_audit() from public, anon, authenticated;
revoke all on function public.import_bank_rows(bigint, jsonb, boolean) from public, anon;
revoke all on function public.link_bank_row(bigint, bigint) from public, anon;
revoke all on function public.unlink_bank_row(bigint) from public, anon;
grant execute on function public.import_bank_rows(bigint, jsonb, boolean) to authenticated;
grant execute on function public.link_bank_row(bigint, bigint) to authenticated;
grant execute on function public.unlink_bank_row(bigint) to authenticated;

commit;
