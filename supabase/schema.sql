-- Reference schema applied to Supabase project (Campusflow Engineering)
-- Mirrors public.catalog_merchants, public.catalog_items, public.receipts, public.receipt_items, public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles, public.categories,
-- public.transactions, public.transaction_signoffs, public.officer_warnings, public.audit_log (view public.ledger_entries),
-- public.events, public.change_requests, public.request_signoffs, public.bank_rows; storage.objects policies for receipt-images

-- One business number covers many branches (e.g. 이마트), so a store is keyed by both.
-- Existing projects: run supabase/migrations/20261206_catalog_merchants_branches.sql once.
create table if not exists public.catalog_merchants (
    business_number text not null,
    canonical_name text not null,
    confirm_count integer not null default 1 check (confirm_count > 0),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    primary key (business_number, canonical_name)
);

create table if not exists public.catalog_items (
    id bigint generated always as identity primary key,
    business_number text not null default '',
    barcode text not null default '',
    canonical_name text not null,
    unit_price integer,
    confirm_count integer not null default 1 check (confirm_count > 0),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint uq_catalog_items_biz_barcode_name unique (business_number, barcode, canonical_name)
);

create index if not exists idx_catalog_items_business_number
    on public.catalog_items (business_number)
    where business_number <> '';

create index if not exists idx_catalog_items_barcode
    on public.catalog_items (barcode)
    where barcode <> '';

create index if not exists idx_catalog_items_canonical_name
    on public.catalog_items (canonical_name);

create table if not exists public.catalog_aliases (
    id bigint generated always as identity primary key,
    business_number text not null default '',
    raw_text text not null,
    canonical_name text not null,
    confirm_count integer not null default 1 check (confirm_count > 0),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint uq_catalog_aliases_biz_raw unique (business_number, raw_text)
);

create index if not exists idx_catalog_aliases_raw_text
    on public.catalog_aliases (raw_text);

create index if not exists idx_catalog_aliases_business_number
    on public.catalog_aliases (business_number)
    where business_number <> '';

create table if not exists public.receipts (
    id bigint generated always as identity primary key,
    user_id uuid,
    source_filename text not null default '',
    file_hash text not null default '',
    receipt_fingerprint text not null default '',
    image_path text not null default '',
    merchant_name text not null default '',
    business_number text not null default '',
    representative text not null default '',
    approval_number text not null default '',
    transaction_date text not null default '',
    subtotal bigint,
    tax bigint,
    discount_amount bigint,
    total_amount bigint,
    items_sum bigint not null default 0,
    is_balanced boolean not null default false,
    business_number_valid boolean,
    tax_consistent boolean,
    blur_score double precision,
    warnings jsonb not null default '[]'::jsonb,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

create index if not exists idx_receipts_user_id
    on public.receipts (user_id)
    where user_id is not null;

create index if not exists idx_receipts_business_number
    on public.receipts (business_number)
    where business_number <> '';

create index if not exists idx_receipts_approval_number
    on public.receipts (approval_number)
    where approval_number <> '';

create index if not exists idx_receipts_created_at
    on public.receipts (created_at desc);

create unique index if not exists uq_receipts_user_file_hash
    on public.receipts (
        coalesce(user_id, '00000000-0000-0000-0000-000000000000'::uuid),
        file_hash
    )
    where file_hash <> '';

create index if not exists idx_receipts_user_fingerprint
    on public.receipts (
        coalesce(user_id, '00000000-0000-0000-0000-000000000000'::uuid),
        receipt_fingerprint
    )
    where receipt_fingerprint <> '';

create table if not exists public.receipt_items (
    id bigint generated always as identity primary key,
    receipt_id bigint not null references public.receipts(id) on delete cascade,
    line_order integer not null default 1,
    name text not null,
    barcode text not null default '',
    quantity integer not null default 1,
    unit_price integer,
    amount bigint not null default 0,
    confidence double precision not null default 1.0,
    raw_line text not null default '',
    created_at timestamptz not null default now()
);

create index if not exists idx_receipt_items_receipt_id
    on public.receipt_items (receipt_id);

alter table public.catalog_merchants enable row level security;
alter table public.catalog_items enable row level security;
alter table public.catalog_aliases enable row level security;
alter table public.receipts enable row level security;
alter table public.receipt_items enable row level security;

create policy "catalog_aliases_authenticated_read"
    on public.catalog_aliases
    for select
    to authenticated
    using (true);

-- Existing projects: run supabase/migrations/20261210_receipts_owner_rls.sql once.
-- Signed-in users (the API forwards their JWT) read the catalog; writes stay with the service-role key.
create policy "authenticated_read_catalog_merchants"
    on public.catalog_merchants
    for select
    to authenticated
    using (true);

create policy "authenticated_read_catalog_items"
    on public.catalog_items
    for select
    to authenticated
    using (true);

-- Each user reaches only their own receipts; rows with user_id null are service-role only.
create policy "users_select_own_receipts"
    on public.receipts
    for select
    to authenticated
    using ((select auth.uid()) = user_id);

create policy "users_insert_own_receipts"
    on public.receipts
    for insert
    to authenticated
    with check ((select auth.uid()) = user_id);

create policy "users_update_own_receipts"
    on public.receipts
    for update
    to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy "users_delete_own_receipts"
    on public.receipts
    for delete
    to authenticated
    using ((select auth.uid()) = user_id);

create policy "users_select_own_receipt_items"
    on public.receipt_items
    for select
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

create policy "users_insert_own_receipt_items"
    on public.receipt_items
    for insert
    to authenticated
    with check (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

create policy "users_update_own_receipt_items"
    on public.receipt_items
    for update
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ))
    with check (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

create policy "users_delete_own_receipt_items"
    on public.receipt_items
    for delete
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

-- Existing projects: run supabase/migrations/20261208_receipt_rpc_and_fingerprint.sql once.
-- Explicit column lists: id is GENERATED ALWAYS and created_at must take its default.
create or replace function public.save_receipt_with_items(p_receipt jsonb, p_items jsonb)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
    v_id bigint;
begin
    insert into public.receipts (
        user_id, source_filename, file_hash, receipt_fingerprint, image_path, merchant_name,
        business_number, representative, approval_number, transaction_date, subtotal, tax,
        discount_amount, total_amount, items_sum, is_balanced, business_number_valid,
        tax_consistent, blur_score, warnings, updated_at
    )
    select
        r.user_id, r.source_filename, r.file_hash, r.receipt_fingerprint, r.image_path, r.merchant_name,
        r.business_number, r.representative, r.approval_number, r.transaction_date, r.subtotal, r.tax,
        r.discount_amount, r.total_amount, r.items_sum, r.is_balanced, r.business_number_valid,
        r.tax_consistent, r.blur_score, r.warnings, r.updated_at
    from jsonb_populate_record(null::public.receipts, p_receipt) r
    returning id into v_id;

    insert into public.receipt_items (
        receipt_id, line_order, name, barcode, quantity, unit_price, amount, confidence, raw_line
    )
    select v_id, i.line_order, i.name, i.barcode, i.quantity, i.unit_price, i.amount, i.confidence, i.raw_line
    from jsonb_populate_recordset(null::public.receipt_items, coalesce(p_items, '[]'::jsonb)) i;

    return v_id;
end;
$$;

-- Absent keys in p_patch keep the stored value; explicit nulls set NULL.
create or replace function public.update_receipt_with_items(
    p_receipt_id bigint,
    p_patch jsonb,
    p_items jsonb,
    p_arithmetic_warnings jsonb default null
)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
    v_row public.receipts%rowtype;
    v_old_appr text;
begin
    select * into v_row from public.receipts where id = p_receipt_id for update;
    if not found then
        raise exception 'receipt % not found', p_receipt_id using errcode = 'P0002';
    end if;

    v_old_appr := regexp_replace(coalesce(v_row.approval_number, ''), '[[:space:]-]', '', 'g');
    v_row := jsonb_populate_record(v_row, p_patch);

    -- A rescan that missed the approval sends the 3-segment key; the kept stored approval must stay in it.
    if not (p_patch ? 'approval_number')
        and v_old_appr <> ''
        and v_row.receipt_fingerprint <> ''
        and cardinality(string_to_array(v_row.receipt_fingerprint, '|')) = 3
    then
        v_row.receipt_fingerprint := v_row.receipt_fingerprint || '|' || v_old_appr;
    end if;

    -- Keep in sync with engine/schemas.py _BALANCE_WARNING_PREFIXES.
    if p_arithmetic_warnings is not null then
        v_row.warnings := coalesce(
            (
                select jsonb_agg(t.w order by t.ord)
                from jsonb_array_elements_text(v_row.warnings) with ordinality t(w, ord)
                where not (
                    starts_with(t.w, 'Subtotal (')
                    or starts_with(t.w, 'Items sum (')
                    or starts_with(t.w, 'Total amount could not')
                )
            ),
            '[]'::jsonb
        ) || p_arithmetic_warnings;
    end if;

    update public.receipts set (
        source_filename, receipt_fingerprint, image_path, merchant_name, business_number,
        representative, approval_number, transaction_date, subtotal, tax, discount_amount,
        total_amount, items_sum, is_balanced, business_number_valid, tax_consistent, blur_score,
        warnings, updated_at
    ) = (
        v_row.source_filename, v_row.receipt_fingerprint, v_row.image_path, v_row.merchant_name, v_row.business_number,
        v_row.representative, v_row.approval_number, v_row.transaction_date, v_row.subtotal, v_row.tax, v_row.discount_amount,
        v_row.total_amount, v_row.items_sum, v_row.is_balanced, v_row.business_number_valid, v_row.tax_consistent, v_row.blur_score,
        v_row.warnings, v_row.updated_at
    )
    where id = p_receipt_id;

    delete from public.receipt_items where receipt_id = p_receipt_id;

    insert into public.receipt_items (
        receipt_id, line_order, name, barcode, quantity, unit_price, amount, confidence, raw_line
    )
    select p_receipt_id, i.line_order, i.name, i.barcode, i.quantity, i.unit_price, i.amount, i.confidence, i.raw_line
    from jsonb_populate_recordset(null::public.receipt_items, coalesce(p_items, '[]'::jsonb)) i;

    return p_receipt_id;
end;
$$;

revoke all on function public.save_receipt_with_items(jsonb, jsonb) from public, anon;
grant execute on function public.save_receipt_with_items(jsonb, jsonb) to authenticated, service_role;

revoke all on function public.update_receipt_with_items(bigint, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.update_receipt_with_items(bigint, jsonb, jsonb, jsonb) to authenticated, service_role;

-- Private Storage bucket for original receipt images / PDFs
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
    'receipt-images',
    'receipt-images',
    false,
    10485760,
    array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'application/pdf']
)
on conflict (id) do update
set
    public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

