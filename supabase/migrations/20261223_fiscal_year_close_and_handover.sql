-- 6-1: year-end close, automatic carryover and handover.
--
-- Flow (all writes go through definer RPCs; the table has no write grants):
--   1. 총무 asks for the close (request_fiscal_year_close): hard blocks must be clear, soft warnings need a note.
--      From this moment the year is FROZEN: private.can_write_year(year) is false while a request is 'requested', so every
--      write RPC (they all end in can_write_year) refuses. The year itself stays 'open' (no new status value: the roster
--      read policy, the one-open-year index and the y.status = 'open' checks all depend on the three existing ones).
--   2. Anyone who can withdraw (the requester or the 학회장 seat) may cancel: the same transaction ends the freeze.
--   3. 학회장 seat (not the requester) approves: the hard blocks and the closing balance are checked again in the same
--      transaction, then the year becomes 'closed' for good.
--   4. prepare_next_fiscal_year makes the 'pending' next year (independent of any freeze), open_next_fiscal_year opens it
--      and writes the approved carryover transaction in the same transaction.
--
-- Gates (CHK-01..06, one function: private.year_close_checks):
--   Hard  CHK-01 transactions draft/confirming/approving/rejected = 0 (draft and rejected of an author who no longer
--                holds an active membership in the year are ignored: nobody else could clear them)
--         CHK-02 change requests confirming/approving = 0
--         CHK-06 closing balance between 0 and 100,000,000 (the amount range of a carryover transaction)
--   Soft  CHK-03 approved expenses without evidence (refunds count when they have no extra document)
--         CHK-04 unresolved duplicate suspects + bank rows of the year without a transaction
--         CHK-05 ledger balance minus the last bank row's balance (null when the organization has no bank rows)
--         any warning or a nonzero difference needs a closing note; the counts are stored as a snapshot.
--
-- Existing projects: run this file once. Do not run 20261211..20261221 again afterwards (can_write_year and the
-- audit_log policy would go back to the old bodies).
begin;

create table if not exists public.fiscal_year_closings (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    status text not null default 'requested' check (status in ('requested', 'closed', 'cancelled')),
    closing_balance_krw bigint not null check (closing_balance_krw between 0 and 100000000),
    closing_note text not null default '' check (char_length(closing_note) <= 500),
    -- soft-warning snapshot at the time of the request
    missing_evidence_count integer not null check (missing_evidence_count >= 0),
    duplicate_suspect_count integer not null check (duplicate_suspect_count >= 0),
    unlinked_bank_row_count integer not null check (unlinked_bank_row_count >= 0),
    bank_ending_balance_krw bigint,
    balance_diff_krw bigint,
    reported_bank_balance_krw bigint check (reported_bank_balance_krw >= 0),
    requested_by uuid not null references auth.users(id),
    requested_at timestamptz not null default now(),
    approved_by uuid references auth.users(id),
    approved_at timestamptz,
    cancelled_by uuid references auth.users(id),
    cancelled_at timestamptz,
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    -- no bank rows, no bank balance and no difference
    check ((bank_ending_balance_krw is null) = (balance_diff_krw is null)),
    -- a warning or a difference needs the note
    constraint closings_note_for_warnings
        check (btrim(closing_note) <> ''
               or (missing_evidence_count + duplicate_suspect_count + unlinked_bank_row_count = 0
                   and coalesce(balance_diff_krw, 0) = 0)),
    -- two people: whoever approves is not whoever asked
    constraint closings_cross_approval
        check (status <> 'closed' or (approved_by is not null and approved_at is not null and approved_by <> requested_by)),
    check (status = 'closed' or (approved_by is null and approved_at is null)),
    check ((status = 'cancelled') = (cancelled_by is not null and cancelled_at is not null)),
    check (status = 'cancelled' or (cancelled_by is null and cancelled_at is null))
);
-- One request in flight or done per year; withdrawn requests stay as history
create unique index if not exists fiscal_year_closings_one_active
    on public.fiscal_year_closings (fiscal_year_id) where status in ('requested', 'closed');

alter table public.fiscal_year_closings enable row level security;
revoke all on public.fiscal_year_closings from anon;
revoke insert, update, delete, truncate, references, trigger on public.fiscal_year_closings from authenticated;
grant select on public.fiscal_year_closings to authenticated;
drop policy if exists "readers_read_fiscal_year_closings" on public.fiscal_year_closings;
create policy "readers_read_fiscal_year_closings"
    on public.fiscal_year_closings for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

