-- Step 2, Storage half: co-officers see the evidence files attached to rows they can read, and an attached file
-- can no longer be overwritten or deleted. Replaces three of the four receipt-images owner policies (same names,
-- one policy per action, so no multiple_permissive_policies warning); the insert policy is unchanged.
-- Apply after 20261215_evidence.sql (the helpers live there). storage.objects belongs to supabase_storage_admin:
-- if the SQL Editor refuses this file, enter the same expressions in Dashboard > Storage > Policies instead:
--   receipt_images_owner_select  USING
--     bucket_id = 'receipt-images' and ((storage.foldername(name))[1] = (select auth.uid())::text
--                                       or private.can_read_evidence(name))
--   receipt_images_owner_update  USING and WITH CHECK
--     bucket_id = 'receipt-images' and (storage.foldername(name))[1] = (select auth.uid())::text
--       and not private.is_attached_evidence(name)
--   receipt_images_owner_delete  USING
--     bucket_id = 'receipt-images' and (storage.foldername(name))[1] = (select auth.uid())::text
--       and not private.is_attached_evidence(name)
-- Safe to run more than once.
begin;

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

commit;
