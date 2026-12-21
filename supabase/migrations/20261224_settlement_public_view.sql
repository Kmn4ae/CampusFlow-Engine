-- 6-2A: public (masked) settlement snapshots for the student body.
--
-- The business tables stay closed to anon. What students may see is a frozen, already masked copy made on demand by an
-- officer: public.public_settlement_snapshots. A snapshot holds two jsonb values (a summary and the masked ledger of
-- the period) and an unguessable slug; get_public_settlement(slug) is the ONLY function anon may run.
--
-- Masking is done here, inside the publishing RPC, with the same rules and the same ordering as the public Excel report
-- (engine/settlement_export.py build_settlement_report, mode = public, and Web src/lib/settlement.ts buildReport):
--   * rows: approved records of the year (the ledger_entries rows); a row dated before the year starts (전년도 정정)
--     counts as of the first day of the year, for the opening balance and for the period alike
--   * order inside the period: (occurred_on, income first, id): the running balance never dips for an expense typed
--     before that day's income
--   * income rows: counterparty ''
--   * rows of a student-money category (student_fee, student_refund, event_fee): counterparty '' and the summary is
--     replaced by the category name (the DB does not stop an officer from typing a name into either)
--   * never copied: memo, evidence paths, students, payments, refunds, bank rows, user / org / year / transaction ids
--
-- Who may publish or withdraw: an ACTIVE member of that year whose role has can_confirm, can_approve or can_proxy_approve
-- (총무, 학회장, 부학회장). The publisher may withdraw it later while still an active member of the year.
-- Year state: 'open' or 'closed' (the official settlement of a closed year is exactly what gets published); a year that
-- has not opened ('pending') has nothing to publish. A requested year close (the 6-1 write freeze) does NOT block
-- publishing: publishing writes no ledger row, and while the freeze lasts the approved rows cannot change, so the copy
-- cannot go stale because of it. A later change (correction in a following year) needs a new snapshot; the old one stays
-- exactly as published until it is withdrawn or expires.
--
-- Audit: public.audit_log.row_id is a bigint and private.write_audit_log() logs new.id, so a uuid id cannot use that
-- function. The table therefore has a bigint identity "seq" next to the uuid id, and its own trigger function logs
-- seq without the two (large, public, immutable) json columns.
--
-- Existing projects: run this file once. Do not run 20261211..20261223 again afterwards (the audit_log policy goes back
-- to the old body).
begin;

create table if not exists public.public_settlement_snapshots (
    id uuid primary key default pg_catalog.gen_random_uuid(),
    seq bigint generated always as identity unique, -- audit_log.row_id
    org_id bigint not null,
    fiscal_year_id bigint not null,
    -- 32 hex = 122 random bits (pg_catalog.gen_random_uuid() needs no extension, unlike gen_random_bytes)
    share_slug text not null unique check (share_slug ~ '^[0-9a-f]{32}$'),
    title text not null check (btrim(title) <> '' and char_length(title) <= 100),
    period_starts_on date not null,
    period_ends_on date not null,
    published_by uuid not null references auth.users(id),
    published_at timestamptz not null default now(),
    expires_at timestamptz,
    revoked_at timestamptz,
    revoked_by uuid references auth.users(id),
    summary_json jsonb not null check (jsonb_typeof(summary_json) = 'object'),
    masked_ledger_json jsonb not null check (jsonb_typeof(masked_ledger_json) = 'array'),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    check (period_starts_on <= period_ends_on),
    check ((revoked_at is null) = (revoked_by is null)),
    check (expires_at is null or expires_at > published_at)
);
create index if not exists public_settlement_snapshots_year
    on public.public_settlement_snapshots (fiscal_year_id, published_at desc);

alter table public.public_settlement_snapshots enable row level security;
revoke all on public.public_settlement_snapshots from anon;
revoke insert, update, delete, truncate, references, trigger on public.public_settlement_snapshots from authenticated;
grant select on public.public_settlement_snapshots to authenticated;
drop policy if exists "readers_read_settlement_snapshots" on public.public_settlement_snapshots;
create policy "readers_read_settlement_snapshots"
    on public.public_settlement_snapshots for select to authenticated
    using (fiscal_year_id in (select private.my_readable_year_ids()));

-- A snapshot never changes; the one allowed update is the single withdrawal (revoked_at and revoked_by, once)
create or replace function private.guard_settlement_snapshot()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if old.revoked_at is not null or new.revoked_at is null or new.revoked_by is null
       or to_jsonb(new) - 'revoked_at' - 'revoked_by' is distinct from to_jsonb(old) - 'revoked_at' - 'revoked_by' then
        raise exception '공개 결산은 한 번 폐기하는 것 외에는 수정할 수 없습니다';
    end if;
    return new;
end;
$$;

