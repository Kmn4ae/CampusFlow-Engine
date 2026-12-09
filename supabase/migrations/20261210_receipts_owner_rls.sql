-- Let signed-in users (the API forwards their JWT) reach their own receipts and read the shared catalog.
-- RLS was on with no policies for these tables, so only the service-role key could use them.
-- Policy names match the live project. Safe to run more than once: each policy is dropped and recreated
-- (the first-draft names are dropped too, so no duplicate permissive policies remain). Rows with user_id null
-- (saved with the service-role key, e.g. by the desktop app or batch ingest) stay invisible to API users.
begin;

drop policy if exists "receipts_owner_all" on public.receipts;
drop policy if exists "receipt_items_owner_all" on public.receipt_items;
drop policy if exists "catalog_merchants_authenticated_read" on public.catalog_merchants;
drop policy if exists "catalog_items_authenticated_read" on public.catalog_items;

drop policy if exists "users_select_own_receipts" on public.receipts;
create policy "users_select_own_receipts"
    on public.receipts
    for select
    to authenticated
    using ((select auth.uid()) = user_id);

drop policy if exists "users_insert_own_receipts" on public.receipts;
create policy "users_insert_own_receipts"
    on public.receipts
    for insert
    to authenticated
    with check ((select auth.uid()) = user_id);

drop policy if exists "users_update_own_receipts" on public.receipts;
create policy "users_update_own_receipts"
    on public.receipts
    for update
    to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

drop policy if exists "users_delete_own_receipts" on public.receipts;
create policy "users_delete_own_receipts"
    on public.receipts
    for delete
    to authenticated
    using ((select auth.uid()) = user_id);

drop policy if exists "users_select_own_receipt_items" on public.receipt_items;
create policy "users_select_own_receipt_items"
    on public.receipt_items
    for select
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

drop policy if exists "users_insert_own_receipt_items" on public.receipt_items;
create policy "users_insert_own_receipt_items"
    on public.receipt_items
    for insert
    to authenticated
    with check (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

drop policy if exists "users_update_own_receipt_items" on public.receipt_items;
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

drop policy if exists "users_delete_own_receipt_items" on public.receipt_items;
create policy "users_delete_own_receipt_items"
    on public.receipt_items
    for delete
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_items.receipt_id and r.user_id = (select auth.uid())
    ));

-- Catalog writes (learning) stay with the service-role key on the server.
drop policy if exists "authenticated_read_catalog_merchants" on public.catalog_merchants;
create policy "authenticated_read_catalog_merchants"
    on public.catalog_merchants
    for select
    to authenticated
    using (true);

drop policy if exists "authenticated_read_catalog_items" on public.catalog_items;
create policy "authenticated_read_catalog_items"
    on public.catalog_items
    for select
    to authenticated
    using (true);

commit;