-- A request is decided once (closed or withdrawn) and its snapshot never changes
create or replace function private.guard_year_closing()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if old.status <> 'requested' or new.status = 'requested' then
        raise exception '마감 요청은 한 번만 확정하거나 철회할 수 있습니다';
    end if;
    if to_jsonb(new) - 'status' - 'approved_by' - 'approved_at' - 'cancelled_by' - 'cancelled_at'
       is distinct from to_jsonb(old) - 'status' - 'approved_by' - 'approved_at' - 'cancelled_by' - 'cancelled_at' then
        raise exception '마감 요청의 내용은 바꿀 수 없습니다';
    end if;
    return new;
end;
$$;
revoke all on function private.guard_year_closing() from public, anon, authenticated;

drop trigger if exists fiscal_year_closings_guard on public.fiscal_year_closings;
create trigger fiscal_year_closings_guard before update on public.fiscal_year_closings
    for each row execute function private.guard_year_closing();
drop trigger if exists fiscal_year_closings_audit on public.fiscal_year_closings;
create trigger fiscal_year_closings_audit after insert or update on public.fiscal_year_closings
    for each row execute function private.write_audit_log();
drop trigger if exists fiscal_year_closings_no_delete on public.fiscal_year_closings;
create trigger fiscal_year_closings_no_delete before delete on public.fiscal_year_closings
    for each row execute function private.forbid_change();
drop trigger if exists fiscal_year_closings_no_truncate on public.fiscal_year_closings;
create trigger fiscal_year_closings_no_truncate before truncate on public.fiscal_year_closings
    for each statement execute function private.forbid_change();

-- History follows the row it describes (the same rule as transactions): add the closings branch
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
               else false
           end);

-- The freeze: a requested close blocks every write of the year until it is closed or withdrawn.
-- Every write RPC ends in this function (directly or through lock_transaction / lock_request / lock_original).
create or replace function private.can_write_year(p_year bigint)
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
        where y.id = p_year
          and y.status = 'open'
          and m.user_id = (select auth.uid())
          and m.status = 'active'
          and not exists (select 1 from public.fiscal_year_closings c
                          where c.fiscal_year_id = y.id and c.status = 'requested')
    );
$$;