create or replace function private.write_snapshot_audit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
    values (tg_table_name, new.seq, tg_op,
            case when tg_op = 'UPDATE' then to_jsonb(old) - 'summary_json' - 'masked_ledger_json' end,
            to_jsonb(new) - 'summary_json' - 'masked_ledger_json', auth.uid());
    return null;
end;
$$;
revoke all on function private.guard_settlement_snapshot() from public, anon, authenticated;
revoke all on function private.write_snapshot_audit() from public, anon, authenticated;

drop trigger if exists settlement_snapshots_guard on public.public_settlement_snapshots;
create trigger settlement_snapshots_guard before update on public.public_settlement_snapshots
    for each row execute function private.guard_settlement_snapshot();
drop trigger if exists settlement_snapshots_audit on public.public_settlement_snapshots;
create trigger settlement_snapshots_audit after insert or update on public.public_settlement_snapshots
    for each row execute function private.write_snapshot_audit();
drop trigger if exists settlement_snapshots_no_delete on public.public_settlement_snapshots;
create trigger settlement_snapshots_no_delete before delete on public.public_settlement_snapshots
    for each row execute function private.forbid_change();
drop trigger if exists settlement_snapshots_no_truncate on public.public_settlement_snapshots;
create trigger settlement_snapshots_no_truncate before truncate on public.public_settlement_snapshots
    for each statement execute function private.forbid_change();

-- History follows the row it describes: add the snapshots branch (the log row carries seq, not the uuid)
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
               else false
           end);

-- Publish: make the masked copy of one period of one year
create or replace function public.publish_settlement_snapshot(
    p_fiscal_year_id bigint, p_starts_on date, p_ends_on date, p_title text, p_expires_at timestamptz default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    y public.fiscal_years;
    v_title text := btrim(coalesce(p_title, ''));
    v_slug text := replace(pg_catalog.gen_random_uuid()::text, '-', '');
    v_summary jsonb;
    v_ledger jsonb;
    v_id uuid;
    v_at timestamptz;
begin
    if v_uid is null or not exists (
        select 1 from public.memberships m join public.org_roles r on r.id = m.role_id
        where m.fiscal_year_id = p_fiscal_year_id and m.user_id = v_uid and m.status = 'active'
          and (r.can_confirm or r.can_approve or r.can_proxy_approve)
    ) then
        raise exception '결산 공개는 총무·학회장·부학회장만 할 수 있습니다';
    end if;
    select * into y from public.fiscal_years where id = p_fiscal_year_id;
    if y.status not in ('open', 'closed') then
        raise exception '열려 있거나 마감된 연도만 결산을 공개할 수 있습니다';
    end if;
    if p_starts_on is null or p_ends_on is null or p_starts_on > p_ends_on then
        raise exception '기간의 시작일이 끝나는 날보다 늦습니다';
    end if;
    if p_starts_on < y.starts_on or p_ends_on > y.ends_on then
        raise exception '결산 기간은 회계연도 안이어야 합니다';
    end if;
    if v_title = '' or char_length(v_title) > 100 then
        raise exception '제목은 1~100자로 적어 주세요';
    end if;
    if p_expires_at is not null and p_expires_at <= now() then
        raise exception '공개 기한은 지금보다 뒤여야 합니다';
    end if;

    -- One statement: the ledger and every number of the summary come from the same rows
    with base as (
        select t.id, t.kind, t.amount, t.occurred_on, t.prior_year_correction,
               greatest(t.occurred_on, y.starts_on) as eff,
               coalesce(c.name, '') as category,
               (coalesce(c.student_fee, false) or coalesce(c.student_refund, false) or coalesce(c.event_fee, false)) as student_money,
               coalesce(e.name, '') as event_name,
               t.counterparty, t.summary,
               case when t.kind = 'income' then t.amount else -t.amount end as sgn
        from public.transactions t
        left join public.categories c on c.id = t.category_id
        left join public.events e on e.id = t.event_id
        where t.fiscal_year_id = p_fiscal_year_id and t.status = 'approved' and t.action = 'record'
    ),
    carry as (select coalesce(sum(amount), 0)::bigint as v from base where kind = 'carryover'),
    rows_ as (select * from base where kind in ('income', 'expense')),
    opening as (select (select v from carry) + coalesce(sum(sgn), 0)::bigint as v from rows_ where eff < p_starts_on),
    closing as (select (select v from carry) + coalesce(sum(sgn), 0)::bigint as v from rows_ where eff <= p_ends_on),
    period as (
        select r.*, row_number() over w as rn, ((select v from opening) + sum(r.sgn) over w)::bigint as balance
        from rows_ r
        where r.eff between p_starts_on and p_ends_on
        window w as (order by r.occurred_on, (r.kind <> 'income'), r.id)
    ),
    cat_sum as (
        select kind, category as name, count(*) as n, sum(amount)::bigint as total
        from period group by kind, category
    ),
    ev_sum as (
        select event_name as name, coalesce(sum(amount) filter (where kind = 'income'), 0)::bigint as income,
               coalesce(sum(amount) filter (where kind = 'expense'), 0)::bigint as expense, count(*) as n
        from period where event_name <> '' group by event_name
    )
    select
        (select coalesce(jsonb_agg(jsonb_build_object(
            'no', p.rn, 'date', p.occurred_on, 'kind', p.kind, 'prior_year_correction', p.prior_year_correction,
            'category', p.category, 'event', p.event_name,
            'counterparty', case when p.kind = 'income' or p.student_money then '' else p.counterparty end,
            'summary', case when p.student_money then p.category else p.summary end,
            'income', case when p.kind = 'income' then p.amount else 0 end,
            'expense', case when p.kind = 'income' then 0 else p.amount end,
            'balance', p.balance) order by p.rn), '[]'::jsonb) from period p),
        jsonb_build_object(
            'org_name', (select o.name from public.organizations o where o.id = y.org_id),
            'year', y.year, 'cabinet_name', y.cabinet_name,
            'period_starts_on', p_starts_on, 'period_ends_on', p_ends_on,
            'opening_balance', (select v from opening),
            'period_income', (select coalesce(sum(amount), 0)::bigint from period where kind = 'income'),
            'period_expense', (select coalesce(sum(amount), 0)::bigint from period where kind = 'expense'),
            'closing_balance', (select v from closing),
            -- income first, then by total (largest first), then name: the order of the Excel report (collation C = code points)
            'categories', (select coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'name', s.name, 'count', s.n, 'total', s.total)
                                  order by (s.kind <> 'income'), s.total desc, s.name collate "C"), '[]'::jsonb) from cat_sum s),
            'events', (select coalesce(jsonb_agg(jsonb_build_object('name', s.name, 'income', s.income, 'expense', s.expense,
                                  'net', s.income - s.expense, 'count', s.n) order by s.name collate "C"), '[]'::jsonb) from ev_sum s))
    into v_ledger, v_summary;

    insert into public.public_settlement_snapshots
        (org_id, fiscal_year_id, share_slug, title, period_starts_on, period_ends_on, published_by, expires_at,
         summary_json, masked_ledger_json)
    values (y.org_id, y.id, v_slug, v_title, p_starts_on, p_ends_on, v_uid, p_expires_at, v_summary, v_ledger)
    returning id, published_at into v_id, v_at;
    return jsonb_build_object('id', v_id, 'share_slug', v_slug, 'published_at', v_at, 'expires_at', p_expires_at);
