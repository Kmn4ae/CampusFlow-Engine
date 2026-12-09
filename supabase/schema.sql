-- Reference schema applied to Supabase project (Campusflow Engineering)
-- Mirrors public.catalog_merchants, public.catalog_items, public.receipts, public.receipt_items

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