-- All gates in one place: the readiness view, the request and the approval read the same numbers.
-- Counts only, never rows: drafts of other people stay invisible.
create or replace function private.year_close_checks(p_year bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    y public.fiscal_years;
    v_balance bigint;
    v_open integer;
    v_requests integer;
    v_missing integer;
    v_dup integer;
    v_unlinked integer;
    v_bank_rows integer;
    v_bank_end bigint;
    v_diff bigint;
begin
    select * into y from public.fiscal_years where id = p_year;
    if not found then
        raise exception '연도를 찾을 수 없습니다';
    end if;

    select coalesce(sum(case when t.kind = 'expense' then -t.amount else t.amount end), 0) into v_balance
    from public.transactions t
    where t.fiscal_year_id = p_year and t.status = 'approved' and t.action = 'record';

    -- CHK-01: draft/rejected of someone who left cannot be cleared by anyone, so they do not block
    select count(*) into v_open
    from public.transactions t
    where t.fiscal_year_id = p_year
      and t.status in ('draft', 'confirming', 'approving', 'rejected')
      and (t.status in ('confirming', 'approving')
           or exists (select 1 from public.memberships m
                      where m.fiscal_year_id = p_year and m.user_id = t.author_id and m.status = 'active'));
    -- CHK-02
    select count(*) into v_requests
    from public.change_requests r
    where r.fiscal_year_id = p_year and r.status in ('confirming', 'approving');
    -- CHK-03
    select count(*) into v_missing
    from public.transactions t
    where t.fiscal_year_id = p_year and t.status = 'approved' and t.action = 'record' and t.kind = 'expense'
      and t.evidence_path = ''
      and not exists (select 1 from public.transaction_evidences e where e.transaction_id = t.id);
    -- CHK-04: drafts and rejections are hard blocks (or abandoned), cancelled and replaced rows do not count
    select count(*) into v_dup
    from public.transactions t
    where t.fiscal_year_id = p_year and t.duplicate_suspect and t.status in ('confirming', 'approving', 'approved');
    select count(*) into v_unlinked
    from public.bank_rows b
    where b.org_id = y.org_id and b.transaction_id is null
      and (b.occurred_at at time zone 'Asia/Seoul')::date between y.starts_on and y.ends_on;
    -- CHK-05: the balance at the end of the year = the last bank row up to that day.
    -- Rows of one second imported before 20261222 got ids by amount, not file order, so the end of the second is read from
    -- the balance chain: the row no other row of that second follows (a follower's balance - in + out is this balance).
    -- shortcut: a same-second +X / -X loop has no chain end; it falls back to `id desc` (right for files imported since
    -- 20261222). Upgrade: backfill a reliable order for the old rows.
    select count(*) into v_bank_rows
    from public.bank_rows b
    where b.org_id = y.org_id and (b.occurred_at at time zone 'Asia/Seoul')::date <= y.ends_on;
    if v_bank_rows > 0 then
        select b.balance into v_bank_end
        from public.bank_rows b
        where b.org_id = y.org_id and (b.occurred_at at time zone 'Asia/Seoul')::date <= y.ends_on
        order by b.occurred_at desc,
                 (not exists (select 1 from public.bank_rows f
                              where f.org_id = b.org_id and f.occurred_at = b.occurred_at and f.id <> b.id
                                and f.balance - f.in_amount + f.out_amount = b.balance)) desc,
                 b.id desc
        limit 1;
        v_diff := v_balance - v_bank_end;
    end if;

    return jsonb_build_object(
        'year_id', p_year,
        'closing_balance_krw', v_balance,
        'chk01_open_transactions', v_open,
        'chk02_open_requests', v_requests,
        'chk06_balance_ok', v_balance between 0 and 100000000,
        'chk03_missing_evidence', v_missing,
        'chk04_duplicate_suspects', v_dup,
        'chk04_unlinked_bank_rows', v_unlinked,
        'bank_row_count', v_bank_rows,
        'bank_ending_balance_krw', v_bank_end,
        'balance_diff_krw', v_diff,
        'blocked', v_open > 0 or v_requests > 0 or v_balance not between 0 and 100000000,
        'note_required', v_missing + v_dup + v_unlinked > 0 or coalesce(v_diff, 0) <> 0);
end;
$$;
revoke all on function private.year_close_checks(bigint) from public, anon, authenticated;

-- The numbers the 총무 sees before asking (any active officer of the year)
create or replace function public.check_fiscal_year_close_readiness(p_year bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
    if auth.uid() is null or not exists (
        select 1 from public.memberships m
        where m.fiscal_year_id = p_year and m.user_id = auth.uid() and m.status = 'active') then
        raise exception '이 연도 임원만 마감 준비 상태를 볼 수 있습니다';
    end if;
    return private.year_close_checks(p_year);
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

-- Withdraw a request: the requester, or whoever holds the 학회장 seat (the 부학회장 when it is empty).
-- Does not call can_write_year (the year is frozen); the status change ends the freeze at once.
create or replace function public.cancel_fiscal_year_close(p_closing_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    c public.fiscal_year_closings;
begin
    select * into c from public.fiscal_year_closings where id = p_closing_id for update;
    if v_uid is null or not found or not (
        (v_uid = c.requested_by and exists (select 1 from public.memberships m
                                            where m.fiscal_year_id = c.fiscal_year_id and m.user_id = v_uid
                                              and m.status = 'active'))
        or v_uid is not distinct from coalesce(private.seat_holder(c.fiscal_year_id, 'approve'),
                                               private.seat_holder(c.fiscal_year_id, 'proxy'))) then
        raise exception '마감 요청을 찾을 수 없거나 철회할 권한이 없습니다';
    end if;
    if c.status <> 'requested' then
        raise exception '진행 중인 마감 요청만 철회할 수 있습니다';
    end if;
    update public.fiscal_year_closings set status = 'cancelled', cancelled_by = v_uid, cancelled_at = now()
    where id = p_closing_id;
end;
$$;

-- 학회장 seat (not the requester) closes the year for good, after checking again that nothing changed
create or replace function public.approve_fiscal_year_close(p_closing_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    c public.fiscal_year_closings;
    y public.fiscal_years;
    v_checks jsonb;
begin
    select * into c from public.fiscal_year_closings where id = p_closing_id;
    if v_uid is null or not found
       or v_uid is distinct from coalesce(private.seat_holder(c.fiscal_year_id, 'approve'),
                                          private.seat_holder(c.fiscal_year_id, 'proxy')) then
        raise exception '마감 요청을 찾을 수 없거나 승인할 권한이 없습니다';
    end if;
    -- year first, then the request (the same order as request_fiscal_year_close); for update waits for writers in flight
    -- (see request_fiscal_year_close for the remaining gap)
    select * into y from public.fiscal_years where id = c.fiscal_year_id for update;
    select * into c from public.fiscal_year_closings where id = p_closing_id for update;
    if c.status <> 'requested' or y.status <> 'open' then
        raise exception '진행 중인 마감 요청만 승인할 수 있습니다';
    end if;
    if c.requested_by = v_uid then
        raise exception '마감을 요청한 사람은 직접 승인할 수 없습니다';
    end if;

    v_checks := private.year_close_checks(c.fiscal_year_id);
    if (v_checks->>'blocked')::boolean then
        raise exception '요청 뒤에 처리할 항목이 생겼습니다. 요청을 철회하고 다시 요청해 주세요';
    end if;
    if (v_checks->>'closing_balance_krw')::bigint <> c.closing_balance_krw then
        raise exception '요청 뒤에 마감 잔액이 달라졌습니다. 요청을 철회하고 다시 요청해 주세요';
    end if;

    update public.fiscal_year_closings set status = 'closed', approved_by = v_uid, approved_at = now()
    where id = p_closing_id;
    update public.fiscal_years set status = 'closed', closed_at = now() where id = c.fiscal_year_id;
end;
$$;

-- The next year as 'pending' (no writes, nothing visible to the next officers until they are registered).
-- Independent of any freeze: it reads seats from memberships and never calls can_write_year.
-- Caller: the 학회장 seat (부학회장 when empty) of the organization's latest open or closed year. Idempotent.
create or replace function public.prepare_next_fiscal_year(p_org bigint)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    base public.fiscal_years;
    v_next bigint;
    v_starts date;
begin
    select * into base from public.fiscal_years y
    where y.org_id = p_org and y.status in ('open', 'closed') order by y.year desc limit 1;
    if v_uid is null or not found
       or v_uid is distinct from coalesce(private.seat_holder(base.id, 'approve'), private.seat_holder(base.id, 'proxy')) then
        raise exception '다음 연도는 학회장이 준비할 수 있습니다';
    end if;
    -- two callers at once: one waits, then finds the row the other made
    perform 1 from public.organizations o where o.id = p_org for no key update;
    select y.id into v_next from public.fiscal_years y where y.org_id = p_org and y.year = base.year + 1;
    if found then
        return v_next;
    end if;
    v_starts := base.ends_on + 1;
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
    values (p_org, base.year + 1, v_starts, (v_starts + interval '1 year')::date - 1, 'pending')
    returning id into v_next;
    return v_next;
end;
$$;

-- Opens the pending year after its predecessor is closed, and writes the carryover in the same transaction.
-- Caller: the 학회장 seat (부학회장 when empty) of the closed year. Returns the carryover transaction.
create or replace function public.open_next_fiscal_year(p_next_year_id bigint)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    nxt public.fiscal_years;
    prior public.fiscal_years;
    c public.fiscal_year_closings;
    v_tx bigint;
begin
    select * into nxt from public.fiscal_years where id = p_next_year_id;
    if found then
        select * into prior from public.fiscal_years y where y.org_id = nxt.org_id and y.year = nxt.year - 1;
    end if;
    if v_uid is null or not found or prior.id is null
       or v_uid is distinct from coalesce(private.seat_holder(prior.id, 'approve'), private.seat_holder(prior.id, 'proxy')) then
        raise exception '다음 연도는 마감된 연도의 학회장이 열 수 있습니다';
    end if;
    select * into nxt from public.fiscal_years where id = p_next_year_id for no key update;
    if nxt.status <> 'pending' then
        raise exception '준비 중인 연도만 열 수 있습니다';
    end if;
    select * into c from public.fiscal_year_closings k where k.fiscal_year_id = prior.id and k.status = 'closed';
    if prior.status <> 'closed' or not found then
        raise exception '앞 연도의 마감이 확정되어야 다음 연도를 열 수 있습니다';
    end if;
    if exists (select 1 from public.transactions t where t.fiscal_year_id = nxt.id and t.kind = 'carryover') then
        raise exception '이 연도에는 이미 이월금이 있습니다';
    end if;

    update public.fiscal_years set status = 'open' where id = nxt.id;
    insert into public.transactions (org_id, fiscal_year_id, kind, occurred_on, amount, summary, author_id, status,
                                     stage_entered_at, submitted_at, decided_at)
    values (nxt.org_id, nxt.id, 'carryover', nxt.starts_on, c.closing_balance_krw, '전년도 마감 이월', v_uid, 'approved',
            now(), now(), now())
    returning id into v_tx;
    insert into public.transaction_signoffs (transaction_id, step, user_id, reason)
    values (v_tx, 'approve', v_uid, '자동 이월');
    return v_tx;
end;
$$;

revoke all on function public.check_fiscal_year_close_readiness(bigint) from public, anon;
revoke all on function public.request_fiscal_year_close(bigint, text, bigint) from public, anon;
revoke all on function public.cancel_fiscal_year_close(bigint) from public, anon;
revoke all on function public.approve_fiscal_year_close(bigint) from public, anon;
revoke all on function public.prepare_next_fiscal_year(bigint) from public, anon;
revoke all on function public.open_next_fiscal_year(bigint) from public, anon;
grant execute on function public.check_fiscal_year_close_readiness(bigint) to authenticated;
grant execute on function public.request_fiscal_year_close(bigint, text, bigint) to authenticated;
grant execute on function public.cancel_fiscal_year_close(bigint) to authenticated;
grant execute on function public.approve_fiscal_year_close(bigint) to authenticated;
grant execute on function public.prepare_next_fiscal_year(bigint) to authenticated;
grant execute on function public.open_next_fiscal_year(bigint) to authenticated;

commit;
