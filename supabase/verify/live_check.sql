-- CampusFlow 라이브 확인 (읽기 전용: SET과 SELECT 하나뿐, 데이터·권한을 바꾸지 않는다)
--
-- 실행: Supabase SQL Editor에 파일 전체를 붙여 실행(마지막 결과 = 아래 SELECT 하나), 또는 psql -f.
-- 결과: 검사마다 1행(check, ok, detail).
--   ok = true  통과 / false 실패 / null 기록용(판정 없음).
--   실패 행의 detail에 문제 함수가 소유자·확장·definer 여부와 함께 나온다. 행 내용(audit_log 등)은 출력하지 않는다.
--
-- 실패했을 때(라이브에서 권한을 일괄로 고치지 않는다):
--   1. detail의 함수를 분류한다. ext=<확장 이름>이면 확장이 만든 함수, owner가 postgres가 아니면(supabase_admin 등)
--      Supabase가 만든 함수일 수 있다. 용도와 실행 권한을 확인한다.
--   2. 우리 마이그레이션이 만든 함수면 새 마이그레이션으로 고친다(권한 회수, search_path, 시그니처).
--   3. 외부 함수이고 그대로 두어야 하면, 이 파일의 예외 목록(아래 allow 또는 anon_ok)에 근거와 함께 넣는 PR을 연다.
--   storage_policies가 실패하면 detail의 실제 식이 storage_ok의 식과 같은 뜻인지(조건의 부정·대상 역할 포함) 본다.
--   같은 뜻인데 표기만 다르면 storage_ok를 그 표기로 고치는 PR을, 뜻이 다르면 정책을 고치는 마이그레이션을 연다.
--   라이브 보안 확인 완료 = 이 파일 통과, 또는 실패 행이 모두 위 절차로 분류·처리됨.
--
-- 측정 기준(20261236 반영, supabase/schema.sql + 20261215_evidence_storage.sql 로컬 적재):
--   public·private 함수 114개(public 55, private 59), security definer 95개, authenticated 실행 71개, anon 실행 1개(get_public_settlement 하나, anon_ok),
--   PUBLIC 실행 0개.
--   숫자는 function_counts 행이 매번 다시 센다. (20261235까지: 112개 = public 53, private 59, definer 93, authenticated 69; 20261231까지: 111개 = public 52, private 59, definer 92, authenticated 68; 20261229까지: 110개 = public 51, private 59, definer 91, authenticated 67; 20261228까지: 102개 = public 47, private 55, definer 84, authenticated 63; 20261227까지: 101개 = public 47, private 54, definer 83; 20261224까지: 87개 = public 40, private 47, definer 72, authenticated 55, anon 1; 20261223까지: 82개 = public 37, private 45, definer 68, authenticated 52, anon 0;
--   20261215까지: 42·35·30, 라이브 2026-12-13 일치)
-- 새 함수를 추가하면 같은 PR에서 이 목록 + 실패 경로 테스트 + 변이 테스트를 함께 갱신한다(supabase/SECURITY.md).

-- 함수 서명을 스키마까지 적힌 형태로 고정한다(경로에 있는 스키마는 생략되어 비교가 흔들린다)
set search_path = '';

with t(name) as (values ('organizations'),('org_roles'),('fiscal_years'),('memberships'),('profiles'),
                        ('categories'),('transactions'),('transaction_signoffs'),('officer_warnings'),('audit_log'),
                        ('events'),('change_requests'),('request_signoffs'),
                        ('students'),('cohort_fees'),('student_payments'),('bank_rows'),
                        ('event_fees'),('event_participants'),('event_payments'),
                        ('fee_policies'),('student_refunds'),('transaction_evidences'),('fiscal_year_closings'),
                        ('public_settlement_snapshots'),
                        ('budgets'),('budget_lines'),
                        ('officer_invites'), ('membership_removals'), ('handover_acknowledgements')),
