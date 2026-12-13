# 학생회 장부 DB 보안 기준선

장부 DB의 권한 경계와, 그 경계를 지키는 테스트를 한곳에 정리한다. 새 RPC나 정책을 추가하는 PR은 이 문서, `verify/live_check.sql`의 허용 목록, 실패 경로 테스트, 변이 테스트를 함께 갱신한다.

## 원칙
- **쓰기는 security definer RPC 13개로만 한다.** 업무 테이블에는 쓰기 grant도 쓰기 정책도 없다. 직접 쓰기는 42501로 막힌다(`ledger_approval §3·§9`, `change_requests §9`, `evidence §9`).
- **읽기는 RLS SELECT 정책이 정한다.** 업무 테이블 13개에 SELECT 정책이 하나씩 있고, 정책은 `private` 헬퍼만 부른다(42P17 방지).
- **anon은 함수 하나도 실행하지 못한다.** public·private 전체가 대상이다(`security_baseline §1`, `live_check`의 `anon_execute_none`).
- **로그인했지만 사용자가 없는 세션**(`auth.uid()` = null)은 13개 RPC 모두에서 첫 가드에 막히고, 아무것도 쓰지 않는다(`security_baseline §2`).
- Security Advisor `authenticated_security_definer_function_executable`(0029)에 나오는 13건은 아래 표의 의도된 RPC다. 권한을 회수하지 않는다.
- `private` 스키마는 Data API에 노출하지 않는다. 그래도 정책과 `allowed_actions`가 호출자 권한으로 부르기 때문에 authenticated에 USAGE와 EXECUTE가 필요하다. 이렇게 열어 둔 헬퍼 11개는 아래 목록에 있다.

## 확인 방법
- 라이브: `supabase/verify/live_check.sql`. 읽기 전용이고 결과는 검사마다 1행이다. 실패했을 때의 분류 절차는 파일 머리말에 있다.
- 로컬: `supabase/tests/*_test.sql`을 임시 클러스터에서 돌린다(Engine CLAUDE.md의 "SQL 테스트" 참고). 각 파일이 `all checks passed`로 끝나면 통과다.
- 아래 표의 "테스트" 칸은 `파일 §절: 기대 오류`를 뜻한다. 파일 이름에서 `_test.sql`은 뺐다.

## 쓰기 RPC 13개 (security definer)
모든 RPC에 공통으로 적용되는 검사가 두 가지 있다.
- 세션 없는 호출 거부: `security_baseline §2`. 같은 인자를 맞는 임원이 넣으면 성공하는 것까지 대조한다.
- anon 거부(42501): `security_baseline §1`.