-- Owner-scoped Storage RLS policies ({user_id}/...); upsert requires SELECT + INSERT + UPDATE
create policy "receipt_images_owner_select"
    on storage.objects
    for select
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
    );

create policy "receipt_images_owner_insert"
    on storage.objects
    for insert
    to authenticated
    with check (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
    );

create policy "receipt_images_owner_update"
    on storage.objects
    for update
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
    )
    with check (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
    );

create policy "receipt_images_owner_delete"
    on storage.objects
    for delete
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
    );

-- Student-council ledger, step 0: organizations, fiscal years, per-year roles and memberships, profiles.
-- Existing projects: run supabase/migrations/20261211_org_year_membership.sql once.
-- Tests (local scratch cluster only): supabase/tests/org_year_membership_test.sql
create table if not exists public.organizations (
    id bigint generated always as identity primary key,
    slug text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name text not null check (btrim(name) <> ''),
    fiscal_start_month smallint not null default 1 check (fiscal_start_month between 1 and 12),
    created_at timestamptz not null default now(),
    -- Days a pending approval may wait before the 총무 and 부학회장 can audit it instead
    overdue_days smallint not null default 3
        constraint organizations_overdue_days_check check (overdue_days between 1 and 14)
);

create table if not exists public.org_roles (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    name text not null check (btrim(name) <> ''),
    sort_order smallint not null default 0,
    can_confirm boolean not null default false,
    can_approve boolean not null default false,
    can_proxy_approve boolean not null default false,
    created_at timestamptz not null default now(),
    unique (org_id, name),
    unique (org_id, id)
);

create table if not exists public.fiscal_years (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    year integer not null,
    cabinet_name text not null default '',
    starts_on date not null,
    ends_on date not null,
    status text not null default 'pending' check (status in ('pending', 'open', 'closed')),
    closed_at timestamptz,
    created_at timestamptz not null default now(),
    check (ends_on > starts_on),
    check ((status = 'closed') = (closed_at is not null)),
    unique (org_id, year),
    unique (org_id, id)
);

-- At most one writable year per organization
create unique index if not exists fiscal_years_one_open_per_org
    on public.fiscal_years (org_id) where status = 'open';

-- One row per person x role; holding two roles in a year (concurrent office) is two rows
create table if not exists public.memberships (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    role_id bigint not null,
    user_id uuid not null references auth.users(id),
    status text not null default 'active' check (status in ('active', 'revoked')),
    appointed_via text not null check (appointed_via in ('operator', 'consent')),
    revoked_at timestamptz,
    revoked_reason text not null default '',
    created_at timestamptz not null default now(),
    -- Composite keys keep a year and a role from another organization out of the same row
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, role_id) references public.org_roles(org_id, id),
    check ((status = 'revoked') = (revoked_at is not null)),
    check (status <> 'revoked' or btrim(revoked_reason) <> '')
);

-- One active holder per role per year
create unique index if not exists memberships_one_active_per_role
    on public.memberships (fiscal_year_id, role_id) where status = 'active';
create index if not exists memberships_active_user
    on public.memberships (user_id, org_id, fiscal_year_id) where status = 'active';

create table if not exists public.profiles (
    user_id uuid primary key references auth.users(id) on delete cascade,
    full_name text not null check (btrim(full_name) <> ''),
    created_at timestamptz not null default now()
);

-- Private schema: not exposed by the Data API. Policies run as the caller, so the caller needs USAGE and
-- EXECUTE here. Existing projects: 20261212_ledger_approval.sql moves these helpers out of public.
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated, service_role;

-- Permission helpers (run as owner so policies on memberships do not recurse)
create or replace function private.is_org_member(p_org bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.memberships m
        where m.org_id = p_org
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- A year is readable by its own officers and by officers of any later year (past ledgers stay viewable);
-- officers never see a later year's ledger.
create or replace function private.can_read_year(p_year bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1
        from public.fiscal_years target
        join public.fiscal_years mine
            on mine.org_id = target.org_id
           and mine.year >= target.year
        join public.memberships m
            on m.fiscal_year_id = mine.id
        where target.id = p_year
          and m.user_id = (select auth.uid())
          and m.status = 'active'
    );
$$;

-- A name is readable when the caller can read a year that person served in (revoked officers included),
-- so names follow the same rule as the ledgers and a later year's officers stay hidden.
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
        );
$$;

revoke all on function private.is_org_member(bigint) from public, anon;
revoke all on function private.can_read_year(bigint) from public, anon;
revoke all on function private.shares_org_with(uuid) from public, anon;
grant execute on function private.is_org_member(bigint) to authenticated, service_role;
grant execute on function private.can_read_year(bigint) to authenticated, service_role;
grant execute on function private.shares_org_with(uuid) to authenticated, service_role;

-- Signed-in users only read; Supabase's default grants are narrowed explicitly
alter table public.organizations enable row level security;
alter table public.org_roles enable row level security;
alter table public.fiscal_years enable row level security;
alter table public.memberships enable row level security;
alter table public.profiles enable row level security;

revoke all on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    from authenticated;
grant select on public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles
    to authenticated;

drop policy if exists "members_read_organizations" on public.organizations;
create policy "members_read_organizations"
    on public.organizations
    for select
    to authenticated
    using ((select private.is_org_member(id)));

drop policy if exists "members_read_org_roles" on public.org_roles;
create policy "members_read_org_roles"
    on public.org_roles
    for select
    to authenticated
    using ((select private.is_org_member(org_id)));

drop policy if exists "readers_read_fiscal_years" on public.fiscal_years;
create policy "readers_read_fiscal_years"
    on public.fiscal_years
    for select
    to authenticated
    using ((select private.can_read_year(id)));

