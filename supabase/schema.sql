-- Reference schema applied to Supabase project (Campusflow Engineering)
-- Mirrors public.catalog_merchants, public.catalog_items, public.receipts, public.receipt_items, public.organizations, public.org_roles, public.fiscal_years, public.memberships, public.profiles, public.categories,
-- public.transactions, public.transaction_signoffs, public.officer_warnings, public.audit_log (view public.ledger_entries),
-- public.events, public.change_requests, public.request_signoffs; storage.objects policies for receipt-images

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
    op text not null check (op in ('INSERT', 'UPDATE')),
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
    insert into public.categories (org_id, kind, name, sort_order)
    select p_org, d.kind, d.name, d.sort_order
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
    insert into public.audit_log (table_name, row_id, op, old_row, new_row, actor)
    values (tg_table_name, new.id, tg_op,
            case when tg_op = 'UPDATE' then to_jsonb(old) end, to_jsonb(new), auth.uid());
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
begin
    if v_tx.author_id <> auth.uid() or v_tx.status not in ('draft', 'rejected') then
        raise exception '작성자가 임시저장·반려 상태에서만 제출할 수 있습니다';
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
    kind text not null check (kind in ('category_add', 'category_hide', 'category_show', 'event_add',
                                       'event_hide', 'event_show', 'org_name', 'overdue_days', 'cabinet_name')),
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
    v_hidden boolean;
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
        select c.hidden into v_hidden from public.categories c where c.id = v_id and c.org_id = p_req.org_id;
        if not found then
            raise exception '이 조직의 항목을 찾을 수 없습니다';
        end if;
        if v_hidden = (p_req.kind = 'category_hide') then
            raise exception '이미 % 항목입니다', case when v_hidden then '숨긴' else '보이는' end;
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