| RPC (Web `src/lib/db/ledger.ts`) | 확인하는 조건 | 테스트 |
|---|---|---|
| `save_draft` (`saveDraft`) | 열린 연도의 active 임원(`can_write_year`) | ledger_approval §9: 권한이 없습니다 |
| | 고칠 때: 내가 읽을 수 있는 행(`lock_transaction`)이고, 작성자이며 draft·rejected 상태 | 같은 헬퍼 `lock_transaction`: ledger_approval §1·§9, evidence §3: 거래를 찾을 수 없습니다 / ledger_approval §3: 작성자가 |
| | 수정본: 원본이 승인 건이고 작성자(물러났으면 그 연도 임원), 같은 종류, 열린 수정본 1개 | ledger_approval §6: 작성자, 같은 종류, transactions_one_open_revision |
| | 이월금: 총무만, 첫 해만, 연도당 1건 | ledger_approval §5: 총무만, one_carryover / §4: 첫 해 |
| | 날짜·항목·금액: 연도 기간, 전년도 정정, 종류에 맞는 항목, 1~1억 | ledger_approval §4 / change_requests §4: 항목을 고르세요 |
| | 행사: 같은 연도, 숨기지 않은 것 | change_requests §8: 이 연도의 행사를 고르세요 |
| `submit_transaction` (`submitTransaction`) | 읽을 수 있는 행 | ledger_approval §1: 거래를 찾을 수 없습니다 |
| | **작성자이고 draft·rejected** | **security_baseline §4**: 작성자가 임시저장·반려 상태에서만 |
| | 작성자 말고 확인할 임원이 있음 | ledger_approval §5b: 확인할 임원이 없습니다 |
| `sign_transaction` (`signTransaction`) | 읽을 수 있는 행 | ledger_approval §9: 거래를 찾을 수 없습니다 |
| | 낡은 화면 거부(`updated_at`) | ledger_approval §3: 거래 내용이 변경되었습니다 |
| | 그 단계의 차례(확인·승인·감사, 공석 대행, 견제) | ledger_approval §1·§2·§8·§10: 차례가 아닙니다 |
| | 중복 의심이면 확정 서명 거부(`sign_outcome`) | evidence §5·§8: 중복 의심을 해제해야 |
| `reject_transaction` (`rejectTransaction`) | 낡은 화면 거부, 사유 필수 | ledger_approval §3: 변경되었습니다, 반려 사유 |
| | **반려할 차례** | **security_baseline §4**: 지금 이 거래를 반려할 차례가 아닙니다 |
| `cancel_transaction` (`cancelTransaction`) | 읽을 수 있는 행(`lock_transaction`, 위와 같은 헬퍼) | ledger_approval §1 |
| | **작성자이고 승인 전** | **security_baseline §4**: 작성자가 승인 전에만 (남의 건, 승인된 내 건) |
| `request_void` (`requestVoid`) | 사유 필수, 이월금 불가 | ledger_approval §7: 취소 사유 / §5: 이월금은 취소할 수 없습니다 |
| | 원본 승인 건의 작성자(물러났으면 그 연도 임원), 쓰기 가능 연도(`can_revise`) | ledger_approval §6(같은 헬퍼, `save_draft` 수정본 경로), security_baseline §4 |
| `request_change` (`requestChange`) | 열린 연도의 active 임원 | change_requests §7: 권한이 없습니다 |
| | 대상이 같은 조직·연도 | change_requests §7: 이 조직의 항목을, 이 연도의 행사를 찾을 수 없습니다 |
| | 내용 검증(이름 길이·중복·같은 값·일수 1~14·종류) | change_requests §4·§5·§6 |
| | 작성자 말고 확인할 임원이 있음 | change_requests §7: 작성자 외에 확인할 임원이 없습니다 |
| `sign_request` (`signRequest`) | 읽을 수 있는 요청(`lock_request`) | change_requests §7(같은 헬퍼, `cancel_request`): 찾을 수 없습니다 |
| | 낡은 화면 거부, 차례 | change_requests §3: 새로고침 / §1·§2·§3: 차례가 아닙니다 |
| | 최종 승인 때 다시 검사 | change_requests §5: 이미 있는 행사입니다 |
| `reject_request` (`rejectRequest`) | 사유 필수 | change_requests §3: 반려 사유를 적어 주세요 |
| | **반려할 차례, 낡은 화면 거부** | **security_baseline §4**: 지금 이 요청을 반려할 차례가 아닙니다, 변경 요청이 바뀌었습니다 |
| `cancel_request` (`cancelRequest`) | 읽을 수 있는 요청, 작성자이고 결정 전 | change_requests §7: 찾을 수 없습니다 / §3: 작성자 |
| `reorder_categories` (`reorderCategories`) | 열린 연도의 active 임원(다른 조직·닫힌 연도·비임원 거부) | category_reorder §3: 권한이 없습니다 |
| | ids가 그 조직·종류의 항목 전체와 같음, 알려진 종류 | category_reorder §2·§4: 항목 목록이 바뀌었습니다 / §2: 알 수 없는 항목 종류 |
| `attach_evidence` (`attachEvidence`) | 경로가 `<내 uid>/evidence/<파일>`이거나 원본 증빙 이어받기, `..` 금지 | evidence §2: 내가 올린 증빙 파일만 |
| | 읽을 수 있는 행, 작성자이고 제출 전, 이월금 아님 | evidence §3: 거래를 찾을 수 없습니다, 제출 전, 이월금에는 |
| | 같은 증빙 거부(허용하면 의심 표시) | evidence §4: 이미 장부에 같은 증빙 |
| | 닫힌 연도 거부 | evidence §9: 권한이 없습니다 |
| `clear_duplicate` (`clearDuplicate`) | 작성자이고 승인 전, 낡은 화면 거부, 닫힌 연도 거부 | evidence §5: 작성자가 승인 전에만, 변경되었습니다 / §9 |

**굵게** 표시한 칸은 이 기준선 작업(2.5계단)에서 처음 테스트한 경계다. 각 조건을 지운 변이를 넣었을 때 기존 테스트는 모두 통과했고, `security_baseline_test`만 실패했다(아래 "변이 기록").

### NULL 비교 주의
`submit_transaction`·`cancel_transaction`·`attach_evidence` 등은 본문에서 `author_id <> auth.uid()`로 작성자를 확인한다. 세션이 없으면 이 비교가 NULL이 되어 거부하지 못한다. 지금은 모든 RPC가 이 비교 전에 `lock_transaction`·`lock_request`·`can_write_year`·`can_revise`를 거치고, 세션이 없으면 이 헬퍼들이 거부하기 때문에 안전하다. 이 순서는 `security_baseline §2`가 고정한다. 새 RPC도 행을 읽는 헬퍼나 쓰기 권한 헬퍼를 먼저 부른다.

## 읽기 RPC와 헬퍼 (authenticated 실행)
- public invoker 6개: `allowed_actions`·`my_inbox`·`request_actions`·`my_request_inbox`(호출자의 RLS로 읽음)와 영수증 RPC `save_receipt_with_items`·`update_receipt_with_items`(소유자 RLS).
- private 헬퍼 11개(정책·Storage 정책·`allowed_actions`가 부름): `is_org_member`·`can_read_year`·`shares_org_with`·`can_write_year`·`flow_step`·`caller_step`·`can_revise`·`has_open_revision`·`sign_outcome`·`can_read_evidence`·`is_attached_evidence`.
  - 모두 결과는 boolean이나 단계 이름뿐이다. 호출자 자신의 권한만 판정하며, 행 내용을 돌려주지 않는다.
