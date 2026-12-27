-- Operators add organizations from the app.
-- Until now an organization (three roles, first fiscal year, default categories, first officer) was put in by hand in the
-- SQL Editor. An operator is an account listed in private.operators. Only the SQL Editor writes that list
-- (supabase/register_operator.sql); no function does, and the API roles cannot read it.
--   operator_organizations(): what an operator sees of every organization. No ledger, roster or officer list comes with it:
--     those still need a seat in the organization.
--   create_organization(...): the organization, its three roles under its own titles, the first fiscal year (open), the
--     default categories and the approving seat, for somebody who has signed in before. That officer invites the other two
--     in the app, as always.
-- The ledger's rules look at a role's permissions, never at its title, so other titles need no other change. One message
-- that ordinary use reaches did name two titles: resign_membership below is the function of 20261229 with that one line
-- naming the seats instead.
-- Run after 20261235. Safe to rerun. After it, do not rerun 20261229 (the old message comes back).
begin;

create table if not exists private.operators (
    user_id uuid primary key references auth.users(id) on delete cascade,
    created_at timestamptz not null default now()
);
alter table private.operators enable row level security;
revoke all on private.operators from public, anon, authenticated;

-- NULL for everyone but an operator (also what tells the screen whether to offer it). An operator gets the name,
-- identifier, year (the open one, else the latest) and holder of the approving seat of every organization, nothing else.
create or replace function public.operator_organizations()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select case when exists (select 1 from private.operators x where x.user_id = (select auth.uid())) then coalesce((
        select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'slug', o.slug, 'year', y.year,
                                            'approver_title', r.name, 'approver_name', p.full_name) order by o.id desc)
        from public.organizations o
        left join lateral (select f.id, f.year from public.fiscal_years f where f.org_id = o.id
                           order by f.status = 'open' desc, f.year desc limit 1) y on true
        left join lateral (select t.name from public.org_roles t where t.org_id = o.id and t.can_approve
                           order by t.sort_order, t.id limit 1) r on true
        left join public.profiles p on p.user_id = private.seat_holder(y.id, 'approve')
    ), '[]') end;
$$;

-- All or nothing. The three titles are what the organization calls its approver, the deputy who stands in, and the
-- confirmer; the app cannot change them later, nor the identifier and the start month.
create or replace function public.create_organization(
    p_name text, p_slug text, p_year integer, p_start_month integer,
    p_approver_title text, p_deputy_title text, p_confirmer_title text, p_email text, p_full_name text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_name text := btrim(p_name);
    v_slug text := btrim(p_slug);
    v_titles text[] := array[btrim(p_approver_title), btrim(p_deputy_title), btrim(p_confirmer_title)];
    v_full_name text := btrim(p_full_name);
    v_user uuid;
    v_org bigint;
    v_year bigint;
    v_starts_on date;
begin
    if not exists (select 1 from private.operators x where x.user_id = auth.uid()) then
        raise exception '조직을 추가할 권한이 없습니다';
    end if;
    if v_name is null or char_length(v_name) not between 1 and 50 then
        raise exception '조직 이름은 1~50자로 적어 주세요';
    end if;
    if v_slug is null or char_length(v_slug) > 50 or v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' then
        raise exception '영문 식별자는 영문 소문자, 숫자, 붙임표(-)로 50자까지 적어 주세요';
    end if;
    if exists (select 1 from public.organizations o where o.slug = v_slug) then
        raise exception '이미 쓰고 있는 영문 식별자입니다';
    end if;
    if p_year is null or abs(p_year - extract(year from now() at time zone 'Asia/Seoul')) > 1 then
        raise exception '첫 회계연도는 작년, 올해, 내년 중에서 골라 주세요';
    end if;
    if p_start_month is null or p_start_month not between 1 and 12 then
        raise exception '회계연도 시작 월은 1~12월 중에서 골라 주세요';
    end if;
    if exists (select 1 from unnest(v_titles) t where t is null or char_length(t) not between 1 and 20) then
        raise exception '역할 이름은 1~20자로 적어 주세요';
    end if;
    if (select count(distinct t) from unnest(v_titles) t) < 3 then
        raise exception '역할 이름 세 개는 서로 달라야 합니다';
    end if;
    select u.id into v_user from auth.users u
    where lower(btrim(u.email)) = lower(btrim(p_email)) and u.email_confirmed_at is not null;
    if not found then
        raise exception '이 이메일로 로그인한 계정이 없습니다. 먼저 사이트에 한 번 로그인해야 합니다';
    end if;
    -- an existing name is kept as it is (the person's other organizations show it too); p_full_name only fills a missing one
    if not exists (select 1 from public.profiles p where p.user_id = v_user) then
        if v_full_name is null or char_length(v_full_name) not between 1 and 30 then
            raise exception '이름은 1~30자로 적어 주세요';
        end if;
        insert into public.profiles (user_id, full_name) values (v_user, v_full_name) on conflict (user_id) do nothing;
    end if;

    insert into public.organizations (slug, name, fiscal_start_month) values (v_slug, v_name, p_start_month)
    returning id into v_org;
    insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
    select v_org, t.title, t.n, t.n = 1, t.n = 2, t.n = 3 from unnest(v_titles) with ordinality t(title, n);
    v_starts_on := make_date(p_year, p_start_month, 1);
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
    values (v_org, p_year, v_starts_on, (v_starts_on + interval '1 year')::date - 1, 'open')
    returning id into v_year;
    perform private.seed_default_categories(v_org);
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select v_org, v_year, r.id, v_user, 'operator' from public.org_roles r where r.org_id = v_org and r.can_approve;
    return jsonb_build_object('id', v_org, 'approver_name', (select p.full_name from public.profiles p where p.user_id = v_user));
end;
$$;

revoke all on function public.operator_organizations() from public, anon;
revoke all on function public.create_organization(text, text, integer, integer, text, text, text, text, text) from public, anon;
grant execute on function public.operator_organizations() to authenticated;
grant execute on function public.create_organization(text, text, integer, integer, text, text, text, text, text) to authenticated;

create or replace function public.resign_membership(p_membership_id bigint, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    m public.memberships;
    v_reason text := btrim(p_reason);
    v_manager uuid;
begin
    -- one answer for an unknown id, someone else's seat and one already given up
    select * into m from public.memberships where id = p_membership_id and user_id = auth.uid() and status = 'active';
    if not found then
        raise exception '사직할 수 있는 내 직책이 없습니다';
    end if;
    perform private.lock_year_for_officer_change(m.fiscal_year_id);
    if v_reason is null or char_length(v_reason) not between 1 and 500 then
        raise exception '사유는 1~500자로 적어 주세요';
    end if;
    if not exists (select 1 from public.memberships o
                   where o.fiscal_year_id = m.fiscal_year_id and o.status = 'active' and o.id <> m.id) then
        raise exception '마지막 남은 임원은 사직할 수 없습니다. 다른 임원이 먼저 들어와야 합니다';
    end if;
    v_manager := private.invite_manager(m.fiscal_year_id);
    perform private.end_membership(m.id, v_reason);
    -- judged on the result; the exception takes the resignation back
    if v_manager is not null and private.invite_manager(m.fiscal_year_id) is null then
        raise exception '사직하면 후임을 초대할 사람이 없습니다. 비어 있는 승인·대행 자리를 먼저 채워 주세요';
    end if;
end;
$$;

commit;
