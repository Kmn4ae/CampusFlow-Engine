-- 7-3: each officer of the next year confirms that they took over the closed year (acknowledge_handover).
-- A soft check: open_next_fiscal_year does not look at it, and nothing else waits for it.
-- Rules (decided 2026-12-23):
--   * Once per person and closed year, whatever seats they hold. It is never changed or withdrawn, and it stays when they
--     leave office.
--   * It still works while the close of the next year itself is requested: it changes neither the ledger nor a seat.
--   * Officers of the closed year read who confirmed (the name), and not which seat they hold nor how many are missing:
--     memberships and fiscal_years stay as closed to them as before.
-- Lock order: the next fiscal year, then the insert (which only key-shares both years and the closing).
-- Run after 20261229. Do not run earlier migrations again (shares_org_with and the audit_log policy would revert).
-- Safe to rerun.
begin;

create table if not exists public.handover_acknowledgements (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    closing_id bigint not null references public.fiscal_year_closings(id),
    closing_fiscal_year_id bigint not null, -- the year that was closed
    next_fiscal_year_id bigint not null,    -- the year whose officer takes over
    user_id uuid not null references auth.users(id),
    note text not null default '' check (char_length(note) <= 300),
    acknowledged_at timestamptz not null default now(),
    unique (closing_id, user_id),
    foreign key (org_id, closing_fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, next_fiscal_year_id) references public.fiscal_years(org_id, id),
    check (closing_fiscal_year_id <> next_fiscal_year_id)
);

alter table public.handover_acknowledgements enable row level security;
revoke all on public.handover_acknowledgements from anon;
revoke insert, update, delete, truncate, references, trigger on public.handover_acknowledgements from authenticated;
grant select on public.handover_acknowledgements to authenticated;

drop trigger if exists handover_acknowledgements_no_change on public.handover_acknowledgements;
create trigger handover_acknowledgements_no_change before update or delete on public.handover_acknowledgements
    for each row execute function private.forbid_change();
drop trigger if exists handover_acknowledgements_no_truncate on public.handover_acknowledgements;
create trigger handover_acknowledgements_no_truncate before truncate on public.handover_acknowledgements
    for each statement execute function private.forbid_change();
drop trigger if exists handover_acknowledgements_audit on public.handover_acknowledgements;
create trigger handover_acknowledgements_audit after insert on public.handover_acknowledgements
    for each row execute function private.write_audit_log();

drop policy if exists "readers_read_handover_acknowledgements" on public.handover_acknowledgements;
create policy "readers_read_handover_acknowledgements"
    on public.handover_acknowledgements for select to authenticated
    using (closing_fiscal_year_id in (select private.my_readable_year_ids())
           or next_fiscal_year_id in (select private.my_readable_year_ids()));

-- Names: as in 20261227, plus the people who confirmed the handover of a year the caller reads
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
        )
        or exists (
            select 1
            from public.handover_acknowledgements h
            where h.user_id = p_user
              and private.can_read_year(h.closing_fiscal_year_id)
        );
$$;

-- An officer of the year after a closed one confirms, once, that they took over
create or replace function public.acknowledge_handover(p_closing_id bigint, p_note text default '')
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_note text := coalesce(p_note, '');
    c public.fiscal_year_closings;
    nxt public.fiscal_years;
    v_id bigint;
begin
    select * into c from public.fiscal_year_closings where id = p_closing_id;
    select n.* into nxt
    from public.fiscal_years prior
    join public.fiscal_years n on n.org_id = prior.org_id and n.year = prior.year + 1
    where prior.id = c.fiscal_year_id;
    -- one answer for an unknown closing, no next year and no seat in it. Checked before the lock (a stranger takes none)
    -- and again after it (the wait may have ended the caller's own term).
    if not private.is_year_officer(nxt.id, v_uid) then
        raise exception '다음 연도의 임원만 인계를 확인할 수 있습니다';
    end if;
    select * into nxt from public.fiscal_years where id = nxt.id for no key update;
    if not private.is_year_officer(nxt.id, v_uid) then
        raise exception '다음 연도의 임원만 인계를 확인할 수 있습니다';
    end if;
    if nxt.status not in ('pending', 'open') then
        raise exception '이미 마감된 연도의 임원은 인계를 확인할 수 없습니다';
    end if;
    if c.status <> 'closed' then
        raise exception '마감이 확정된 연도만 인계를 확인할 수 있습니다';
    end if;
    if char_length(v_note) > 300 then
        raise exception '인계 메모는 300자까지 적을 수 있습니다';
    end if;
    if exists (select 1 from public.handover_acknowledgements h where h.closing_id = c.id and h.user_id = v_uid) then
        raise exception '이미 인계를 확인했습니다';
    end if;
    insert into public.handover_acknowledgements (org_id, closing_id, closing_fiscal_year_id, next_fiscal_year_id, user_id, note)
    values (c.org_id, c.id, c.fiscal_year_id, nxt.id, v_uid, v_note)
    returning id into v_id;
    return v_id;
end;
$$;

revoke all on function public.acknowledge_handover(bigint, text) from public, anon;
grant execute on function public.acknowledge_handover(bigint, text) to authenticated;

-- History follows the row it describes: add the handover_acknowledgements branch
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
               when 'handover_acknowledgements' then
                   exists (select 1 from public.handover_acknowledgements h where h.id = row_id)
               else false
           end);

commit;