-- authenticated가 실행해도 되는 함수 전체 = 호출 계약(인자 이름·기본값·반환형 포함).
-- public: 쓰기 RPC(definer) 43개 + 마감 준비 상태 조회(definer) 1개 + 초대 미리보기(definer) 1개 + 초대 관리자 조회(definer) 1개 + 운영자 조직 목록(definer) 1개 + 공개 결산 읽기(definer, anon도 실행) 1개 + 예산 집행 조회(definer) 1개 + 읽기 RPC(invoker) 4개 + 영수증 RPC(invoker) 2개.
-- private: RLS·Storage 정책과 allowed_actions(invoker)가 호출자 권한으로 부르는 헬퍼 16개(Data API 비노출 스키마).
--   그중 `my_*_ids()` 4개는 인자 없는 집합 헬퍼다(RLS가 `col in (select ...)`로 한 번만 평가).
allow(sig) as (values
  ('private.caller_step(p_tx public.transactions) returns text'),
  ('private.can_read_evidence(p_name text) returns boolean'),
  ('private.can_read_roster(p_org bigint) returns boolean'),
  ('private.can_read_year(p_year bigint) returns boolean'),
  ('private.can_revise(p_tx public.transactions) returns boolean'),
  ('private.can_write_year(p_year bigint) returns boolean'),
  ('private.flow_step(p_year bigint, p_status text, p_author uuid) returns text'),
  ('private.has_open_revision(p_id bigint) returns boolean'),
  ('private.is_attached_evidence(p_name text) returns boolean'),
  ('private.is_org_member(p_org bigint) returns boolean'),
  ('private.my_handover_year_ids() returns SETOF bigint'),
  ('private.my_org_ids() returns SETOF bigint'),
  ('private.my_readable_year_ids() returns SETOF bigint'),
  ('private.my_roster_org_ids() returns SETOF bigint'),
  ('private.shares_org_with(p_user uuid) returns boolean'),
  ('private.sign_outcome(p_tx public.transactions, p_step text) returns text'),
  ('public.accept_officer_invite(p_token text, p_full_name text) returns jsonb'),
  ('public.acknowledge_handover(p_closing_id bigint, p_note text DEFAULT ''''::text) returns bigint'),
  ('public.add_event_participants(p_event_id bigint, p_rows jsonb) returns integer'),
  ('public.add_transaction_evidence(p_transaction_id bigint, p_path text, p_hash text, p_label text DEFAULT ''''::text) returns bigint'),
  ('public.allowed_actions(p_id bigint) returns text[]'),
  ('public.approve_budget(p_budget_id bigint, p_expected_updated_at timestamp with time zone DEFAULT NULL::timestamp with time zone) returns void'),
  ('public.approve_fiscal_year_close(p_closing_id bigint) returns void'),
  ('public.approve_membership_removal(p_removal_id bigint) returns void'),
  ('public.attach_evidence(p_id bigint, p_path text, p_hash text, p_fingerprint text, p_total bigint, p_allow_duplicate boolean DEFAULT false) returns boolean'),
  ('public.cancel_fiscal_year_close(p_closing_id bigint) returns void'),
  ('public.cancel_membership_removal(p_removal_id bigint) returns void'),
  ('public.cancel_officer_invite(p_invite_id bigint) returns void'),
  ('public.cancel_request(p_id bigint) returns void'),
  ('public.cancel_transaction(p_id bigint) returns void'),
  ('public.check_fiscal_year_close_readiness(p_year bigint) returns jsonb'),
  ('public.clear_duplicate(p_id bigint, p_expected_updated_at timestamp with time zone) returns void'),
  ('public.create_officer_invite(p_year bigint, p_role_id bigint, p_target_email text) returns jsonb'),
  ('public.create_organization(p_name text, p_slug text, p_year integer, p_start_month integer, p_approver_title text, p_deputy_title text, p_confirmer_title text, p_email text, p_full_name text) returns jsonb'),
  ('public.get_budget_execution(p_year bigint) returns jsonb'),
  ('public.get_public_settlement(p_share_slug text) returns jsonb'),
  ('public.get_year_invite_manager(p_year bigint) returns uuid'),
  ('public.import_bank_rows(p_org bigint, p_rows jsonb, p_allow_gap boolean DEFAULT false) returns jsonb'),
  ('public.import_roster(p_org bigint, p_rows jsonb, p_cohort_digits integer) returns jsonb'),
  ('public.link_bank_row(p_row bigint, p_tx bigint) returns void'),
  ('public.my_inbox(p_fiscal_year_id bigint) returns SETOF public.transactions'),
  ('public.my_request_inbox(p_fiscal_year_id bigint) returns SETOF public.change_requests'),
  ('public.open_next_fiscal_year(p_next_year_id bigint) returns bigint'),
  ('public.operator_organizations() returns jsonb'),
  ('public.prepare_next_fiscal_year(p_org bigint) returns bigint'),
  ('public.preview_officer_invite(p_token text) returns jsonb'),
  ('public.publish_settlement_snapshot(p_fiscal_year_id bigint, p_starts_on date, p_ends_on date, p_title text, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone) returns jsonb'),
  ('public.reject_request(p_id bigint, p_reason text, p_expected_updated_at timestamp with time zone) returns void'),
  ('public.reject_transaction(p_id bigint, p_reason text, p_expected_updated_at timestamp with time zone) returns void'),
  ('public.remove_event_participant(p_id bigint) returns void'),
  ('public.remove_transaction_evidence(p_id bigint) returns void'),
  ('public.reorder_categories(p_fiscal_year_id bigint, p_kind text, p_ids bigint[]) returns void'),
  ('public.request_actions(p_id bigint) returns text[]'),
  ('public.request_change(p_fiscal_year_id bigint, p_kind text, p_payload jsonb) returns bigint'),
  ('public.request_fiscal_year_close(p_year bigint, p_closing_note text, p_reported_bank_balance_krw bigint DEFAULT NULL::bigint) returns bigint'),
  ('public.request_membership_removal(p_membership_id bigint, p_reason text) returns bigint'),
  ('public.request_void(p_original bigint, p_reason text) returns bigint'),
  ('public.resign_membership(p_membership_id bigint, p_reason text) returns void'),
  ('public.revoke_settlement_snapshot(p_snapshot_id uuid) returns void'),
  ('public.save_draft(p_id bigint, p_fiscal_year_id bigint, p_replaces_id bigint, p_kind text, p_category_id bigint, p_occurred_on date, p_amount bigint, p_summary text, p_counterparty text DEFAULT ''''::text, p_memo text DEFAULT ''''::text, p_prior_year_correction boolean DEFAULT false, p_event_id bigint DEFAULT NULL::bigint) returns bigint'),
  ('public.save_receipt_with_items(p_receipt jsonb, p_items jsonb) returns bigint'),
  ('public.set_event_payments(p_transaction_id bigint, p_links jsonb) returns void'),
  ('public.set_payment_links(p_id bigint, p_links jsonb) returns void'),
  ('public.set_refund_link(p_transaction_id bigint, p_link jsonb) returns void'),
  ('public.sign_request(p_id bigint, p_expected_updated_at timestamp with time zone) returns text'),
  ('public.sign_transaction(p_id bigint, p_expected_updated_at timestamp with time zone) returns text'),
  ('public.submit_transaction(p_id bigint) returns text'),
  ('public.unlink_bank_row(p_row bigint) returns void'),
  ('public.update_receipt_with_items(p_receipt_id bigint, p_patch jsonb, p_items jsonb, p_arithmetic_warnings jsonb DEFAULT NULL::jsonb) returns bigint'),
  ('public.update_student(p_id bigint, p_name text, p_status text, p_expected_updated_at timestamp with time zone) returns void'),
  ('public.upsert_budget_draft(p_year bigint, p_title text, p_note text, p_lines jsonb) returns bigint')),