drop policy if exists "readers_read_memberships" on public.memberships;
create policy "readers_read_memberships"
    on public.memberships
    for select
    to authenticated
    using ((select private.can_read_year(fiscal_year_id)));

drop policy if exists "org_peers_read_profiles" on public.profiles;
create policy "org_peers_read_profiles"
    on public.profiles
    for select
    to authenticated
    using ((select private.shares_org_with(user_id)));

-- Student-council ledger, step 1-1: transactions with the approval flow, sign-offs, overdue warnings, audit log.
-- Existing projects: run supabase/migrations/20261212_ledger_approval.sql once.
-- Tests (local scratch cluster only): supabase/tests/ledger_approval_test.sql
create table if not exists public.categories (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    kind text not null check (kind in ('income', 'expense')),
    name text not null check (btrim(name) <> ''),
    sort_order smallint not null default 0,
    hidden boolean not null default false,
    created_at timestamptz not null default now(),
    student_fee boolean not null default false,  -- the one income category student payments link to (step 3)
    event_fee boolean not null default false,  -- the one income category event participants link to (step 5-1)
    student_refund boolean not null default false,  -- the one expense category student refunds link to (step 5-2)
    unique (org_id, kind, name),
    unique (org_id, id)
);

-- A correction to an approved row is a new row (replaces_id); approving it retires the original as
-- replaced (action record) or voided (action void). Only approved record rows count in the ledger.
create table if not exists public.transactions (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    kind text not null check (kind in ('income', 'expense', 'carryover')),
    category_id bigint,
    occurred_on date not null,
    amount bigint not null,
    summary text not null check (btrim(summary) <> ''),
    counterparty text not null default '',
    memo text not null default '',
    prior_year_correction boolean not null default false,
    replaces_id bigint references public.transactions(id),
    action text not null default 'record' check (action in ('record', 'void')),
    status text not null default 'draft'
        check (status in ('draft', 'confirming', 'approving', 'approved', 'rejected', 'cancelled', 'replaced', 'voided')),
    author_id uuid not null references auth.users(id),
    rejected_reason text not null default '',
    stage_entered_at timestamptz,
    submitted_at timestamptz,
    decided_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    event_id bigint,  -- optional event of the same year (foreign key added with events, step 1-2)
    -- Step 2 evidence: Storage path in receipt-images, file SHA-256, OCR fingerprint and total, 중복 의심
    evidence_path text not null default '',
    evidence_hash text not null default '',
    evidence_fingerprint text not null default '',
    evidence_total bigint,
    duplicate_suspect boolean not null default false,
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    foreign key (org_id, category_id) references public.categories(org_id, id),
    check ((kind = 'carryover') = (category_id is null)),
    -- The opening balance may be 0; every other row moves at least 1 won
    constraint transactions_amount_range
        check (amount between (case when kind = 'carryover' then 0 else 1 end) and 100000000),
    check (action = 'record' or replaces_id is not null),
    check (status <> 'rejected' or btrim(rejected_reason) <> '')
);

-- One open correction per row
create unique index if not exists transactions_one_open_revision
    on public.transactions (replaces_id) where status in ('draft', 'confirming', 'approving', 'rejected');
-- One opening balance per year; its corrections (replaces_id set) are not counted here
create unique index if not exists transactions_one_carryover_per_year
    on public.transactions (fiscal_year_id)
    where kind = 'carryover' and replaces_id is null and status not in ('cancelled', 'voided');
create index if not exists transactions_year_status on public.transactions (fiscal_year_id, status);

create table if not exists public.transaction_signoffs (
    id bigint generated always as identity primary key,
    transaction_id bigint not null references public.transactions(id),
    step text not null check (step in ('confirm', 'approve', 'audit', 'reject')),
    user_id uuid not null references auth.users(id),
    reason text not null default '',
    created_at timestamptz not null default now()
);
create index if not exists transaction_signoffs_tx on public.transaction_signoffs (transaction_id);

-- One warning per transaction for the 학회장 who let it pass the overdue limit
create table if not exists public.officer_warnings (
    id bigint generated always as identity primary key,
    membership_id bigint not null references public.memberships(id),
    transaction_id bigint not null unique references public.transactions(id),
    created_at timestamptz not null default now()
);

create table if not exists public.audit_log (
    id bigint generated always as identity primary key,
    table_name text not null,
    row_id bigint not null,
    op text not null check (op in ('INSERT', 'UPDATE', 'DELETE')),
    old_row jsonb,
    new_row jsonb,
    actor uuid,
    created_at timestamptz not null default now()
);
create index if not exists audit_log_row on public.audit_log (table_name, row_id);

-- Default categories; the operator calls this for every new organization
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

-- Audit trail and immutability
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

create or replace function private.forbid_change()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    raise exception '% 기록은 수정하거나 삭제할 수 없습니다', tg_table_name;
end;
$$;

drop trigger if exists transactions_audit on public.transactions;
create trigger transactions_audit after insert or update on public.transactions
    for each row execute function private.write_audit_log();
drop trigger if exists categories_audit on public.categories;
create trigger categories_audit after insert or update on public.categories
    for each row execute function private.write_audit_log();
-- Backfill after the audit trigger so existing organizations get insertion history too
select private.seed_default_categories(id) from public.organizations;

-- History tables are append-only and ledger rows are never deleted, for every role
drop trigger if exists transactions_no_delete on public.transactions;
create trigger transactions_no_delete before delete on public.transactions
    for each row execute function private.forbid_change();
drop trigger if exists transactions_no_truncate on public.transactions;
create trigger transactions_no_truncate before truncate on public.transactions
    for each statement execute function private.forbid_change();
drop trigger if exists audit_log_append_only on public.audit_log;
create trigger audit_log_append_only before update or delete on public.audit_log
    for each row execute function private.forbid_change();
drop trigger if exists audit_log_no_truncate on public.audit_log;
create trigger audit_log_no_truncate before truncate on public.audit_log
    for each statement execute function private.forbid_change();
drop trigger if exists signoffs_append_only on public.transaction_signoffs;
create trigger signoffs_append_only before update or delete on public.transaction_signoffs
    for each row execute function private.forbid_change();
drop trigger if exists signoffs_no_truncate on public.transaction_signoffs;
create trigger signoffs_no_truncate before truncate on public.transaction_signoffs
    for each statement execute function private.forbid_change();
drop trigger if exists warnings_append_only on public.officer_warnings;
create trigger warnings_append_only before update or delete on public.officer_warnings
    for each row execute function private.forbid_change();
drop trigger if exists warnings_no_truncate on public.officer_warnings;
create trigger warnings_no_truncate before truncate on public.officer_warnings
    for each statement execute function private.forbid_change();

-- Permission helpers for the approval flow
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
    );
$$;

-- Active holder of a seat in a year: confirm = 총무, approve = 학회장, proxy = 부학회장
create or replace function private.seat_holder(p_year bigint, p_seat text)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
    select m.user_id
    from public.memberships m
    join public.org_roles r on r.id = m.role_id
    where m.fiscal_year_id = p_year
      and m.status = 'active'
      and case p_seat when 'confirm' then r.can_confirm
                      when 'approve' then r.can_approve
                      when 'proxy' then r.can_proxy_approve end
    order by r.sort_order, m.id
    limit 1;
$$;

