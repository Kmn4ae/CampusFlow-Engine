-- 6-3B-2 (IMP-01): the catalog is split by organization.
--   org_id null = the global seed (the rows that existed before), readable by every signed-in user and written by no one
--   org_id set  = that organization's own catalog: its members read it, its current officers write it
-- The API now learns with the caller's JWT (RLS), no longer with the secret key.
-- Apply BEFORE deploying the matching API: the new code asks for the org_id column.
-- Rerunning 1210 brings the open read policies back and rerunning 1220 takes the write grants away: run neither after this.
begin;

do $$
declare
    t text;
    p record;
begin
    -- The catalog tables come from schema.sql / 1206, not from the ledger migrations: a scratch chain has none
    if to_regclass('public.catalog_merchants') is null then
        return;
    end if;

    -- A primary key cannot hold a null org_id: an identity column takes the place of (business_number, canonical_name)
    if not exists (select 1 from pg_catalog.pg_attribute
                   where attrelid = 'public.catalog_merchants'::regclass and attname = 'id' and not attisdropped) then
        alter table public.catalog_merchants drop constraint catalog_merchants_pkey;
        alter table public.catalog_merchants add column id bigint generated always as identity primary key;
    end if;

    foreach t in array array['catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        execute format('alter table public.%I add column if not exists org_id bigint references public.organizations(id)', t);
    end loop;

    alter table public.catalog_merchants
        drop constraint if exists uq_catalog_merchants_org_biz_name,
        add constraint uq_catalog_merchants_org_biz_name
            unique nulls not distinct (org_id, business_number, canonical_name);
    alter table public.catalog_items
        drop constraint if exists uq_catalog_items_biz_barcode_name,
        drop constraint if exists uq_catalog_items_org_biz_barcode_name,
        add constraint uq_catalog_items_org_biz_barcode_name
            unique nulls not distinct (org_id, business_number, barcode, canonical_name);
    alter table public.catalog_aliases
        drop constraint if exists uq_catalog_aliases_biz_raw,
        drop constraint if exists uq_catalog_aliases_org_biz_raw,
        add constraint uq_catalog_aliases_org_biz_raw
            unique nulls not distinct (org_id, business_number, raw_text);

    foreach t in array array['catalog_merchants', 'catalog_items', 'catalog_aliases'] loop
        execute format('alter table public.%I enable row level security', t);
        execute format('revoke all on public.%I from anon, authenticated', t);
        execute format('grant select, insert, update, delete on public.%I to authenticated', t);
        -- Permissive policies add up: one leftover `using (true)` would undo the isolation, so every existing one goes
        for p in select policyname from pg_catalog.pg_policies where schemaname = 'public' and tablename = t loop
            execute format('drop policy %I on public.%I', p.policyname, t);
        end loop;
        execute format('create policy %I on public.%I for select to authenticated '
            'using (org_id is null or org_id in (select private.my_org_ids()))', t || '_select', t);
        -- my_roster_org_ids: an active officer of an open or pending year, so a past officer can no longer change the catalog
        execute format('create policy %I on public.%I for insert to authenticated '
            'with check (org_id is not null and org_id in (select private.my_roster_org_ids()))', t || '_insert', t);
        execute format('create policy %I on public.%I for update to authenticated '
            'using (org_id is not null and org_id in (select private.my_roster_org_ids())) '
            'with check (org_id is not null and org_id in (select private.my_roster_org_ids()))', t || '_update', t);
        execute format('create policy %I on public.%I for delete to authenticated '
            'using (org_id is not null and org_id in (select private.my_roster_org_ids()))', t || '_delete', t);
    end loop;
end $$;

commit;