-- anon이 실행해도 되는 함수: 하나뿐.
--   get_public_settlement(p_share_slug) = 학우 공개 결산(20261224). 로그인 없이 읽는 유일한 경로다. 사유: 사전 마스킹된 정적
--   스냅샷(public_settlement_snapshots)에서 slug 일치 + 폐기 안 됨 + 만료 안 됨인 1건의 json만 돌려주고(그 밖은 모두 NULL),
--   내부 id·발행자·조직 id·memo·학생 개인정보는 스냅샷에 처음부터 없다. 표 자체는 anon에 막혀 있다.
-- 더 필요해지면 서명과 이유를 적어 여기에 넣는다.
anon_ok(sig) as (values
  ('public.get_public_settlement(p_share_slug text) returns jsonb')),
-- storage.objects에 있어도 되는 정책: 영수증 사진 4개, 서버가 저장한 식 그대로(pg_policies 표기, 대상 authenticated).
-- 조회 = 내 폴더 또는 내가 읽을 수 있는 거래의 증빙, 추가 = 내 폴더이면서 내가 열린·준비 중 연도의 현직 임원(20261234),
-- 갱신·삭제 = 내 폴더이면서 어느 거래에도 붙지 않은 파일.
-- 다른 버킷 정책이 필요하면 이름·식·이유를 적어 넣는다(허용 정책은 OR로 합쳐지므로, 목록 밖 정책 하나가 공유 규칙을 넓힐 수 있다).
storage_ok(name, cmd, qual, wcheck) as (values
  ('receipt_images_owner_select', 'SELECT', $q$((bucket_id = 'receipt-images'::text) AND (((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) OR private.can_read_evidence(name)))$q$, null),
  ('receipt_images_owner_insert', 'INSERT', null, $q$((bucket_id = 'receipt-images'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (EXISTS ( SELECT private.my_roster_org_ids() AS my_roster_org_ids)))$q$),
  ('receipt_images_owner_update', 'UPDATE', $q$((bucket_id = 'receipt-images'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (NOT private.is_attached_evidence(name)))$q$, $q$((bucket_id = 'receipt-images'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (NOT private.is_attached_evidence(name)))$q$),
  ('receipt_images_owner_delete', 'DELETE', $q$((bucket_id = 'receipt-images'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND (NOT private.is_attached_evidence(name)))$q$, null)),
-- 카탈로그 3개 표(20261226)의 정책: SELECT = 전역 시드 + 내 조직, 쓰기 = 명단 권한(현직) 조직의 행만. 전역 시드는 아무도 쓰지 못한다
catalog_ok(cmd, qual, wcheck) as (values
  ('SELECT', '((org_id IS NULL) OR (org_id IN ( SELECT private.my_org_ids() AS my_org_ids)))', null),
  ('INSERT', null, '((org_id IS NOT NULL) AND (org_id IN ( SELECT private.my_roster_org_ids() AS my_roster_org_ids)))'),
  ('UPDATE', '((org_id IS NOT NULL) AND (org_id IN ( SELECT private.my_roster_org_ids() AS my_roster_org_ids)))',
             '((org_id IS NOT NULL) AND (org_id IN ( SELECT private.my_roster_org_ids() AS my_roster_org_ids)))'),
  ('DELETE', '((org_id IS NOT NULL) AND (org_id IN ( SELECT private.my_roster_org_ids() AS my_roster_org_ids)))', null)),
-- public·private의 모든 함수(definer·invoker 모두)와 실효 권한. has_function_privilege는 PUBLIC 상속까지 본다.
f as (
  select n.nspname || '.' || p.proname || '(' || pg_catalog.pg_get_function_arguments(p.oid) || ') returns '
           || pg_catalog.pg_get_function_result(p.oid) as sig,
         n.nspname as schema, p.prosecdef as definer,
         pg_catalog.pg_get_userbyid(p.proowner) as owner,
         coalesce((select string_agg(e.extname, ',') from pg_catalog.pg_depend d
                   join pg_catalog.pg_extension e on e.oid = d.refobjid
                   where d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass and d.objid = p.oid and d.deptype = 'e'),
                  '-') as ext,
         pg_catalog.has_function_privilege('anon', p.oid, 'execute') as anon_x,
         pg_catalog.has_function_privilege('authenticated', p.oid, 'execute') as auth_x,
         -- ACL이 NULL이면 기본값 = PUBLIC 실행 가능. 명시된 '=X/' 항목만 보면 바로 그 경우를 놓친다
         exists (select 1 from pg_catalog.aclexplode(coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner))) a
                 where a.grantee = 0 and a.privilege_type = 'EXECUTE') as public_x,
         coalesce('search_path=""' = any (p.proconfig), false) as empty_path
  from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'private')
),
fmt as (select sig, format('%s [owner=%s, ext=%s, %s]', sig, owner, ext,
                           case when definer then 'definer' else 'invoker' end) as line from f)
select 'function_counts' as check, null::boolean as ok,
       (select format('public %s, private %s, definer %s, authenticated %s, anon %s, PUBLIC %s',
                      count(*) filter (where schema = 'public'), count(*) filter (where schema = 'private'),
                      count(*) filter (where definer), count(*) filter (where auth_x),
                      count(*) filter (where anon_x), count(*) filter (where public_x)) from f) as detail
union all
-- 1. anon 실효 실행 권한 0 (invoker 포함 모든 함수)
select 'anon_execute_none',
       not exists (select 1 from f where anon_x and sig not in (select sig from anon_ok)),
       (select string_agg(line, E'\n' order by sig) from fmt where sig in
          (select sig from f where anon_x and sig not in (select sig from anon_ok)))
union all
-- 2. 함수 ACL에 PUBLIC 실행 권한 없음 (NULL ACL = PUBLIC 포함)
select 'public_execute_none',
       not exists (select 1 from f where public_x),
       (select string_agg(line, E'\n' order by sig) from fmt where sig in (select sig from f where public_x))
union all
-- 3. 모든 security definer 함수는 정확히 search_path="" (고정된 다른 값도 실패)
select 'definer_empty_search_path',
       not exists (select 1 from f where definer and not empty_path),
       (select string_agg(line, E'\n' order by sig) from fmt where sig in (select sig from f where definer and not empty_path))
union all
-- 4. authenticated가 실행할 수 있는 함수 = 허용 목록(호출 계약 그대로). + 목록 밖 / - 없어지거나 바뀜
select 'authenticated_allowlist',
       not exists (select 1 from f where auth_x and sig not in (select sig from allow))
         and not exists (select 1 from allow where sig not in (select sig from f where auth_x)),
       nullif(concat_ws(E'\n',
         (select string_agg('+ ' || line, E'\n' order by sig) from fmt
            where sig in (select sig from f where auth_x) and sig not in (select sig from allow)),
         (select string_agg('- ' || sig, E'\n' order by sig) from allow where sig not in (select sig from f where auth_x))), '')
union all
-- 5. 기본 권한: 새로 만드는 함수·테이블에 자동으로 붙는 권한(기록용). 회수 누락은 위 1·2·4가 잡는다
select 'default_acl', null,
       (select string_agg(format('%s in %s on %s: %s', pg_catalog.pg_get_userbyid(d.defaclrole),
                                 coalesce(n.nspname, '(all schemas)'),
                                 case d.defaclobjtype when 'r' then 'tables' when 'S' then 'sequences'
                                      when 'f' then 'functions' when 'T' then 'types' when 'n' then 'schemas'
                                      else d.defaclobjtype::text end,
                                 d.defaclacl::text), E'\n' order by 1)
        from pg_catalog.pg_default_acl d left join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace)
union all
-- 6. 업무 테이블(t 목록) 모두 있고 RLS 켜짐
select 'tables_rls_on',
       (select count(*) from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relrowsecurity and c.relname in (select name from t)) = (select count(*) from t), null
union all
-- 7. 업무 테이블마다 정책이 정확히 1개: authenticated SELECT (쓰기는 RPC로만; 표마다 세므로 한 표의 누락을 다른 표의 추가가 가리지 못함)
select 'policies_one_select_each', detail is null, detail
from (select string_agg(format('%s: %s', t.name, coalesce(
               (select string_agg(format('%s [%s %s to %s]', p.policyname, p.permissive, p.cmd, p.roles::text), ', ')
                from pg_catalog.pg_policies p where p.schemaname = 'public' and p.tablename = t.name), 'no policy')),
             E'\n' order by t.name) as detail
      from t
      where (select count(*) from pg_catalog.pg_policies p where p.schemaname = 'public' and p.tablename = t.name) <> 1
         or not exists (select 1 from pg_catalog.pg_policies p
                        where p.schemaname = 'public' and p.tablename = t.name and p.permissive = 'PERMISSIVE'
                          and p.cmd = 'SELECT' and p.roles = '{authenticated}')) a
union all
-- 8. anon은 테이블 권한 0, authenticated는 SELECT만이고 SELECT는 있음 (뷰 ledger_entries 포함). PUBLIC 경유까지 보는 실효 권한
select 'table_grants', detail is null, detail
from (select string_agg(format('%s: %s %s%s', r.tbl, g.role, k.priv,
                               case when g.role = 'authenticated' and k.priv = 'SELECT' then ' missing' else '' end),
                        E'\n' order by r.tbl, g.role, k.priv) as detail
      from (select name as tbl from t union all select 'ledger_entries') r(tbl)
      cross join (values ('anon'), ('authenticated')) g(role)
      cross join (values ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) k(priv)
      -- authenticated must read every listed relation; anything else is excess.
      -- Column grants count too (SELECT on one column of audit_log is still access).
      where case when g.role = 'authenticated' and k.priv = 'SELECT'
                 then not pg_catalog.has_table_privilege(g.role, 'public.' || r.tbl, k.priv)
                 when k.priv in ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES')
                 then pg_catalog.has_any_column_privilege(g.role, 'public.' || r.tbl, k.priv)
                 else pg_catalog.has_table_privilege(g.role, 'public.' || r.tbl, k.priv) end) a
union all
-- 8a. 운영자 명단(20261236) = 조직을 추가할 수 있는 사람. API 역할은 읽지도 쓰지도 못하고 RLS가 켜져 있으며 정책이 없다(표가 없으면 false).
--     누가 들어 있는지는 이 파일이 보여 주지 않는다: select count(*) from private.operators;
select 'operators_closed',
       coalesce((select c.relrowsecurity
                        and not exists (select 1 from pg_catalog.pg_policies p where p.schemaname = 'private' and p.tablename = 'operators')
                        and not exists (select 1 from (values ('anon'), ('authenticated')) g(role)
                                        cross join (values ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) k(priv)
                                        where case when k.priv in ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') -- a column-only grant counts as access too
                                                   then pg_catalog.has_any_column_privilege(g.role, c.oid, k.priv)
                                                   else pg_catalog.has_table_privilege(g.role, c.oid, k.priv) end)
                 from pg_catalog.pg_class c where c.oid = pg_catalog.to_regclass('private.operators')), false), null
union all
-- 8b. 영수증·카탈로그 표 5개(20261220): RLS 켜짐, anon 권한 0, authenticated는 SELECT (영수증 두 표는 20261233부터 읽기만),
--     TRUNCATE·REFERENCES·TRIGGER는 없음. 카탈로그 쓰기(20261226)는 호출자 JWT로 하고 행은 8c의 정책이 가른다. (MAINTAIN은 PG17에만 있어 여기서 묻지 않음)
select 'legacy_tables', detail is null, detail
from (select string_agg(format('%s: %s %s', r.tbl, g.role, k.priv), E'\n' order by r.tbl, g.role, k.priv) as detail
      from (values ('receipts', false), ('receipt_items', false), ('catalog_merchants', true), ('catalog_items', true),
                   ('catalog_aliases', true)) r(tbl, writes)
      cross join (values ('anon'), ('authenticated')) g(role)
      cross join (values ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) k(priv)
      where case when pg_catalog.to_regclass('public.' || r.tbl) is null then true -- a missing table lists every privilege (does not abort)
                 when g.role = 'authenticated' and k.priv = 'SELECT'
                 then not pg_catalog.has_table_privilege(g.role, 'public.' || r.tbl, k.priv)
                 when g.role = 'authenticated' and k.priv in ('INSERT', 'UPDATE', 'DELETE') and r.writes
                 then not pg_catalog.has_table_privilege(g.role, 'public.' || r.tbl, k.priv)
                 when k.priv in ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') -- a column-only grant counts as access too
                 then pg_catalog.has_any_column_privilege(g.role, 'public.' || r.tbl, k.priv)
                 else pg_catalog.has_table_privilege(g.role, 'public.' || r.tbl, k.priv) end
         or not coalesce((select c.relrowsecurity from pg_catalog.pg_class c
                          where c.oid = pg_catalog.to_regclass('public.' || r.tbl)), false)) a
union all
-- 8c. 카탈로그 3개 표: 정책이 표마다 정확히 4개이고 식 그대로. 남은 `using (true)` 정책 하나가 조직 격리를 없앤다
select 'catalog_policies', detail is null, detail
from (select string_agg(format('%s: %s', c.tbl, coalesce(
               (select string_agg(format('%s [%s %s to %s] using %s check %s', p.policyname, p.permissive, p.cmd, p.roles::text,
                                         coalesce(p.qual, '-'), coalesce(p.with_check, '-')), ', ' order by p.policyname)
                from pg_catalog.pg_policies p where p.schemaname = 'public' and p.tablename = c.tbl), 'no policy')),
             E'\n' order by c.tbl) as detail
      from (values ('catalog_merchants'), ('catalog_items'), ('catalog_aliases')) c(tbl)
      where (select count(*) from pg_catalog.pg_policies p where p.schemaname = 'public' and p.tablename = c.tbl) <> 4
         or exists (select 1 from catalog_ok k
                    where not exists (select 1 from pg_catalog.pg_policies p
                                      where p.schemaname = 'public' and p.tablename = c.tbl and p.permissive = 'PERMISSIVE'
                                        and p.cmd = k.cmd and p.roles = '{authenticated}'
                                        and p.qual is not distinct from k.qual and p.with_check is not distinct from k.wcheck))) a
union all
-- 9. 잔액 뷰는 호출자 권한(RLS)으로 읽히고, 행사·증빙 열까지 담김
select 'ledger_view',
       coalesce((select reloptions from pg_catalog.pg_class where oid = 'public.ledger_entries'::pg_catalog.regclass)
                @> array['security_invoker=true'], false)
         and exists (select 1 from information_schema.columns
                     where table_schema = 'public' and table_name = 'ledger_entries' and column_name = 'event_id')
         and exists (select 1 from information_schema.columns
                     where table_schema = 'public' and table_name = 'ledger_entries' and column_name = 'duplicate_suspect'),
       null
union all
-- 10. Storage 정책 4개가 기대한 식 그대로(20261215_evidence_storage·20261234 또는 대시보드 입력). 다르면 실제 식을 보여 준다
select 'storage_policies', detail is null, detail
from (select string_agg(format('%s: %s', k.name, coalesce(
               (select format('[%s %s to %s] using %s check %s', p.permissive, p.cmd, p.roles::text,
                              coalesce(p.qual, '-'), coalesce(p.with_check, '-'))
                from pg_catalog.pg_policies p
                where p.schemaname = 'storage' and p.tablename = 'objects' and p.policyname = k.name), 'missing')),
             E'\n' order by k.name) as detail
      from storage_ok k
      where not exists (select 1 from pg_catalog.pg_policies p
                        where p.schemaname = 'storage' and p.tablename = 'objects' and p.policyname = k.name
                          and p.permissive = 'PERMISSIVE' and p.cmd = k.cmd and p.roles = '{authenticated}'
                          and p.qual is not distinct from k.qual and p.with_check is not distinct from k.wcheck)) a
union all
-- 10a. storage.objects RLS 켜짐 (꺼지면 위 정책이 있어도 적용되지 않는다)
select 'storage_rls_on',
       coalesce((select relrowsecurity from pg_catalog.pg_class where oid = 'storage.objects'::pg_catalog.regclass), false), null
union all
-- 10b. storage.objects에 목록 밖 정책이 없음 (있으면 버킷·명령·대상·식을 보고 분류)
select 'storage_no_other_policies', detail is null, detail
from (select string_agg(format('%s [%s %s to %s] using %s check %s', policyname, permissive, cmd, roles::text,
                               coalesce(qual, '-'), coalesce(with_check, '-')), E'\n' order by policyname) as detail
      from pg_catalog.pg_policies where schemaname = 'storage' and tablename = 'objects'
        and policyname not in (select name from storage_ok)) a
union all
-- 11. 지연 기준 일수: 모든 조직 1..14
select 'overdue_days', not exists (select 1 from public.organizations where overdue_days not between 1 and 14), null
union all
-- 12. 기본 항목: 조직마다 12개 이상
-- 기본 항목 12개 이상, 학생 납부를 연결할 '학생회비' 항목이 정확히 1개이고 숨기지 않음(숨기면 연결할 거래를 못 만듦)
select 'categories_seeded',
       not exists (select 1 from public.organizations o
                   where (select count(*) from public.categories c where c.org_id = o.id) < 12
                      or (select count(*) from public.categories c where c.org_id = o.id and c.student_fee) <> 1
                      or (select count(*) from public.categories c
                          where c.org_id = o.id and c.student_fee and not c.hidden
                            and c.kind = 'income' and c.name = '학생회비') <> 1
                      or (select count(*) from public.categories c where c.org_id = o.id and c.event_fee) <> 1
                      -- 참가자를 연결할 '행사 참가비'도 1개이고 숨기지 않음 (5-1 전에 숨겨 둔 조직이면 '다시 보이기' 요청 필요)
                      or (select count(*) from public.categories c
                          where c.org_id = o.id and c.event_fee and not c.hidden
                            and c.kind = 'income' and c.name = '행사 참가비') <> 1
                      -- 학생 환불을 연결할 '환불' 지출 항목도 1개이고 숨기지 않음 (5-2 전에 숨겨 둔 조직이면 '다시 보이기' 요청 필요)
                      or (select count(*) from public.categories c where c.org_id = o.id and c.student_refund) <> 1
                      or (select count(*) from public.categories c
                          where c.org_id = o.id and c.student_refund and not c.hidden
                            and c.kind = 'expense' and c.name = '환불') <> 1), null;
