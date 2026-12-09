-- Let signed-in users (the API forwards their JWT) reach their own receipts and read the shared catalog.
-- RLS was on with no policies for these tables, so only the service-role key could use them.
-- Safe to run more than once: each policy is dropped and recreated. Rows with user_id null (saved with the
-- service-role key, e.g. by the desktop app or batch ingest) stay invisible to API users.
begin;

drop policy if exists "receipts_owner_all" on public.receipts;
create policy "receipts_owner_all"
    on public.receipts
    for all
    to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

drop policy if exists "receipt_items_owner_all" on public.receipt_items;
create policy "receipt_items_owner_all"
    on public.receipt_items
    for all
    to authenticated
    using (exists (
        select 1 from public.receipts r
        where r.id = receipt_id and r.user_id = (select auth.uid())
    ))
    with check (exists (
        select 1 from public.receipts r
        where r.id = receipt_id and r.user_id = (select auth.uid())
    ));

-- Catalog writes (learning) stay with the service-role key on the server.
drop policy if exists "catalog_merchants_authenticated_read" on public.catalog_merchants;
create policy "catalog_merchants_authenticated_read"
    on public.catalog_merchants
    for select
    to authenticated
    using (true);

drop policy if exists "catalog_items_authenticated_read" on public.catalog_items;
create policy "catalog_items_authenticated_read"
    on public.catalog_items
    for select
    to authenticated
    using (true);

commit;