end;
$$;

-- Withdraw: once, at once. Unknown id and no right answer the same way, so an id cannot be probed.
create or replace function public.revoke_settlement_snapshot(p_snapshot_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    s public.public_settlement_snapshots;
begin
    select * into s from public.public_settlement_snapshots where id = p_snapshot_id;
    if v_uid is null or not found or not exists (
        select 1 from public.memberships m join public.org_roles r on r.id = m.role_id
        where m.fiscal_year_id = s.fiscal_year_id and m.user_id = v_uid and m.status = 'active'
          and (r.can_confirm or r.can_approve or r.can_proxy_approve or s.published_by = v_uid)
    ) then
        raise exception '이 공개 결산을 폐기할 권한이 없습니다';
    end if;
    -- lock only after the right is proven (an outsider must not be able to hold the row), then look again
    select * into s from public.public_settlement_snapshots where id = p_snapshot_id for update;
    if s.revoked_at is not null then
        raise exception '이미 폐기된 공개 결산입니다';
    end if;
    update public.public_settlement_snapshots set revoked_at = now(), revoked_by = v_uid where id = s.id;
end;
$$;

-- The public read. The only function anon may run. A wrong, withdrawn or expired slug all answer NULL.
-- No id, no publisher, no org id leaves here.
create or replace function public.get_public_settlement(p_share_slug text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select jsonb_build_object('title', s.title, 'period_starts_on', s.period_starts_on, 'period_ends_on', s.period_ends_on,
                              'published_at', s.published_at, 'expires_at', s.expires_at,
                              'summary', s.summary_json, 'ledger', s.masked_ledger_json)
    from public.public_settlement_snapshots s
    where s.share_slug = p_share_slug and s.revoked_at is null and (s.expires_at is null or s.expires_at > now());
$$;

revoke all on function public.publish_settlement_snapshot(bigint, date, date, text, timestamptz) from public, anon;
revoke all on function public.revoke_settlement_snapshot(uuid) from public, anon;
revoke all on function public.get_public_settlement(text) from public;
grant execute on function public.publish_settlement_snapshot(bigint, date, date, text, timestamptz) to authenticated;
grant execute on function public.revoke_settlement_snapshot(uuid) to authenticated;
grant execute on function public.get_public_settlement(text) to anon, authenticated;

commit;
