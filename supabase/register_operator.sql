-- 운영자 등록: 앱의 '조직 관리' 화면에서 조직을 추가할 사람을 정한다. 운영자마다 한 번만 실행한다.
-- 1. 운영자가 될 사람이 사이트에 한 번 로그인한다.
-- 2. Supabase SQL Editor에 이 파일을 붙여 넣고, 아래 이메일을 채워 실행한다.
-- 실제 이메일을 채운 파일은 저장소에 올리지 않는다.
-- 운영자에서 빼려면 아래 한 줄을 이메일만 바꿔 실행한다.
--   delete from private.operators o using auth.users u where u.id = o.user_id and lower(btrim(u.email)) = lower(btrim('이메일'));
do $$
declare
    v_email text := '';  -- 운영자가 로그인한 이메일
    v_user uuid;
begin
    select u.id into v_user from auth.users u
    where lower(btrim(u.email)) = lower(btrim(v_email)) and u.email_confirmed_at is not null;
    if not found then
        raise exception '이 이메일로 로그인한 계정이 없습니다. 사이트에 한 번 로그인한 뒤 다시 실행해 주세요';
    end if;
    insert into private.operators (user_id) values (v_user) on conflict (user_id) do nothing;
end $$;

select count(*) as "운영자 수" from private.operators;