- 운영자용·내부용 private 함수 12개는 authenticated도 실행하지 못한다. `seed_default_categories`, 잠금·적용 헬퍼, 트리거 함수 등이 여기에 해당한다.
- 정확한 호출 계약(인자 이름·기본값·반환형)은 `verify/live_check.sql`의 `allow` 목록이 원본이다.

## 감사 로그(`audit_log`) 읽기 범위
- 정책은 원본 행을 `exists`로 다시 읽는다. 그래서 원본 표의 RLS를 그대로 따른다(`transactions`·`categories`·`events`, 그 밖은 false).
  - 다른 조직과 멤버십이 없는 사용자는 세 표 모두 0행이다: `security_baseline §3`.
- 남의 미제출 초안 기록은 0행이다: `ledger_approval §1`, `security_baseline §3`.
- **의도된 동작: 거래를 제출하면, 그 연도를 읽는 임원은 초안 시절 기록(`old_row` 포함)까지 본다.** 승인자가 거래가 어떻게 만들어졌는지 확인할 수 있게 하기 위해서다. `security_baseline §3`이 이 동작을 고정한다. 학생 개인정보가 들어오는 3계단 학생 표는 남길 열을 최소화한다(계획의 3계단 결정).
- 수정·삭제·직접 쓰기는 거부된다: `ledger_approval §9`(수정하거나 삭제할 수 없습니다, 42501).

## 변이 기록
변이는 해당 PR 설명에 기록한다(#22 21개, #23 30개, #24 5개, #25 23개, 모두 테스트가 잡음; #23의 1개는 동등 변이). 이 기준선 PR에서 확인한 변이는 다음과 같다.

| 변이 | 잡은 테스트 |
|---|---|
| `cancel_transaction` 작성자 조건 제거 | security_baseline §4 (기존 테스트는 통과) |
| `cancel_transaction` 승인 전 조건 제거 | security_baseline §4 (기존 통과) |
| `submit_transaction` 작성자 조건 제거 | security_baseline §4 (기존 통과) |
| `reject_transaction` 차례 검사 제거 | security_baseline §4 (기존 통과) |
| `reject_request` 차례 검사 제거 | security_baseline §4 (기존 통과) |
| `reject_request` 낡은 화면 검사 제거 | security_baseline §4 (기존 통과) |
| `can_revise` 작성자 조건 제거 | security_baseline §4, ledger_approval |
| `can_write_year`가 세션 없을 때 누구나 허용 | security_baseline §2 |
| `lock_transaction`의 읽기·쓰기 가드 제거(작성자 비교만 남김) | security_baseline §2 |
| `lock_request`의 읽기·쓰기 가드 제거 | security_baseline §2 |
| `audit_log` 정책: 거래·항목·행사 분기를 각각 `true`로 | security_baseline §3 (분기마다) |
| `audit_log` 정책: 제출 뒤 다른 임원에게 초안 시절 기록 숨김 | security_baseline §3 |
| anon에 public RPC 또는 private 헬퍼 실행 권한 부여 | security_baseline §1 |

`live_check.sql` 변이(로컬, 모두 해당 행이 false): anon 권한 부여, PUBLIC 권한 부여, ACL NULL인 새 함수, 기본 권한으로 생긴 새 public 함수, definer의 search_path 변경·제거, authenticated 권한 회수, 오버로드 추가, 인자 기본값 변경, 테이블 권한 PUBLIC 경유 부여(TRUNCATE)·뷰 anon 조회, 열 하나만 anon 조회 부여, Storage 정책 식 NULL·조건 부정 뒤집기·대상 역할에 anon 추가, 목록 밖 Storage 정책 추가, 한 표의 정책을 지우고 다른 표에 정책 추가, 업무 테이블에 쓰기 정책 추가, authenticated의 SELECT 회수, storage.objects RLS 끄기. 확장 함수는 `ext=<이름>`으로 분류되어 나온다.

## 새 RPC를 추가할 때
1. 행을 읽는 헬퍼(`lock_*`)나 `can_write_year`를 먼저 부르고, `revoke all ... from public, anon` 뒤 `grant execute ... to authenticated`를 둔다. definer는 `set search_path = ''`.
2. `verify/live_check.sql`의 `allow` 목록에 호출 계약 문자열을 넣는다.
3. 조건마다 실패 경로 테스트를 쓰고, 그 조건을 지운 변이가 테스트를 실패시키는지 확인한다.
4. `security_baseline §2`의 세션 없는 호출 표에 추가한다(13 → n, 검사 개수 갱신).
5. 이 문서의 표를 갱신한다.

## 새 테이블을 추가할 때
Supabase 기본 권한(`default_acl` 행) 때문에 public의 새 테이블에는 anon·authenticated 전체 권한이 붙는다(2026-12-13 라이브 확인). 같은 마이그레이션에서 `revoke`하고, `verify/live_check.sql`의 `t` 목록에 넣는다. 목록에 없는 표는 `tables_rls_on`·`policies_one_select_each`·`table_grants`가 보지 않는다.
