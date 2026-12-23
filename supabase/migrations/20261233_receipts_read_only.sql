-- The old receipt tables become read-only for signed-in users: they still read their own rows and change none.
-- No signed-in user has a reason to write them any more: the web screen and the API routes that did are gone, and the desktop
-- and batch tools use the secret key (service_role), which keeps its privileges.
-- The write policies of 20261210 and the two receipt functions stay; without the table privileges they give authenticated
-- nothing (42501).
-- Run after 20261232. Do not run 20261220 again (it would grant the writes back). Safe to rerun.
begin;

do $$
begin
    if to_regclass('public.receipts') is not null then -- a scratch chain has no receipt tables
        revoke insert, update, delete on public.receipts, public.receipt_items from authenticated;
    end if;
end $$;

commit;
