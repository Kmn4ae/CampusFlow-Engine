-- RLS InitPlan, missing hot-path indexes and an indexed link history in audit_log.
--
-- Why: policies such as `(select private.can_read_year(fiscal_year_id))` pass a ROW column to a SECURITY DEFINER
-- function. A subquery that reads the row cannot be an InitPlan, so the helper (and the memberships/fiscal_years reads
-- inside it) ran once per row. The new helpers below take no arguments and return the caller's SET of ids; a policy
-- written as `col in (select private.my_*_ids())` is an uncorrelated subquery: Postgres evaluates it once per
-- statement (a hashed SubPlan) and then only probes the hash for each row.
--
-- The access rules are NOT changed: every `my_*_ids()` is the set form of the scalar helper it replaces
--   my_org_ids()          = { o : is_org_member(o) }
--   my_readable_year_ids()= { y : can_read_year(y) }
--   my_roster_org_ids()   = { o : can_read_roster(o) }
-- The scalar helpers stay: write RPCs, Storage policies and shares_org_with still call them.
--
-- Run once on top of 20261220 (do not re-run older migrations afterwards: they would put the old policies back).
-- Tests (local scratch cluster only): supabase/tests/security_baseline_test.sql (§9) and the nine older suites.
begin;

-- 1. Set-returning helpers (no arguments: the caller is auth.uid())
create or replace function private.my_org_ids()
returns setof bigint
language sql
stable
security definer
set search_path = ''
as $$
    select distinct m.org_id
    from public.memberships m
    where m.user_id = (select auth.uid())
      and m.status = 'active';
$$;

-- Same rule as can_read_year: an officer reads their own year and every EARLIER year of the organization
create or replace function private.my_readable_year_ids()
returns setof bigint
language sql
stable
security definer
set search_path = ''
as $$
    select target.id
    from public.fiscal_years target
    where exists (
        select 1
        from public.fiscal_years mine
        join public.memberships m on m.fiscal_year_id = mine.id
        where mine.org_id = target.org_id
          and mine.year >= target.year
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- Same rule as can_read_roster: active officer of an open or pending year of the organization
create or replace function private.my_roster_org_ids()
returns setof bigint
language sql
stable
security definer
set search_path = ''
as $$
    select distinct y.org_id
    from public.fiscal_years y
    join public.memberships m on m.fiscal_year_id = y.id
    where y.status in ('open', 'pending')
      and m.user_id = (select auth.uid())
      and m.status = 'active';
$$;

revoke all on function private.my_org_ids() from public, anon;
revoke all on function private.my_readable_year_ids() from public, anon;
revoke all on function private.my_roster_org_ids() from public, anon;
grant execute on function private.my_org_ids() to authenticated, service_role;
grant execute on function private.my_readable_year_ids() to authenticated, service_role;
grant execute on function private.my_roster_org_ids() to authenticated, service_role;

-- 2. audit_log: the transaction a link row belongs to, as a real column (audit_log is append-only, so a generated
-- column instead of an UPDATE backfill). Only the four link tables carry a transaction_id in their rows.
alter table public.audit_log
    add column if not exists transaction_id bigint generated always as (
        case when table_name in ('student_payments', 'event_payments', 'student_refunds', 'transaction_evidences')
             then (coalesce(new_row, old_row)->>'transaction_id')::bigint
        end
    ) stored;

create index if not exists audit_log_transaction_id
    on public.audit_log (table_name, transaction_id, id)
    where transaction_id is not null;

-- 3. Policies: same rules, set form
drop policy if exists "members_read_organizations" on public.organizations;
create policy "members_read_organizations"
    on public.organizations for select to authenticated
    using (id in (select private.my_org_ids()));

drop policy if exists "members_read_org_roles" on public.org_roles;
create policy "members_read_org_roles"
    on public.org_roles for select to authenticated
    using (org_id in (select private.my_org_ids()));

drop policy if exists "readers_read_fiscal_years" on public.fiscal_years;
create policy "readers_read_fiscal_years"
    on public.fiscal_years for select to authenticated
    using (id in (select private.my_readable_year_ids()));

drop policy if exists "readers_read_memberships" on public.memberships;
create policy "readers_read_memberships"
    on public.memberships for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

drop policy if exists "members_read_categories" on public.categories;
create policy "members_read_categories"
    on public.categories for select to authenticated
    using (org_id in (select private.my_org_ids()));

-- Rows never submitted (drafts, and drafts cancelled before submitting) stay private to their author
drop policy if exists "readers_read_transactions" on public.transactions;
create policy "readers_read_transactions"
    on public.transactions for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids())
           and (submitted_at is not null or author_id = (select auth.uid())));

