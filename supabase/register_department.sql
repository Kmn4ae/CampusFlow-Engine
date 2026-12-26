-- 새 학과 등록(운영자용): 학과, 역할 3개, 첫 회계연도, 기본 항목, 학회장 자리를 한 번에 넣는다.
-- 1. 학회장이 사이트에 한 번 로그인한다. 계정이 있어야 자리를 줄 수 있다.
-- 2. Supabase SQL Editor에 이 파일을 붙여 넣고, 아래 값을 채워 실행한다. 오류가 나면 아무것도 들어가지 않는다.
-- 3. 부학회장과 총무는 학회장이 앱의 설정 > 임원·역할에서 초대한다.
-- 실제 이메일과 이름을 채운 파일은 저장소에 올리지 않는다.
do $$
declare
    -- 여기부터 채운다
    v_name text := '';             -- 학과 이름. 화면과 결산 파일에 나온다
    v_slug text := '';             -- 영문 식별자(소문자, 숫자, 붙임표). 앱에서 바꿀 수 없다
    v_year integer := null;        -- 첫 회계연도. 장부에는 이 연도 안의 날짜만 적을 수 있다
    v_start_month integer := 1;    -- 회계연도가 시작하는 달. 앱에서 바꿀 수 없다
    v_president_email text := '';  -- 학회장이 로그인한 이메일
    v_president_name text := '';   -- 학회장 실명
    -- 여기까지 채운다

    v_president uuid;
    v_org bigint;
    v_fiscal_year bigint;
begin
    if '' in (btrim(v_name), btrim(v_slug), btrim(v_president_email), btrim(v_president_name)) or v_year is null then
        raise exception '맨 위의 값을 모두 채워 주세요';
    end if;
    if abs(v_year - extract(year from now())) > 1 then
        raise exception '첫 회계연도는 작년, 올해, 내년 중 하나여야 합니다';
    end if;
    select u.id into v_president from auth.users u
    where lower(btrim(u.email)) = lower(btrim(v_president_email)) and u.email_confirmed_at is not null;
    if not found then
        raise exception '이 이메일로 로그인한 계정이 없습니다. 학회장이 사이트에 한 번 로그인한 뒤 다시 실행해 주세요';
    end if;

    insert into public.organizations (slug, name, fiscal_start_month)
    values (btrim(v_slug), btrim(v_name), v_start_month)
    returning id into v_org;
    insert into public.org_roles (org_id, name, sort_order, can_approve, can_proxy_approve, can_confirm)
    values (v_org, '학회장', 1, true, false, false), (v_org, '부학회장', 2, false, true, false),
           (v_org, '총무', 3, false, false, true);
    insert into public.fiscal_years (org_id, year, starts_on, ends_on, status)
    values (v_org, v_year, make_date(v_year, v_start_month, 1),
            (make_date(v_year, v_start_month, 1) + interval '1 year')::date - 1, 'open')
    returning id into v_fiscal_year;
    perform private.seed_default_categories(v_org);

    -- 이미 다른 학과의 임원이면 등록된 이름을 그대로 둔다
    insert into public.profiles (user_id, full_name) values (v_president, btrim(v_president_name))
    on conflict (user_id) do nothing;
    insert into public.memberships (org_id, fiscal_year_id, role_id, user_id, appointed_via)
    select v_org, v_fiscal_year, r.id, v_president, 'operator'
    from public.org_roles r where r.org_id = v_org and r.can_approve;
end $$;

-- 방금 등록한 내용: 한 줄이 나오면 끝난 것이다
select o.name as "학과", o.slug as "식별자", y.year as "연도", y.starts_on as "시작", y.ends_on as "끝",
       r.name as "역할", p.full_name as "이름",
       (select count(*) from public.categories c where c.org_id = o.id) as "기본 항목 수"
from public.organizations o
join public.fiscal_years y on y.org_id = o.id
join public.memberships m on m.fiscal_year_id = y.id
join public.org_roles r on r.id = m.role_id
join public.profiles p on p.user_id = m.user_id
order by o.id desc
limit 1;