-- Flow rules shared by transactions and change requests
-- The confirm/approve step the caller may sign now on anything in the approval flow (transactions and change
-- requests), or null. With first_status and after_confirm, the only place the flow rules live.
-- Seats are resolved at call time, so a seat that empties mid-flow falls to the 부학회장.
create or replace function private.flow_step(p_year bigint, p_status text, p_author uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_proxy uuid := private.seat_holder(p_year, 'proxy');
    v_confirmer uuid := coalesce(private.seat_holder(p_year, 'confirm'), v_proxy);
    v_approver uuid := coalesce(private.seat_holder(p_year, 'approve'), v_proxy);
begin
    if v_uid is null or not private.can_write_year(p_year) then
        return null;
    end if;
    if p_status = 'confirming' then
        if v_confirmer is not null and v_confirmer <> p_author then
            return case when v_uid = v_confirmer then 'confirm' end;
        end if;
        -- Every step fell to the author: any other officer of the year checks it
        return case when v_uid <> p_author then 'confirm' end;
    end if;
    if p_status <> 'approving' then
        return null;
    end if;
    -- The approval seat emptied or fell to the author after submission: finish it like a confirm instead
    if v_approver is null or v_approver = p_author then
        if v_confirmer is not null and v_confirmer <> p_author then
            return case when v_uid = v_confirmer then 'confirm' end;
        end if;
        return case when v_uid <> p_author then 'confirm' end;
    end if;
    if v_uid = v_approver and v_uid <> p_author then
        return 'approve';
    end if;
    return null;
end;
$$;

-- The status a submission starts in: skips the steps the author holds; someone else must always check it
create or replace function private.first_status(p_year bigint, p_author uuid)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_confirmer uuid := coalesce(private.seat_holder(p_year, 'confirm'), private.seat_holder(p_year, 'proxy'));
    v_approver uuid := coalesce(private.seat_holder(p_year, 'approve'), private.seat_holder(p_year, 'proxy'));
begin
    if v_confirmer is not null and v_confirmer <> p_author then
        return 'confirming';
    elsif v_approver is not null and v_approver <> p_author then
        return 'approving';
    elsif exists (
        select 1 from public.memberships m
        where m.fiscal_year_id = p_year and m.status = 'active' and m.user_id <> p_author
    ) then
        return 'confirming';  -- the author holds every step: another officer checks it
    end if;
    raise exception '작성자 외에 확인할 임원이 없습니다';
end;
$$;

-- After a confirm: on to the approver, unless that seat is empty, the author's, or the confirmer's own
create or replace function private.after_confirm(p_year bigint, p_author uuid, p_signer uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select case when a.approver is not null and a.approver <> p_author and a.approver <> p_signer
                then 'approving' else 'approved' end
    from (select coalesce(private.seat_holder(p_year, 'approve'), private.seat_holder(p_year, 'proxy')) as approver) a;
$$;

-- The step the caller may sign now on a transaction: flow_step, or the overdue audit (transactions only).
create or replace function private.caller_step(p_tx public.transactions)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_step text := private.flow_step(p_tx.fiscal_year_id, p_tx.status, p_tx.author_id);
    v_confirm uuid := private.seat_holder(p_tx.fiscal_year_id, 'confirm');
    v_approve uuid := private.seat_holder(p_tx.fiscal_year_id, 'approve');
    v_proxy uuid := private.seat_holder(p_tx.fiscal_year_id, 'proxy');
    v_days smallint;
begin
    if v_step is not null or p_tx.status <> 'approving' or v_uid is null
       or not private.can_write_year(p_tx.fiscal_year_id) then
        return v_step;
    end if;
    -- Overdue: with a 학회장 in the seat, the 총무 and 부학회장 (three different people) audit instead.
    -- shortcut: the user may change this rule; it lives only here and in sign_transaction (transactions only).
    -- The author may be one of the two auditors on purpose: excluding them deadlocks a three-officer council.
    select o.overdue_days into v_days from public.organizations o where o.id = p_tx.org_id;
    if v_approve is not null and v_confirm is not null and v_proxy is not null
       and v_approve <> v_confirm and v_approve <> v_proxy and v_confirm <> v_proxy
       and v_approve <> p_tx.author_id and v_uid in (v_confirm, v_proxy)
       and now() - p_tx.stage_entered_at >= v_days * interval '1 day'
       and not exists (
           select 1 from public.transaction_signoffs s
           where s.transaction_id = p_tx.id and s.step = 'audit' and s.user_id = v_uid
             and s.created_at >= p_tx.stage_entered_at
       ) then
        return 'audit';
    end if;
    return null;
end;
$$;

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
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    return v_tx;
end;
$$;

-- Who may correct an approved row: its author while still an active officer of that year, else any officer
create or replace function private.can_revise(p_tx public.transactions)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select p_tx.status = 'approved' and p_tx.action = 'record'
       and private.can_write_year(p_tx.fiscal_year_id)
       and (p_tx.author_id = (select auth.uid())
            or not exists (
                select 1 from public.memberships m
                where m.fiscal_year_id = p_tx.fiscal_year_id and m.user_id = p_tx.author_id
                  and m.status = 'active'
            ));
$$;

-- An unsubmitted or rejected correction whose author has left that year: a successor may clear it
create or replace function private.is_abandoned(p_tx public.transactions)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select p_tx.status in ('draft', 'rejected') and p_tx.author_id <> (select auth.uid())
       and not exists (
           select 1 from public.memberships m
           where m.fiscal_year_id = p_tx.fiscal_year_id and m.user_id = p_tx.author_id and m.status = 'active'
       );
$$;

-- Whether an open correction blocks a new one (sees hidden drafts, returns only a boolean)
create or replace function private.has_open_revision(p_id bigint)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (
        select 1 from public.transactions r
        where r.replaces_id = p_id and r.status in ('draft', 'confirming', 'approving', 'rejected')
          and not private.is_abandoned(r)
    );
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
        raise exception '승인된 거래의 작성자(또는 작성자가 물러난 경우 그 연도 임원)만 수정·취소를 요청할 수 있습니다';
    end if;
    update public.transactions r
    set status = 'cancelled', decided_at = now(), updated_at = now()
    where r.replaces_id = p_id and private.is_abandoned(r);
    return v_orig;
end;
$$;

-- Public RPCs (the browser calls these)

-- save_draft gained p_event_id in step 1-2 (last, with a default)
drop function if exists public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean);

-- Create (p_id null) or edit an own draft or rejected row. p_replaces_id starts a correction of an approved row.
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

-- Send an own draft (or a fixed rejected row) into the flow; skipped steps follow private.first_status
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

-- Earlier one-argument versions would skip the stale-screen check below
drop function if exists public.sign_transaction(bigint);
drop function if exists public.reject_transaction(bigint, text);

-- What signing step p_step of p_tx by the caller would leave the row as: 'approved' when it is the final signature.
-- sign_transaction acts on it and allowed_actions hides a final signature that 중복 의심 would refuse.
create or replace function private.sign_outcome(p_tx public.transactions, p_step text)
returns text
language sql
stable
security definer
set search_path = ''
as $$
    select case p_step
        when 'confirm' then private.after_confirm(p_tx.fiscal_year_id, p_tx.author_id, (select auth.uid()))
        when 'approve' then 'approved'
        -- the second of the 총무's and 부학회장's audits approves (this caller's audit counted as done)
        when 'audit' then case when (
            select count(distinct a.user_id) from (
                select s.user_id from public.transaction_signoffs s
                where s.transaction_id = p_tx.id and s.step = 'audit' and s.created_at >= p_tx.stage_entered_at
                union
                select (select auth.uid())
            ) a
            where a.user_id in (private.seat_holder(p_tx.fiscal_year_id, 'confirm'),
                                private.seat_holder(p_tx.fiscal_year_id, 'proxy'))
        ) = 2 then 'approved' else 'approving' end
    end
$$;

-- Sign the step the caller holds (confirm, approve or overdue audit) and move the row on.
-- p_expected_updated_at is the row version the screen showed: a row edited or resubmitted since then is refused.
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

-- Send a row back to its author with a reason; whoever may sign it now may reject it
create or replace function public.reject_transaction(p_id bigint, p_reason text, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
begin
    if v_tx.updated_at is distinct from p_expected_updated_at then
        raise exception '거래 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if btrim(coalesce(p_reason, ''), E' \t\r\n') = '' then
        raise exception '반려 사유를 적어 주세요';
    end if;
    if private.caller_step(v_tx) is null then
        raise exception '지금 이 거래를 반려할 차례가 아닙니다';
    end if;
    insert into public.transaction_signoffs (transaction_id, step, user_id, reason)
    values (p_id, 'reject', auth.uid(), p_reason);
    update public.transactions
    set status = 'rejected', rejected_reason = p_reason, decided_at = now(), updated_at = now()
    where id = p_id;
end;
$$;

-- The author withdraws a row that is not approved yet (drafts are never deleted, only cancelled)
create or replace function public.cancel_transaction(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
begin
    if v_tx.author_id <> auth.uid() or v_tx.status not in ('draft', 'confirming', 'approving', 'rejected') then
        raise exception '작성자가 승인 전에만 취소할 수 있습니다';
    end if;
    update public.transactions set status = 'cancelled', decided_at = now(), updated_at = now() where id = p_id;
end;
$$;

-- Ask to remove an approved row: a void correction that goes through the same flow at once
create or replace function public.request_void(p_original bigint, p_reason text)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_orig public.transactions;
    v_id bigint;
begin
    if btrim(coalesce(p_reason, ''), E' \t\r\n') = '' then
        raise exception '취소 사유를 적어 주세요';
    end if;
    v_orig := private.lock_original(p_original);
    -- The opening balance always exists: correct its amount (0 is allowed) instead of removing it
    if v_orig.kind = 'carryover' then
        raise exception '이월금은 취소할 수 없습니다. 금액을 수정하세요';
    end if;
    insert into public.transactions (
        org_id, fiscal_year_id, kind, category_id, occurred_on, amount, summary, counterparty, memo,
        prior_year_correction, replaces_id, action, author_id, event_id)
    values (
        v_orig.org_id, v_orig.fiscal_year_id, v_orig.kind, v_orig.category_id, v_orig.occurred_on, v_orig.amount,
        v_orig.summary, v_orig.counterparty, p_reason, v_orig.prior_year_correction, v_orig.id, 'void', auth.uid(),
        v_orig.event_id)
    returning id into v_id;
    perform public.submit_transaction(v_id);
    return v_id;
end;
$$;

-- What the caller may do with a row now, for the screen's buttons (the RPCs check again)
create or replace function public.allowed_actions(p_id bigint)
returns text[]
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
    v_tx public.transactions;
    v_uid uuid := auth.uid();
    v_step text;
    v_actions text[] := '{}';
begin
    select * into v_tx from public.transactions where id = p_id;  -- RLS: only rows the caller can read
    if not found or not private.can_write_year(v_tx.fiscal_year_id) then
        return v_actions;
    end if;
    if v_tx.author_id = v_uid and v_tx.status in ('draft', 'rejected') then
        if v_tx.action = 'record' then
            v_actions := v_actions || array['edit'];
        end if;
        -- Same condition as submit_transaction: someone other than the author must be able to check it
        if exists (
            select 1 from public.memberships m
            where m.fiscal_year_id = v_tx.fiscal_year_id and m.status = 'active' and m.user_id <> v_tx.author_id
        ) then
            v_actions := v_actions || array['submit'];
        end if;
    end if;
    if v_tx.author_id = v_uid and v_tx.status in ('draft', 'confirming', 'approving', 'rejected') then
        v_actions := v_actions || array['cancel'];
    end if;
    v_step := private.caller_step(v_tx);
    if v_step is not null then
        -- a signature that would approve a row still marked 중복 의심 is refused: offer only the reject
        if v_tx.duplicate_suspect and private.sign_outcome(v_tx, v_step) = 'approved' then
            v_actions := v_actions || array['reject'];
        else
            v_actions := v_actions || array[v_step, 'reject'];
        end if;
    end if;
    if private.can_revise(v_tx) and not private.has_open_revision(v_tx.id) then
        v_actions := v_actions || case when v_tx.kind = 'carryover' then array['revise'] else array['revise', 'void'] end;
    end if;
    return v_actions;
end;
$$;

-- Rows in a year waiting for the caller's signature
create or replace function public.my_inbox(p_fiscal_year_id bigint)
returns setof public.transactions
language sql
stable
security invoker
set search_path = ''
as $$
    select t.*
    from public.transactions t
    where t.fiscal_year_id = p_fiscal_year_id
      and t.status in ('confirming', 'approving')
      and private.caller_step(t) is not null
    order by t.stage_entered_at;
$$;

-- What the ledger balance sums: approved record rows only (void corrections and retired originals excluded)
create or replace view public.ledger_entries
with (security_invoker = true)
as
select * from public.transactions where status = 'approved' and action = 'record';

-- Execute rights: private helpers for signed-in callers (policies and RPCs need them), never anon
revoke all on function private.is_org_member(bigint) from public, anon;
revoke all on function private.can_read_year(bigint) from public, anon;
revoke all on function private.shares_org_with(uuid) from public, anon;
revoke all on function private.can_write_year(bigint) from public, anon;
revoke all on function private.seat_holder(bigint, text) from public, anon, authenticated;
revoke all on function private.caller_step(public.transactions) from public, anon;
revoke all on function private.lock_transaction(bigint) from public, anon, authenticated;
revoke all on function private.lock_original(bigint) from public, anon, authenticated;
revoke all on function private.is_abandoned(public.transactions) from public, anon, authenticated;
revoke all on function private.has_open_revision(bigint) from public, anon;
revoke all on function private.can_revise(public.transactions) from public, anon;
revoke all on function private.seed_default_categories(bigint) from public, anon, authenticated;
revoke all on function private.write_audit_log() from public, anon, authenticated;
revoke all on function private.forbid_change() from public, anon, authenticated;
grant execute on function private.is_org_member(bigint) to authenticated, service_role;
grant execute on function private.can_read_year(bigint) to authenticated, service_role;
grant execute on function private.shares_org_with(uuid) to authenticated, service_role;
grant execute on function private.can_write_year(bigint) to authenticated, service_role;
grant execute on function private.seat_holder(bigint, text) to service_role;
grant execute on function private.caller_step(public.transactions) to authenticated, service_role;
grant execute on function private.can_revise(public.transactions) to authenticated, service_role;
grant execute on function private.has_open_revision(bigint) to authenticated, service_role;
grant execute on function private.seed_default_categories(bigint) to service_role;

revoke all on function public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean, bigint)
    from public, anon;
revoke all on function public.submit_transaction(bigint) from public, anon;
revoke all on function public.sign_transaction(bigint, timestamptz) from public, anon;
revoke all on function public.reject_transaction(bigint, text, timestamptz) from public, anon;
revoke all on function public.cancel_transaction(bigint) from public, anon;
revoke all on function public.request_void(bigint, text) from public, anon;
revoke all on function public.allowed_actions(bigint) from public, anon;
revoke all on function public.my_inbox(bigint) from public, anon;
grant execute on function public.save_draft(bigint, bigint, bigint, text, bigint, date, bigint, text, text, text, boolean, bigint)
    to authenticated;
grant execute on function public.submit_transaction(bigint) to authenticated;
grant execute on function public.sign_transaction(bigint, timestamptz) to authenticated;
grant execute on function public.reject_transaction(bigint, text, timestamptz) to authenticated;
grant execute on function public.cancel_transaction(bigint) to authenticated;
grant execute on function public.request_void(bigint, text) to authenticated;
grant execute on function public.allowed_actions(bigint) to authenticated;
grant execute on function public.my_inbox(bigint) to authenticated;

-- Tables: signed-in users only read; writes happen inside the RPCs above
alter table public.categories enable row level security;
alter table public.transactions enable row level security;
alter table public.transaction_signoffs enable row level security;
alter table public.officer_warnings enable row level security;
alter table public.audit_log enable row level security;

revoke all on public.categories, public.transactions, public.transaction_signoffs, public.officer_warnings,
    public.audit_log, public.ledger_entries
    from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.categories, public.transactions, public.transaction_signoffs, public.officer_warnings,
    public.audit_log, public.ledger_entries
    from authenticated;
grant select on public.categories, public.transactions, public.transaction_signoffs, public.officer_warnings,
    public.audit_log, public.ledger_entries
    to authenticated;

drop policy if exists "members_read_categories" on public.categories;
create policy "members_read_categories"
    on public.categories for select to authenticated
    using ((select private.is_org_member(org_id)));

-- Rows never submitted (drafts, and drafts cancelled before submitting) stay private to their author
drop policy if exists "readers_read_transactions" on public.transactions;
create policy "readers_read_transactions"
    on public.transactions for select to authenticated
    using ((select private.can_read_year(fiscal_year_id))
           and (submitted_at is not null or author_id = (select auth.uid())));

-- Sign-offs, warnings and history follow the visibility of the row they describe
drop policy if exists "readers_read_signoffs" on public.transaction_signoffs;
create policy "readers_read_signoffs"
    on public.transaction_signoffs for select to authenticated
    using (exists (select 1 from public.transactions t where t.id = transaction_id));
drop policy if exists "readers_read_warnings" on public.officer_warnings;
create policy "readers_read_warnings"
    on public.officer_warnings for select to authenticated
    using (exists (select 1 from public.transactions t where t.id = transaction_id));
drop policy if exists "readers_read_audit_log" on public.audit_log;
create policy "readers_read_audit_log"
    on public.audit_log for select to authenticated
    using (case table_name
               when 'transactions' then exists (select 1 from public.transactions t where t.id = row_id)
               when 'categories' then exists (select 1 from public.categories c where c.id = row_id)
               else false
           end);

-- Student-council ledger, step 1-2: events per year and change requests (categories, events, settings)
-- that go through the same approval flow. Existing projects: run supabase/migrations/20261213_change_requests.sql once.
-- Tests (local scratch cluster only): supabase/tests/change_requests_test.sql

-- Events: per fiscal year, name only (2026 MT and 2027 MT are separate rows). Changed only by change requests.
create table if not exists public.events (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    name text not null check (btrim(name) <> ''),
    hidden boolean not null default false,
    created_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    unique (fiscal_year_id, name),
    unique (fiscal_year_id, id)
);
drop trigger if exists events_audit on public.events;
create trigger events_audit after insert or update on public.events
    for each row execute function private.write_audit_log();

-- A transaction may name one event of its own year
do $$
begin
    if not exists (select 1 from pg_constraint
                   where conname = 'transactions_event_same_year' and conrelid = 'public.transactions'::regclass) then
        alter table public.transactions add constraint transactions_event_same_year
            foreign key (fiscal_year_id, event_id) references public.events(fiscal_year_id, id);
    end if;
end $$;

-- Change requests: submitted when made (no drafts); a rejected request ends (make a new one)
create table if not exists public.change_requests (
    id bigint generated always as identity primary key,
    org_id bigint not null,
    fiscal_year_id bigint not null,
    kind text not null check (kind in ('category_add', 'category_hide', 'category_show', 'event_add', 'event_hide',
                                       'event_show', 'org_name', 'overdue_days', 'cabinet_name', 'cohort_fee',
                                       'student_cohort', 'legacy_payments',
                                         'event_fee', 'student_entry_type', 'fee_policy')),
    payload jsonb not null default '{}',
    status text not null check (status in ('confirming', 'approving', 'approved', 'rejected', 'cancelled')),
    author_id uuid not null references auth.users(id),
    rejected_reason text not null default '',
    stage_entered_at timestamptz not null default now(),
    decided_at timestamptz,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    foreign key (org_id, fiscal_year_id) references public.fiscal_years(org_id, id),
    check (status <> 'rejected' or btrim(rejected_reason) <> '')
);
create index if not exists change_requests_year_status on public.change_requests (fiscal_year_id, status);

create table if not exists public.request_signoffs (
    id bigint generated always as identity primary key,
    request_id bigint not null references public.change_requests(id),
    step text not null check (step in ('confirm', 'approve', 'reject')),
    user_id uuid not null references auth.users(id),
    reason text not null default '',
    created_at timestamptz not null default now()
);
create index if not exists request_signoffs_request on public.request_signoffs (request_id);

-- Requests are never deleted and their sign-offs are append-only, for every role
drop trigger if exists change_requests_no_delete on public.change_requests;
create trigger change_requests_no_delete before delete on public.change_requests
    for each row execute function private.forbid_change();
drop trigger if exists change_requests_no_truncate on public.change_requests;
create trigger change_requests_no_truncate before truncate on public.change_requests
    for each statement execute function private.forbid_change();
drop trigger if exists request_signoffs_append_only on public.request_signoffs;
create trigger request_signoffs_append_only before update or delete on public.request_signoffs
    for each row execute function private.forbid_change();
drop trigger if exists request_signoffs_no_truncate on public.request_signoffs;
create trigger request_signoffs_no_truncate before truncate on public.request_signoffs
    for each statement execute function private.forbid_change();


-- What a change request asks for must still make sense: checked when it is made and again when approved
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

-- Carries out an approved request (checked again first: another request may have changed things meanwhile)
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

-- Sign the step the caller holds; the final approval applies the change.
-- p_expected_updated_at is the row version the screen showed: a request changed since then is refused.
create or replace function public.sign_request(p_id bigint, p_expected_updated_at timestamptz)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_req public.change_requests := private.lock_request(p_id);
    v_step text;
    v_status text;
begin
    if v_req.updated_at is distinct from p_expected_updated_at then
        raise exception '변경 요청이 바뀌었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    v_step := private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id);
    if v_step is null then
        raise exception '지금 이 요청에 서명할 차례가 아닙니다';
    end if;
    insert into public.request_signoffs (request_id, step, user_id) values (p_id, v_step, v_uid);
    v_status := case when v_step = 'confirm'
                     then private.after_confirm(v_req.fiscal_year_id, v_req.author_id, v_uid)
                     else 'approved' end;
    if v_status = 'approved' then
        perform private.apply_request(v_req);
        update public.change_requests
        set status = 'approved', decided_at = now(), updated_at = now()
        where id = p_id;
    else
        update public.change_requests
        set status = v_status, stage_entered_at = now(), updated_at = now()
        where id = p_id;
    end if;
    return v_status;
end;
$$;

-- Turn a request down with a reason; whoever may sign it now may reject it. A rejected request ends here.
create or replace function public.reject_request(p_id bigint, p_reason text, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_req public.change_requests := private.lock_request(p_id);
begin
    if v_req.updated_at is distinct from p_expected_updated_at then
        raise exception '변경 요청이 바뀌었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if btrim(coalesce(p_reason, ''), E' \t\r\n') = '' then
        raise exception '반려 사유를 적어 주세요';
    end if;
    if private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id) is null then
        raise exception '지금 이 요청을 반려할 차례가 아닙니다';
    end if;
    insert into public.request_signoffs (request_id, step, user_id, reason) values (p_id, 'reject', auth.uid(), p_reason);
    update public.change_requests
    set status = 'rejected', rejected_reason = p_reason, decided_at = now(), updated_at = now()
    where id = p_id;
end;
$$;

-- The author withdraws a request that is not decided yet
create or replace function public.cancel_request(p_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_req public.change_requests := private.lock_request(p_id);
begin
    if v_req.author_id <> auth.uid() or v_req.status not in ('confirming', 'approving') then
        raise exception '작성자가 결정 전에만 취소할 수 있습니다';
    end if;
    update public.change_requests set status = 'cancelled', decided_at = now(), updated_at = now() where id = p_id;
end;
$$;

-- What the caller may do with a request now, for the screen's buttons (the RPCs check again)
create or replace function public.request_actions(p_id bigint)
returns text[]
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
    v_req public.change_requests;
    v_step text;
    v_actions text[] := '{}';
begin
    select * into v_req from public.change_requests where id = p_id;  -- RLS: only requests the caller can read
    if not found or not private.can_write_year(v_req.fiscal_year_id) then
        return v_actions;
    end if;
    v_step := private.flow_step(v_req.fiscal_year_id, v_req.status, v_req.author_id);
    if v_step is not null then
        v_actions := v_actions || array[v_step, 'reject'];
    end if;
    if v_req.author_id = auth.uid() and v_req.status in ('confirming', 'approving') then
        v_actions := v_actions || array['cancel'];
    end if;
    return v_actions;
end;
$$;

-- Requests in a year waiting for the caller's signature
create or replace function public.my_request_inbox(p_fiscal_year_id bigint)
returns setof public.change_requests
language sql
stable
security invoker
set search_path = ''
as $$
    select r.*
    from public.change_requests r
    where r.fiscal_year_id = p_fiscal_year_id
      and r.status in ('confirming', 'approving')
      and private.flow_step(r.fiscal_year_id, r.status, r.author_id) is not null
    order by r.stage_entered_at;
$$;

-- Execute rights: flow_step is called by invoker functions (screens), the rest only inside definer RPCs
revoke all on function private.flow_step(bigint, text, uuid) from public, anon;
revoke all on function private.first_status(bigint, uuid) from public, anon, authenticated;
revoke all on function private.after_confirm(bigint, uuid, uuid) from public, anon, authenticated;
revoke all on function private.check_request(public.change_requests) from public, anon, authenticated;
revoke all on function private.apply_request(public.change_requests) from public, anon, authenticated;
revoke all on function private.lock_request(bigint) from public, anon, authenticated;
grant execute on function private.flow_step(bigint, text, uuid) to authenticated, service_role;
grant execute on function private.first_status(bigint, uuid) to service_role;
grant execute on function private.after_confirm(bigint, uuid, uuid) to service_role;

revoke all on function public.request_change(bigint, text, jsonb) from public, anon;
revoke all on function public.sign_request(bigint, timestamptz) from public, anon;
revoke all on function public.reject_request(bigint, text, timestamptz) from public, anon;
revoke all on function public.cancel_request(bigint) from public, anon;
revoke all on function public.request_actions(bigint) from public, anon;
revoke all on function public.my_request_inbox(bigint) from public, anon;
grant execute on function public.request_change(bigint, text, jsonb) to authenticated;
grant execute on function public.sign_request(bigint, timestamptz) to authenticated;
grant execute on function public.reject_request(bigint, text, timestamptz) to authenticated;
grant execute on function public.cancel_request(bigint) to authenticated;
grant execute on function public.request_actions(bigint) to authenticated;
grant execute on function public.my_request_inbox(bigint) to authenticated;

-- Tables: signed-in users only read; writes happen inside the RPCs above
alter table public.events enable row level security;
alter table public.change_requests enable row level security;
alter table public.request_signoffs enable row level security;

revoke all on public.events, public.change_requests, public.request_signoffs, public.ledger_entries from anon;
revoke insert, update, delete, truncate, references, trigger
    on public.events, public.change_requests, public.request_signoffs, public.ledger_entries
    from authenticated;
grant select on public.events, public.change_requests, public.request_signoffs, public.ledger_entries
    to authenticated;

drop policy if exists "readers_read_events" on public.events;
create policy "readers_read_events"
    on public.events for select to authenticated
    using ((select private.can_read_year(fiscal_year_id)));
drop policy if exists "readers_read_change_requests" on public.change_requests;
create policy "readers_read_change_requests"
    on public.change_requests for select to authenticated
    using ((select private.can_read_year(fiscal_year_id)));
drop policy if exists "readers_read_request_signoffs" on public.request_signoffs;
create policy "readers_read_request_signoffs"
    on public.request_signoffs for select to authenticated
    using (exists (select 1 from public.change_requests r where r.id = request_id));
drop policy if exists "readers_read_audit_log" on public.audit_log;
create policy "readers_read_audit_log"
    on public.audit_log for select to authenticated
    using (case table_name
               when 'transactions' then exists (select 1 from public.transactions t where t.id = row_id)
               when 'categories' then exists (select 1 from public.categories c where c.id = row_id)
               when 'events' then exists (select 1 from public.events e where e.id = row_id)
               else false
           end);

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
        raise exception '이 연도 장부에 기록할 권한이 없습니다';
    end if;
    if p_kind is null or p_kind not in ('income', 'expense') then
        raise exception '알 수 없는 항목 종류입니다';
    end if;
    -- Lock in id order so two concurrent reorders queue instead of deadlocking.
    select coalesce(array_agg(c.id order by c.id), '{}') into v_all
    from (select id from public.categories where org_id = v_org and kind = p_kind order by id for update) c;
    -- Same ids as a set: a gap, a repeat, a null or another org's id makes the sorted arrays differ.
    if (select coalesce(array_agg(x order by x), '{}') from unnest(p_ids) x) is distinct from v_all then
        raise exception '항목 목록이 바뀌었습니다. 화면을 새로고침해 주세요';
    end if;
    update public.categories c set sort_order = o.ord::smallint
    from unnest(p_ids) with ordinality o(id, ord)
    where c.id = o.id and c.sort_order is distinct from o.ord::smallint;
end;
$$;

revoke all on function public.reorder_categories(bigint, text, bigint[]) from public, anon;
grant execute on function public.reorder_categories(bigint, text, bigint[]) to authenticated;

-- Step 2: one evidence file per transaction (20261215_evidence.sql, 20261215_evidence_storage.sql)
-- Storage policies look rows up by path; duplicate checks by file hash and OCR fingerprint within an organization
create index if not exists transactions_evidence_path on public.transactions (evidence_path) where evidence_path <> '';
create index if not exists transactions_evidence_hash on public.transactions (org_id, evidence_hash) where evidence_hash <> '';
create index if not exists transactions_evidence_fingerprint
    on public.transactions (org_id, evidence_fingerprint) where evidence_fingerprint <> '';

-- For Storage RLS (evaluated as the signed-in caller): may I see this file as the evidence of a row I can read?
-- Unsubmitted rows stay the author's, as in the transactions policy.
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
    )
$$;

-- For Storage RLS: an attached file may not be overwritten or deleted, not even by its owner.
create or replace function private.is_attached_evidence(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
    select exists (select 1 from public.transactions t where t.evidence_path <> '' and t.evidence_path = p_name)
$$;

-- Attach (or with p_path '' remove) the evidence of the caller's own draft or rejected row. Returns 중복 의심.
-- p_path must be in the caller's folder, or be the evidence of the row this one replaces (a correction keeps it;
-- its hash, fingerprint and total are then copied from that row, whatever the screen sent).
-- p_hash / p_fingerprint / p_total come from the screen (file SHA-256, OCR fingerprint and total): they only
-- drive the duplicate warning and the amount-mismatch notice, never the ledger itself.
create or replace function public.attach_evidence(
    p_id bigint, p_path text, p_hash text, p_fingerprint text, p_total bigint, p_allow_duplicate boolean default false)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid uuid := auth.uid();
    v_tx public.transactions := private.lock_transaction(p_id);
    v_orig public.transactions;
    v_path text := coalesce(p_path, '');
    v_hash text := coalesce(p_hash, '');
    v_fp text := coalesce(p_fingerprint, '');
    v_total bigint := p_total;
    v_dup boolean;
begin
    if v_tx.author_id is distinct from v_uid or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 제출 전(임시저장·반려) 거래에만 증빙을 붙일 수 있습니다';
    end if;
    if v_tx.kind = 'carryover' then
        raise exception '이월금에는 증빙을 붙이지 않습니다';
    end if;
    if v_path = '' then
        update public.transactions
        set evidence_path = '', evidence_hash = '', evidence_fingerprint = '', evidence_total = null,
            duplicate_suspect = false, updated_at = now()
        where id = p_id;
        return false;
    end if;
    -- A refund's papers (bank copy, 학적 documents) are student data: only the extra evidences carry them, which the roster
    -- readers alone can open. This file would be readable by every officer of the year (can_read_evidence)
    if exists (select 1 from public.categories c where c.id = v_tx.category_id and c.student_refund) then
        raise exception '학생 환불 서류는 추가 증빙으로만 붙일 수 있습니다';
    end if;
    select * into v_orig from public.transactions where id = v_tx.replaces_id;
    if found and v_orig.evidence_path <> '' and v_path = v_orig.evidence_path then
        v_hash := v_orig.evidence_hash;
        v_fp := v_orig.evidence_fingerprint;
        v_total := v_orig.evidence_total;
    elsif v_path not like v_uid::text || '/evidence/_%' or position('..' in v_path) > 0 then
        -- the owner's evidence folder only (Storage checks foldername(name)[1] = uid): never a personal receipt image
        raise exception '내가 올린 증빙 파일만 붙일 수 있습니다';
    end if;
    -- One attach per organization at a time: two rows taking the same file at once must not both miss each other
    perform pg_advisory_xact_lock(hashtext('campusflow.attach_evidence'), v_tx.org_id::int);
    v_dup := exists (
        select 1 from public.transactions t
        where t.org_id = v_tx.org_id and t.id <> p_id and t.id is distinct from v_tx.replaces_id
          and t.status not in ('cancelled', 'replaced', 'voided')
          -- the literal <> '' conditions let the partial indexes serve these lookups
          and ((t.evidence_path <> '' and t.evidence_path = v_path)
               or (v_hash <> '' and t.evidence_hash <> '' and t.evidence_hash = v_hash)
               or (v_fp <> '' and t.evidence_fingerprint <> '' and t.evidence_fingerprint = v_fp))
    );
    if v_dup and not coalesce(p_allow_duplicate, false) then
        -- no row number: the other row may be someone's private draft
        raise exception '이미 장부에 같은 증빙이 있습니다';
    end if;
    update public.transactions
    set evidence_path = v_path, evidence_hash = v_hash, evidence_fingerprint = v_fp, evidence_total = v_total,
        duplicate_suspect = v_dup, updated_at = now()
    where id = p_id;
    return v_dup;
end;
$$;

-- The author confirms "중복이 아님을 확인합니다" (the audit log keeps who and when); then it can be approved.
create or replace function public.clear_duplicate(p_id bigint, p_expected_updated_at timestamptz)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_tx public.transactions := private.lock_transaction(p_id);
begin
    if v_tx.updated_at is distinct from p_expected_updated_at then
        raise exception '거래 내용이 변경되었습니다. 화면을 새로고침한 뒤 다시 확인해 주세요';
    end if;
    if v_tx.author_id is distinct from auth.uid()
       or v_tx.status not in ('draft', 'confirming', 'approving', 'rejected') then
        raise exception '중복 의심은 작성자가 승인 전에만 해제할 수 있습니다';
    end if;
    if not v_tx.duplicate_suspect then
        return;
    end if;
    update public.transactions set duplicate_suspect = false, updated_at = now() where id = p_id;
end;
$$;

revoke all on function private.can_read_evidence(text) from public, anon;
revoke all on function private.is_attached_evidence(text) from public, anon;
revoke all on function private.sign_outcome(public.transactions, text) from public, anon;
revoke all on function public.attach_evidence(bigint, text, text, text, bigint, boolean) from public, anon;
revoke all on function public.clear_duplicate(bigint, timestamptz) from public, anon;
grant execute on function private.can_read_evidence(text) to authenticated, service_role;
grant execute on function private.is_attached_evidence(text) to authenticated, service_role;
-- allowed_actions runs as the caller, like caller_step
grant execute on function private.sign_outcome(public.transactions, text) to authenticated, service_role;
grant execute on function public.attach_evidence(bigint, text, text, text, bigint, boolean) to authenticated;
grant execute on function public.clear_duplicate(bigint, timestamptz) to authenticated;


-- Student-council ledger, step 3: student roster and student fees. Existing projects: run
-- supabase/migrations/20261216_students_fees.sql once. Tests (local scratch cluster only): supabase/tests/students_fees_test.sql
create unique index if not exists categories_one_student_fee on public.categories (org_id) where student_fee;

-- 학적 상태: enrolled 재학, leave 휴학, graduated 졸업, withdrawn 제적·자퇴, unknown 상태 확인 필요
-- (was on the roster, missing from the latest one). Only the current value is kept; the audit log has the history.
create table if not exists public.students (
    id bigint generated always as identity primary key,
    org_id bigint not null references public.organizations(id),
    student_no text not null check (student_no ~ '^[0-9]{4,15}$'),
    name text not null check (btrim(name) <> '' and char_length(name) <= 50),
    status text not null check (status in ('enrolled', 'leave', 'graduated', 'withdrawn', 'transferred_out', 'unknown')),
    cohort smallint not null check (cohort between 2000 and 2100),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    entry_type text not null default 'regular' check (entry_type in ('regular', 'transfer')),  -- 일반 입학 / 편입 (step 5-2)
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
    if coalesce(p_status, '') not in ('enrolled', 'leave', 'graduated', 'withdrawn', 'transferred_out', 'unknown') then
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

-- Step 4-1: bank statement rows and their pairing with ledger transactions. Existing projects: run
-- supabase/migrations/20261217_bank_rows.sql once. Tests (local scratch cluster only): supabase/tests/bank_rows_test.sql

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
    select * into r from public.bank_rows where id = p_row;
    if not found or not private.can_read_roster(r.org_id) then
        raise exception '은행 내역을 찾을 수 없습니다';
    end if;
    -- Lock order transaction, then bank row: releasing the pairing (a trigger of the transaction update) takes the same order.
    -- The share lock makes a cancel or revision of the transaction wait for this pairing instead of slipping in between
    select * into t from public.transactions where id = p_tx for share;
    if not found or t.org_id <> r.org_id or not private.can_write_year(t.fiscal_year_id) then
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


-- Storage: co-officers read attached evidence; attached files cannot be overwritten or deleted
drop policy if exists "receipt_images_owner_select" on storage.objects;
create policy "receipt_images_owner_select"
    on storage.objects
    for select
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and ((storage.foldername(name))[1] = (select auth.uid())::text
             or private.can_read_evidence(name))
    );

drop policy if exists "receipt_images_owner_update" on storage.objects;
create policy "receipt_images_owner_update"
    on storage.objects
    for update
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
        and not private.is_attached_evidence(name)
    )
    with check (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
        and not private.is_attached_evidence(name)
    );

drop policy if exists "receipt_images_owner_delete" on storage.objects;
create policy "receipt_images_owner_delete"
    on storage.objects
    for delete
    to authenticated
    using (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
        and not private.is_attached_evidence(name)
    );

-- Step 5-1: event participation fees (participants and whose fee a deposit is). Existing projects: run
-- supabase/migrations/20261218_event_fees.sql once. Tests (local scratch cluster only): supabase/tests/event_fees_test.sql

create unique index if not exists categories_one_event_fee on public.categories (org_id) where event_fee;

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

-- Step 5-2: refunds of the 학생회비 and several documents on one transaction. Existing projects: run
-- supabase/migrations/20261219_refund_engine.sql once (its header has the JSON contracts). Tests (local scratch cluster
-- only): supabase/tests/refund_engine_test.sql

create unique index if not exists categories_one_student_refund on public.categories (org_id) where student_refund;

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

-- Before step 6 (2026-12-20). Existing projects: run supabase/migrations/20261220_pre_step6_hardening.sql once.
-- The migration also replaces public.attach_evidence and public.link_bank_row (already updated above).

-- Any other way a refund row could end up holding a general evidence (a draft changed into 환불, a correction copying the
-- original's file) loses it: only the evidence columns change, and only when the category or the file changes
create or replace function private.blank_refund_evidence()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    if new.evidence_path <> ''
       and (tg_op = 'INSERT' or new.category_id is distinct from old.category_id
            or new.evidence_path is distinct from old.evidence_path)
       and exists (select 1 from public.categories c where c.id = new.category_id and c.student_refund) then
        new.evidence_path := '';
        new.evidence_hash := '';
        new.evidence_fingerprint := '';
        new.evidence_total := null;
        new.duplicate_suspect := false;
    end if;
    return new;
end;
$$;
revoke all on function private.blank_refund_evidence() from public, anon, authenticated;
drop trigger if exists transactions_blank_refund_evidence on public.transactions;
create trigger transactions_blank_refund_evidence before insert or update on public.transactions
    for each row execute function private.blank_refund_evidence();

-- A transaction that was rejected, cancelled, replaced or voided (or whose amount or kind changed) is no longer what the bank
-- row was paired with: the pairing is released and the withdrawal needs its evidence again until someone pairs it anew
create or replace function private.release_bank_links()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    update public.bank_rows set transaction_id = null where transaction_id = new.id;
    return null;
end;
$$;
revoke all on function private.release_bank_links() from public, anon, authenticated;
drop trigger if exists transactions_release_bank_links on public.transactions;
create trigger transactions_release_bank_links after update of status, amount, kind on public.transactions
    for each row
    when (new.status in ('rejected', 'cancelled', 'replaced', 'voided')
          or new.amount is distinct from old.amount or new.kind is distinct from old.kind)
    execute function private.release_bank_links();


-- 영수증·카탈로그 표(1206·1210): 이 표들은 RLS가 소유자·읽기 전용을 정하고, 권한은 Supabase 기본값(전체)이 남아 있었다
do $$
declare
    t text;
begin
    foreach t in array array['receipts', 'receipt_items', 'catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        if to_regclass('public.' || t) is null then
            continue; -- a scratch chain without the receipt tables
        end if;
        -- all privileges off, then only what the screens and the receipt API use: the owner tables read and write under their
        -- RLS policies, the catalog reads (it is learned through the secret key). No TRUNCATE (RLS does not stop it), no MAINTAIN
        execute format('revoke all on public.%I from anon', t);
        execute format('revoke all on public.%I from authenticated', t);
        execute format('grant select on public.%I to authenticated', t);
        if t in ('receipts', 'receipt_items') then
            execute format('grant insert, update, delete on public.%I to authenticated', t);
        end if;
    end loop;
end $$;