drop policy if exists "readers_read_events" on public.events;
create policy "readers_read_events"
    on public.events for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

-- Requests about students follow the roster
drop policy if exists "readers_read_change_requests" on public.change_requests;
create policy "readers_read_change_requests"
    on public.change_requests for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids())
           and (kind not in ('student_cohort', 'legacy_payments', 'student_entry_type')
                or org_id in (select private.my_roster_org_ids())));

drop policy if exists "roster_readers_read_students" on public.students;
create policy "roster_readers_read_students"
    on public.students for select to authenticated
    using (org_id in (select private.my_roster_org_ids()));

drop policy if exists "members_read_cohort_fees" on public.cohort_fees;
create policy "members_read_cohort_fees"
    on public.cohort_fees for select to authenticated
    using (org_id in (select private.my_org_ids()));

drop policy if exists "roster_readers_read_student_payments" on public.student_payments;
create policy "roster_readers_read_student_payments"
    on public.student_payments for select to authenticated
    using (org_id in (select private.my_roster_org_ids())
           and (transaction_id is null or exists (select 1 from public.transactions t where t.id = transaction_id)));

drop policy if exists "roster_readers_read_bank_rows" on public.bank_rows;
create policy "roster_readers_read_bank_rows"
    on public.bank_rows for select to authenticated
    using (org_id in (select private.my_roster_org_ids()));

drop policy if exists "members_read_event_fees" on public.event_fees;
create policy "members_read_event_fees"
    on public.event_fees for select to authenticated
    using (org_id in (select private.my_org_ids()));

drop policy if exists "roster_readers_read_event_participants" on public.event_participants;
create policy "roster_readers_read_event_participants"
    on public.event_participants for select to authenticated
    using (org_id in (select private.my_roster_org_ids()));

drop policy if exists "roster_readers_read_event_payments" on public.event_payments;
create policy "roster_readers_read_event_payments"
    on public.event_payments for select to authenticated
    using (org_id in (select private.my_roster_org_ids())
           and exists (select 1 from public.transactions t where t.id = transaction_id));

drop policy if exists "members_read_fee_policies" on public.fee_policies;
create policy "members_read_fee_policies"
    on public.fee_policies for select to authenticated
    using (org_id in (select private.my_org_ids()));

drop policy if exists "roster_readers_read_student_refunds" on public.student_refunds;
create policy "roster_readers_read_student_refunds"
    on public.student_refunds for select to authenticated
    using (org_id in (select private.my_roster_org_ids())
           and exists (select 1 from public.transactions t where t.id = transaction_id));

drop policy if exists "roster_readers_read_transaction_evidences" on public.transaction_evidences;
create policy "roster_readers_read_transaction_evidences"
    on public.transaction_evidences for select to authenticated
    using (org_id in (select private.my_roster_org_ids())
           and exists (select 1 from public.transactions t where t.id = transaction_id));

-- History follows the row it describes; removed links are judged from the logged row itself. The four link tables
-- use the generated audit_log.transaction_id (a missing one, as for legacy payments, is judged as before).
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
               else false
           end);

-- 4. Indexes for the screens' list queries (Web: eq(org_id|fiscal_year_id|user_id) + order(id); revisions of a row)
create index if not exists transactions_replaces_id
    on public.transactions (replaces_id) where replaces_id is not null;
create index if not exists transactions_approved_category
    on public.transactions (org_id, category_id, id) where status = 'approved' and action = 'record';
create index if not exists student_payments_org
    on public.student_payments (org_id, id);
create index if not exists student_refunds_org
    on public.student_refunds (org_id, id);
create index if not exists event_fees_year
    on public.event_fees (fiscal_year_id, id);
create index if not exists event_participants_year
    on public.event_participants (fiscal_year_id, id);
create index if not exists event_payments_org
    on public.event_payments (org_id, id);
create index if not exists officer_warnings_membership
    on public.officer_warnings (membership_id, id);
create index if not exists memberships_user_year
    on public.memberships (user_id, fiscal_year_id);

commit;
