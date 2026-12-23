-- 7-2 follow-up: get_year_invite_manager tells who manages the invites of a year.
-- The screen cannot work this out for the next year: private.invite_manager skips whoever was removed from that year, and
-- officers of the year before read neither its removals nor its memberships. So their 부학회장 did not learn that the
-- invites had passed to them.
-- The answer goes to whoever reads the year, and to the officers of the year before who handle its invites
-- (private.my_handover_year_ids). Everyone else gets the NULL of a year that does not exist or that nobody manages.
-- When it names the 부학회장 although the 학회장 is still in office, it also says that the 학회장 was removed from the next
-- year. That is the point: it is why the invites are theirs now.
-- One new function, nothing else changes. Run after 20261231. Safe to rerun.
begin;

create or replace function public.get_year_invite_manager(p_year bigint)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
    select private.invite_manager(p_year)
    where private.can_read_year(p_year) or p_year in (select private.my_handover_year_ids());
$$;

revoke all on function public.get_year_invite_manager(bigint) from public, anon;
grant execute on function public.get_year_invite_manager(bigint) to authenticated;

commit;
