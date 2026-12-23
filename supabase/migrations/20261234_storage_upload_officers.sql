-- Evidence uploads: a new file in the receipt-images bucket now needs an active seat in an open or pending year, besides the
-- own folder. private.my_roster_org_ids() returns nothing for everyone else: no seat, a revoked one, a closed year only.
-- The policies for reading, updating and deleting (20261215_evidence_storage.sql) do not change. An upload over an existing
-- file is an insert first, so it needs the seat too.
-- storage.objects belongs to supabase_storage_admin, hence a file of its own. If the SQL Editor refuses it, edit the policy
-- receipt_images_owner_insert (INSERT, authenticated) in Dashboard > Storage > Policies and enter as WITH CHECK:
--   bucket_id = 'receipt-images' and (storage.foldername(name))[1] = (select auth.uid())::text
--     and exists (select private.my_roster_org_ids())
-- Run after 20261221 (the helper lives there). Safe to rerun.
begin;

drop policy if exists "receipt_images_owner_insert" on storage.objects;
create policy "receipt_images_owner_insert"
    on storage.objects
    for insert
    to authenticated
    with check (
        bucket_id = 'receipt-images'
        and (storage.foldername(name))[1] = (select auth.uid())::text
        and exists (select private.my_roster_org_ids())
    );

commit;
