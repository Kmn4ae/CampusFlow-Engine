-- Category display order, changed directly (no approval): any active officer of the org's open year may
-- reorder; the existing categories_audit trigger records each moved row. Apply after 20261213. Safe to rerun.
begin;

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

commit;
