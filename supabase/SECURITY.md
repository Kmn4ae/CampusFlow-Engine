# 학생회 장부 DB 보안 기준선

장부 DB의 권한 경계와, 그 경계를 지키는 테스트를 한곳에 정리한다. 새 RPC나 정책을 추가하는 PR은 이 문서, `verify/live_check.sql`의 허용 목록, 실패 경로 테스트, 변이 테스트를 함께 갱신한다.

## 원칙
- **쓰기는 security definer RPC 43개와 승인된 변경 요청으로만 한다.** 업무 테이블에는 쓰기 grant도 쓰기 정책도 없다. 직접 쓰기는 42501로 막힌다(`ledger_approval §3·§9`, `change_requests §9`, `evidence §9`, `students_fees §7`, `bank_rows §4`, `event_fees §3·§8`, `refund_engine §9`, `fiscal_year_close §1`, `public_settlement §1`, `budgets §1`, `officer_invites §2`, `membership_governance §1`, `handover_acknowledgements §1`). 예외는 카탈로그 3개 표(조직 RLS, 아래 "카탈로그 조직 격리")뿐이다.
- **읽기는 RLS SELECT 정책이 정한다.** 업무 테이블 30개에 SELECT 정책이 하나씩 있고, 정책은 `private` 헬퍼만 부른다(42P17 방지).
- **anon이 실행할 수 있는 함수는 `get_public_settlement(p_share_slug text)` 하나뿐이다.** 나머지 public·private 전체는 막혀 있다(`security_baseline §1`: 나머지는 42501, 이 하나는 호출해 NULL을 확인하고 anon 실행 가능 함수가 정확히 1개임을 센다, `live_check`의 `anon_execute_none` + `anon_ok` 예외 목록). 이유와 범위는 아래 "공개 결산" 절.
- **로그인했지만 사용자가 없는 세션**(`auth.uid()` = null)은 43개 RPC 모두에서 첫 가드에 막히고, 아무것도 쓰지 않는다(`security_baseline §2`).
- Security Advisor `authenticated_security_definer_function_executable`(0029)에 나올 것으로 예상하는 49건(라이브 적용 전 계산)은 아래 표의 의도된 RPC(쓰기 43개 + 초대 미리보기 1개 + 초대 관리자 조회 1개 + 운영자 조직 목록 1개 + 마감 준비 상태 조회 1개 + 공개 결산 읽기 1개 + 예산 집행 조회 1개)다. 공개 결산 읽기는 anon 쪽 경고(0028 `anon_security_definer_function_executable`)에도 1건 나온다. 의도된 예외다. 권한을 회수하지 않는다.
- `private` 스키마는 Data API에 노출하지 않는다. 그래도 정책과 `allowed_actions`가 호출자 권한으로 부르기 때문에 authenticated에 USAGE와 EXECUTE가 필요하다. 이렇게 열어 둔 헬퍼 16개는 아래 목록에 있다.

## 확인 방법
- 라이브: `supabase/verify/live_check.sql`. 읽기 전용이고 결과는 검사마다 1행이다. 실패했을 때의 분류 절차는 파일 머리말에 있다.
- 로컬: `supabase/tests/*_test.sql`을 임시 클러스터에서 돌린다(Engine CLAUDE.md의 "SQL 테스트" 참고). 각 파일이 `all checks passed`로 끝나면 통과다.
- 아래 표의 "테스트" 칸은 `파일 §절: 기대 오류`를 뜻한다. 파일 이름에서 `_test.sql`은 뺐다.

## 쓰기 RPC 43개 (security definer)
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
| | 고친 행이 '학생회비' 수입이 아니면 학생 연결을 지움(종류·항목 변경 모두) | students_fees §5: changing the category / kind drops the links |
| `submit_transaction` (`submitTransaction`) | 읽을 수 있는 행 | ledger_approval §1: 거래를 찾을 수 없습니다 |
| | **작성자이고 draft·rejected** | **security_baseline §4**: 작성자가 임시저장·반려 상태에서만 |
| | 작성자 말고 확인할 임원이 있음 | ledger_approval §5b: 확인할 임원이 없습니다 |
| | 학생 연결이 있으면: '학생회비' 수입이고 연결 합 ≤ 금액 | students_fees §5: 학생회비 항목의 수입 거래에만, 합이 거래 금액보다 큽니다 |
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
| | 회비 기준·학생 입학년도·과거 납부: 범위, 같은 조직 학생, 같은 값, 목록 중복·1~5000명, 근거 종류, 학생 요청은 정해진 키만(이름 등 거부) | students_fees §4 |
| | '학생회비' 항목 숨김 거부(요청 때와 승인 때) | students_fees §4: 학생회비 항목은 숨길 수 없습니다 |
| | 작성자 말고 확인할 임원이 있음 | change_requests §7: 작성자 외에 확인할 임원이 없습니다 |
| `sign_request` (`signRequest`) | 읽을 수 있는 요청(`lock_request`) | change_requests §7(같은 헬퍼, `cancel_request`): 찾을 수 없습니다 |
| | 낡은 화면 거부, 차례 | change_requests §3: 새로고침 / §1·§2·§3: 차례가 아닙니다 |
| | 최종 승인 때 다시 검사 | change_requests §5: 이미 있는 행사입니다 |
| `reject_request` (`rejectRequest`) | 사유 필수 | change_requests §3: 반려 사유를 적어 주세요 |
| | **반려할 차례, 낡은 화면 거부** | **security_baseline §4**: 지금 이 요청을 반려할 차례가 아닙니다, 변경 요청이 바뀌었습니다 |
| `cancel_request` (`cancelRequest`) | 읽을 수 있는 요청, 작성자이고 결정 전 | change_requests §7: 찾을 수 없습니다 / §3: 작성자 |
| `reorder_categories` (`reorderCategories`) | 열린 연도의 active 임원(다른 조직·닫힌 연도·비임원 거부) | category_reorder §3: 권한이 없습니다 |
| | 항목 행을 id 순서로 `for no key update` 잠금: 순서 변경끼리는 차례로 처리되고, 예산 저장(예산 항목의 외래 키가 항목 행에 거는 key-share 잠금)과는 서로 기다리지 않는다(20261228 전에는 교착) | concurrency §1·§2 |
| | ids가 그 조직·종류의 항목 전체와 같음, 알려진 종류 | category_reorder §2·§4: 항목 목록이 바뀌었습니다 / §2: 알 수 없는 항목 종류 |
| `attach_evidence` (`attachEvidence`) | 경로가 `<내 uid>/evidence/<파일>`이거나 원본 증빙 이어받기, `..` 금지 | evidence §2: 내가 올린 증빙 파일만 |
| `attach_evidence` (환불 항목) | 학생 환불 거래에는 일반 증빙을 붙일 수 없음(추가 증빙으로만). 떼기(빈 경로)는 가능. 환불 항목으로 바뀐 행·이어받은 증빙은 트리거 `blank_refund_evidence`가 비움 | refund_engine §6(거부)·§9(트리거), 변이: 거부 제거·트리거 제거·카테고리 변경 무시 |
| | 읽을 수 있는 행, 작성자이고 제출 전, 이월금 아님 | evidence §3: 거래를 찾을 수 없습니다, 제출 전, 이월금에는 |
| | 같은 증빙 거부(허용하면 의심 표시) | evidence §4: 이미 장부에 같은 증빙 |
| | 닫힌 연도 거부 | evidence §9: 권한이 없습니다 |
| `clear_duplicate` (`clearDuplicate`) | 작성자이고 승인 전, 낡은 화면 거부, 닫힌 연도 거부 | evidence §5: 작성자가 승인 전에만, 변경되었습니다 / §9 |
| `import_roster` (Web 3계단 PR) | 그 조직의 열린 연도 active 임원(차기·지난 임원·다른 조직·비임원 거부) | students_fees §1: 학생 명단을 고칠 권한이 없습니다 |
| | 1~5000행(빈 목록으로 전원 unknown 방지), 학번 숫자 4~15자리, 이름 1~50자 문자열, 상태 5종, 입학년도 2000~2100(새 학번만, 이미 있는 학생은 입학년도를 다시 읽지 않음), 학번 중복 | students_fees §1: 줄 번호가 든 오류(값은 넣지 않음) |
| | 병합: 새 학번 추가, 이름·상태 갱신(입학년도는 요청으로만), 빠진 재학·휴학만 unknown, 아무것도 지우지 않음, 같은 파일 재반영 무변경 | students_fees §1 |
| | 조직 단위 잠금(동시 반영은 마지막 파일 기준), 권한 확인은 잠금 뒤 | 수동 동시성 확인(PR 설명) |
| `update_student` (Web 3계단 PR) | 명단을 읽을 수 있는 학생(`can_read_roster`), 열린 연도 임원, 낡은 화면 거부, 이름·상태 검증 | students_fees §3: 학생을 찾을 수 없습니다, 권한이 없습니다, 바뀌었습니다 |
| `set_payment_links` (Web 3계단 PR) | 읽을 수 있는 행(`lock_transaction`), 작성자이고 draft·rejected | students_fees §5: 거래를 찾을 수 없습니다, 작성자가 제출 전 |
| | '학생회비' 수입의 기록 행만(취소 요청 행 거부, 제출 때도 재검사), 같은 조직 학생, 학생 중복 없음, 금액 1~1억 정수, 100명까지, 합 ≤ 거래 금액, `[]`는 지움·NULL 거부 | students_fees §5 |
| `import_bank_rows` (Web 4-1 PR) | 그 조직의 열린 연도 active 임원(차기·지난 임원·다른 조직·비임원·세션 없음 거부), 권한 확인은 조직 잠금 뒤 | bank_rows §4: 가져올 권한이 없습니다 / security_baseline §2 |
| | 1~5000건, 줄마다 객체·허용된 7개 키만·거래일시 형식(`YYYY-MM-DD HH:MM:SS`)·금액 정수 12자리 이하·출금과 입금 중 하나만 0보다 큼·문자열 길이(적요 30, 보낸분·송금메모 100). 오류는 줄 번호만(값은 넣지 않음) | bank_rows §2 |
| | **잔액 연쇄**: `잔액(i) = 잔액(i-1) − 출금(i) + 입금(i)`이고 시간이 거꾸로 가지 않음(어긋나면 파일 전체 거부) | bank_rows §2: 잔액이 앞줄과 이어지지 않거나 |
| | **이어짐 검사**: 저장된 내역이 있고 겹치는 행이 없는데 저장된 잔액에서 이어지지도, 저장된 내역으로 이어지지도 않으면 거부(`p_allow_gap`으로 허용) | bank_rows §3 |
| | 이미 있는 행(시각·금액·잔액·파일 안 순번 같음)은 건너뜀(같은 초의 입금·출금·입금처럼 같아 보이는 행도 순번으로 모두 저장), 시각은 한국 시간으로 저장, 없는 날짜(02-30)와 `p_allow_gap = NULL`도 거부 | bank_rows §1b·§2·§3 |
| `link_bank_row` (Web 4-1 PR) | 명단을 읽을 수 있는 임원이 본 은행 행, 그 거래의 연도에 쓸 수 있는 임원(`can_write_year`), 같은 조직 | bank_rows §5: 은행 내역을 찾을 수 없습니다, 거래를 찾을 수 없습니다. 잠금 순서는 거래(`for share`) → 은행 행(`for update`): 거래 상태·금액 변경 트리거 `release_bank_links`도 같은 순서 |
| 거래 반려·취소·대체·무효·금액·종류 변경 (트리거 `release_bank_links`) | 그 거래와 짝이던 은행 행의 `transaction_id`를 비움(수정본이 승인돼 원본이 대체돼도 옮기지 않고 풀기만, 임원이 새 거래와 다시 짝지음) | bank_rows §7: 반려·취소·무효·대체 각각, 변이: 트리거 제거·상태 하나씩 제거 |
| | 제출된 기록 행만(초안·반려·취소·대체·취소 요청 행 거부), 출금 = 지출·입금 = 수입, 금액 같음 | bank_rows §5: 제출된 거래만, 방향과 금액이 같은 거래만 |
| | 거래 하나에 은행 행 하나(unique). 이미 다른 거래와 짝인 은행 행은 거부(`20261235`, 먼저 `unlink_bank_row`), 같은 짝을 다시 부르면 그대로이고 기록도 남지 않음 | bank_rows §5: 이미 다른 은행 내역과 연결, 이미 다른 거래와 연결된 / concurrency §6: 두 임원이 동시에 |
| `unlink_bank_row` (Web 4-1 PR) | 은행 행을 읽을 수 있고 그 조직의 열린 연도 임원, 이미 비어 있으면 그대로 | bank_rows §5: 고칠 권한이 없습니다 / 찾을 수 없습니다 |
| `add_event_participants` (Web 5-1 PR) | 행사 연도의 열린 연도 active 임원(`can_write_year`, 없는 행사도 같은 오류), 숨긴 행사 거부 | event_fees §2: 참가자를 고칠 권한이 없습니다, 숨긴 행사 |
| | 1~500명, 구분 3종, 학생은 같은 조직 명단에서·그 밖은 1~50자 이름, 오류는 줄 번호만, 이미 있는 사람(같은 학생, 같은 구분·이름)은 건너뜀 | event_fees §2: 1~500명, 번째 줄 |
| `remove_event_participant` (Web 5-1 PR) | 열린 연도 임원, 취소되지 않은 거래에 연결이 있으면 거부(대체·무효 거래 포함), 행 잠금으로 동시 연결과 직렬화 | event_fees §6: 권한이 없습니다, 납부가 연결된 |
| `set_event_payments` (Web 5-1 PR) | 읽을 수 있는 행(`lock_transaction`), 작성자이고 draft·rejected(`[]`로 지울 때도), 배열이 아니거나 NULL이면 거부, 100명까지 | event_fees §4: 거래를 찾을 수 없습니다, 작성자가 제출 전, 100명 |
| | '행사 참가비' 수입의 기록 행만, 참가자마다 1원~1억 원 정수·중복 없음, **전원**이 그 거래 행사의 참가자(같은 조직, share 잠금), 합 ≤ 거래 금액 | event_fees §4·§5: 참가자별 금액, 두 번, 등록된 참가자, 합이 거래 금액 |
| | `save_draft`는 종류·항목·행사가 어긋나면 연결을 지우고, `submit_transaction`은 모든 연결과 합을 다시 검사. 제출 뒤에는 연결·금액이 바뀌지 않아 승인 단계는 따로 검사하지 않음 | event_fees §4: 합이 거래 금액, 그 행사의 참가자, 고칠 수 있습니다 |
| `set_refund_link` (Web 5-2 PR) | 읽을 수 있는 행(`lock_transaction`), 작성자이고 draft·rejected(제거할 때도). **`p_link`가 NULL 또는 JSON null이면 연결을 지운다**(`set_payment_links`와 달리 NULL을 거부하지 않음) | refund_engine §4: 거래를 찾을 수 없습니다, 작성자가 제출 전 |
| | '환불' 지출의 기록 행만, 허용된 키만·학생 번호·사유 4종·학기 0~20·환불율 0~1(소수 3자리)·계산액 0~1억·공제 항목 20개까지(이름 1~30자·수량·단가)·계산 기록은 평평한 객체(숫자·참거짓·요율 배열과 짧은 `reason`·`entry_type` 문자열만, 20키까지, 키는 a-z와 _). 오류는 무엇이 틀렸는지만 말하고 값은 넣지 않음 | refund_engine §4: 항목이 올바르지 않습니다 외 |
| | 같은 조직 학생, 세칙 번호는 '지금 적용 중인 최신 세칙'일 때만, 계산액과 거래 금액이 다르면 비어 있지 않은 `reason` 필요, **금액 ≤ 그 학생의 순납부액**(학생 행 잠금, 아래) | refund_engine §4: 사유를 적어 주세요, 순납부액 |
| `add_transaction_evidence` (Web 5-2 PR) | 읽을 수 있는 행, 작성자이고 draft·rejected, 경로 `<내 uid>/evidence/<파일>`(`..` 금지)이거나 바뀌는 원본 거래의 추가 증빙 경로, 이름 50자·해시 1~128자, 같은 경로 두 번 거부, 거래 잠금 아래 10개까지 | refund_engine §8 |
| `remove_transaction_evidence` (Web 5-2 PR) | 증빙의 거래를 읽을 수 있고 작성자이며 draft·rejected | refund_engine §8 |
| `request_fiscal_year_close` (6-1 Web PR) | 총무 자리(`seat_holder(year, 'confirm')`, 부학회장 대행 없음; 연도 행 잠금 앞뒤에서 확인), 연도 `open`, 연도당 요청 하나, 진행 중 거래·변경 요청 0건, 마감 잔액 0~1억, 경고가 있으면 메모(≤500자), 통장 잔액 ≥ 0. **요청이 커밋되면 그 연도의 모든 쓰기가 동결된다**(`can_write_year`) | fiscal_year_close §3~§5, §9·§10: 총무만 요청할 수 있습니다 / 진행 중인 거래 / 마감 잔액은 / 마감 메모(소명) / 이미 마감을 요청했거나 / 열려 있는 연도만. 동결: security_baseline §2b. 잠금 뒤 자리 확인: concurrency §4 |
| `cancel_fiscal_year_close` (6-1 Web PR) | 요청자(아직 임원일 때) 또는 학회장 자리(없으면 부학회장), 진행 중인 요청만. `can_write_year`를 부르지 않고 상태를 바꿔 같은 트랜잭션에서 동결을 푼다 | fiscal_year_close §6·§10: 철회할 권한이 없습니다 / 진행 중인 마감 요청만 철회, 철회 뒤 쓰기 가능(security_baseline §2b) |
| `approve_fiscal_year_close` (6-1 Web PR) | 학회장 자리(없으면 부학회장), 요청자가 아닌 사람, 진행 중인 요청과 `open` 연도. **같은 트랜잭션에서 하드 블록과 마감 잔액을 다시 검사**하고 연도를 `closed`로(영구). 행 잠금 순서 연도 → 요청 | fiscal_year_close §7·§9·§10: 승인할 권한이 없습니다 / 직접 승인할 수 없습니다 / 처리할 항목이 생겼습니다 / 마감 잔액이 달라졌습니다 |
| `prepare_next_fiscal_year` (6-1 Web PR) | 조직의 가장 최근 `open`·`closed` 연도의 학회장 자리(없으면 부학회장). `pending` 연도만 만들고 이미 있으면 그 번호를 돌려준다. `can_write_year`를 부르지 않아 동결과 무관 | fiscal_year_close §5·§8·§9·§10: 학회장이 준비할 수 있습니다 |
| `open_next_fiscal_year` (6-1 Web PR) | 마감된 앞 연도의 학회장 자리(없으면 부학회장), 다음 연도 `pending`, 앞 연도 `closed`와 확정된 마감 요청. 같은 트랜잭션에서 연도를 열고 승인된 이월 거래와 서명(`자동 이월`)을 만든다 | fiscal_year_close §8~§10: 마감된 연도의 학회장이 열 수 있습니다 / 앞 연도의 마감이 확정되어야 / 준비 중인 연도만 |
| `publish_settlement_snapshot` (6-2A) | 로그인, 그 연도의 활성 임원이면서 역할에 `can_confirm`·`can_approve`·`can_proxy_approve` 중 하나(자리 첫 보유자가 아니라 **그 역할의 활성 임원 누구나**), 연도 `open` 또는 `closed`(`pending` 불가), 기간 시작 ≤ 끝이고 회계연도 안, 제목 1~100자(앞뒤 공백 제거), 기한은 지금보다 뒤. **마감 동결 중에도 허용**(아래 "공개 결산" 절) | public_settlement §2: 결산 공개는 총무·학회장·부학회장만 / 열려 있거나 마감된 연도만 / 기간의 시작일이 / 결산 기간은 회계연도 안 / 제목은 1~100자 / 공개 기한은. 동결 중 허용: security_baseline §2b·public_settlement §3 |
| `upsert_budget_draft` (6-3A) | 로그인, 그 연도의 활성 임원이면서 역할에 `can_confirm`·`can_approve`·`can_proxy_approve` 중 하나, 연도 `open`이고 마감 요청(동결) 없음(`can_write_year`). 연도 행 잠금 앞뒤에서 역할을 확인하고, **잠금 뒤에 동결을 본다.** 제목 1~100자, 메모 ≤1000자, 항목 목록 ≤500개: 각 항목은 **이 조직의 숨기지 않은 지출 항목**, 행사는 **이 연도의 숨기지 않은 행사**, 금액은 0~1000억 정수, 근거 ≤500자, 알 수 없는 칸 거부, 같은 (항목, 행사) 중복 거부(행사 없음도 하나). 오류는 줄 번호만 | budgets §2: 예산 편성은 총무·학회장·부학회장만 / 이 연도 예산은 지금 편성할 수 없습니다(닫힘·준비 중·동결) / 제목은 1~100자 / 메모는 1000자 / 목록이어야 / 500개까지 / 알 수 없는 칸 / 항목 번호 / 행사 번호 / 금액은 0 이상의 정수 / 1000억원까지 / 산출 근거 / 이 조직의 항목이 아닙니다 / 지출 항목만 / 숨긴 항목 / 이 연도의 행사가 아닙니다 / 숨긴 행사 / 같은 항목·행사. 실패한 호출은 아무것도 남기지 않음(footprint). 잠금 뒤 역할 확인: concurrency §4 |
| `approve_budget` (6-3A) | 로그인, **학회장 자리**(`approve` 좌석 첫 보유자, 비면 `proxy` 좌석 = 부학회장; 본인이 쓴 초안도 승인 가능; 연도 행 잠금 앞뒤에서 확인), 연도 `open`이고 동결 없음, 대상은 `draft`이고 항목이 1개 이상. **없는 id와 권한 없음은 같은 오류.** `p_expected_updated_at`을 주면 그 뒤에 고친 초안은 거부(생략하면 검사 안 함). 같은 트랜잭션에서 이전 `approved`를 `superseded`로 | budgets §3: 예산 승인은 학회장(공석이면 부학회장)만 / 지금 승인할 수 없습니다 / 임시 예산만 / 예산 내용이 변경되었습니다 / 항목이 없는 예산은. 동결: security_baseline §2b. 잠금 뒤 자리 확인: concurrency §3 |
| `revoke_settlement_snapshot` (6-2A) | 로그인, 그 연도의 활성 임원 중 확인·승인·대행 권한 역할이거나 발행자 본인(아직 활성 임원일 때). **없는 id와 권한 없음은 같은 오류**(존재 유추 차단). 한 번만(이미 폐기면 거부), 같은 트랜잭션에서 즉시 효력 | public_settlement §7: 이 공개 결산을 폐기할 권한이 없습니다 / 이미 폐기된 |
| `create_officer_invite` (7-1) | 로그인, **초대 관리자**(`private.invite_manager`: 열린 연도는 그 연도의 학회장 자리(없으면 부학회장), **둘 다 비었을 때만** 직전 연도의 같은 자리; 준비 중 연도는 직전 `open`·`closed` 연도의 같은 자리; 닫힌 연도는 없음. 직전 연도가 대신할 때 **그 연도에서 해임된 사람은 건너뛴다**). 연도 행 잠금 앞뒤에서 확인. 그 연도에 마감 요청(동결) 없음, 이메일 형식·254자 이하(앞뒤 공백 제거·소문자), 같은 조직 역할, 비어 있는 역할, 대기 초대 없음(만료된 것은 취소하고 새로 발급) | officer_invites §1·§7: 초대할 권한이 없습니다 / 이메일 형식 / 이 조직의 역할이 아닙니다 / 이미 담당 임원 / 이미 대기 중 / 마감 요청 중. 해임된 사람 제외: membership_governance §7 |
| `cancel_officer_invite` (7-1) | 로그인, 초대 관리자 **또는** 만든 사람(그 연도를 관리하는 연도의 활성 임원일 때: 열린 연도는 그 연도, 준비 중은 직전 연도). 없는 id와 권한 없음은 같은 오류. 대기 중인 것만. 동결 중에도 가능 | officer_invites §5·§7: 취소할 수 있는 초대가 없습니다 / 대기 중인 초대만 |
| `accept_officer_invite` (7-1) | 로그인, 토큰 해시 일치 **그리고** `auth.users`의 확인된 이메일 = 초대 이메일(하나라도 아니면 '사용할 수 없는 초대입니다' 하나). 그 뒤 연도 → 초대 순 잠금: 대기 중, 만료 전, 연도 `open`·`pending`, 동결 없음, **만든 사람이 지금도 그 연도의 초대 관리자**, 역할 비어 있음, **그 연도에 이미 맡은 역할 없음**, 프로필이 없으면 이름 1~30자 | officer_invites §4: 각 메시지. 동시 실행은 PR 설명 |
| `resign_membership` (7-2) | 로그인, **본인의 활성 멤버십**(남의 것·없는 id·이미 회수된 것은 같은 오류), 연도 `open`·`pending`, 마감 요청(동결) 없음, 사유 1~500자(앞뒤 공백 제거). 연도 행 잠금 뒤 다시 확인. **그 연도에 활성 임원이 남아야 하고, 이 사직 때문에 후임을 초대할 사람(`invite_manager`)이 없어지면 안 된다** | membership_governance §2·§6: 내 직책이 없습니다 / 사유는 1~500자 / 마지막 남은 임원은 / 후임을 초대할 사람이 없습니다 / 마감된 연도 / 마감 요청 중. 동시 사직: concurrency §4 |
| `request_membership_removal` (7-2) | 로그인, 대상과 **같은 연도의 활성 임원**(없는 id도 같은 오류), 대상은 활성이고 본인이 아님, 연도 `open`·`pending`, 동결 없음, 그 연도의 활성 임원이 **사람 수로 3명 이상**(겸직은 한 명), 사유 1~500자, 같은 멤버십에 진행 중인 요청 없음 | membership_governance §3·§6: 이 연도의 임원만 / 본인의 해임은 / 이미 물러난 / 3명 이상일 때만 / 사유는 / 이미 진행 중인 |
| `cancel_membership_removal` (7-2) | 로그인, 그 연도의 활성 임원이면서 **요청자 본인**. 요청자가 더는 임원이 아닐 때만(운영자가 회수한 경우) 대상자를 뺀 다른 임원도 가능. **대상자는 항상 불가.** 없는 id와 권한 없음은 같은 오류. 진행 중인 것만. 아무의 자리도 바꾸지 않으므로 동결 중에도, 마감된 연도에서도 가능 | membership_governance §4·§6: 철회할 수 있는 해임 요청이 없습니다 / 진행 중인 해임 요청만 철회 |
| `approve_membership_removal` (7-2) | 로그인, 같은 연도의 활성 임원이면서 요청자도 대상자도 아닌 사람, 연도 `open`·`pending`, 동결 없음, 진행 중인 요청, **요청자가 지금도 그 연도 임원**, 대상 멤버십이 아직 활성. 연도 행 잠금 뒤 모두 다시 확인하고, 한 트랜잭션에서 요청 승인과 멤버십 회수를 함께 한다 | membership_governance §5·§6: 이 연도의 임원만 / 요청한 사람과 대상자가 아닌 / 진행 중인 해임 요청만 승인 / 요청한 사람이 물러나 / 이미 물러난. 동시 실행: concurrency §4 |
| `acknowledge_handover` (7-3) | 로그인, 마감 기록의 연도 **바로 다음 연도의 활성 임원**(없는 id·다음 연도 없음·다른 조직·직전 연도만의 임원·물러난 임원은 같은 오류), 다음 연도 `pending`·`open`, 마감 기록이 `closed`, 메모 300자 이하(빈 값 허용), 아직 확인하지 않음. 다음 연도 행 잠금 앞뒤에서 임원인지 확인. 동결 중에도 가능 | handover_acknowledgements §3·§4: 다음 연도의 임원만 / 이미 마감된 연도 / 마감이 확정된 연도만 / 300자까지 / 이미 인계를 확인. 동시 실행: concurrency §5 |
| `create_organization` (20261236) | 로그인, **운영자**(`private.operators`). 조직 이름 1~50자, 영문 식별자(소문자·숫자·붙임표, 50자 이하, 아직 쓰지 않은 것), 첫 회계연도는 작년·올해·내년(한국 시각), 시작 월 1~12, 역할 이름 세 개(승인·대행·확인)는 1~20자이고 서로 다름, 승인 자리를 맡을 사람은 **확인된 이메일로 로그인한 적이 있는 계정**, 프로필이 없으면 이름 1~30자(있으면 적은 이름을 무시하고 저장된 이름을 유지). 모두 앞뒤 공백 제거. 하나라도 어긋나면 아무것도 남지 않는다 | operator_organizations §2: 조직을 추가할 권한이 없습니다 / §3: 조직 이름은 / 영문 식별자는 / 첫 회계연도는 / 회계연도 시작 월은 / 역할 이름은 / 역할 이름 세 개는 / 이 이메일로 로그인한 계정이 없습니다 / 이름은 1~30자. §7: 이미 쓰고 있는 영문 식별자입니다 |

**굵게** 표시한 칸은 이 기준선 작업(2.5계단)에서 처음 테스트한 경계다. 3계단 RPC(`import_roster`·`update_student`·`set_payment_links`)와 추가 조건은 처음부터 `students_fees_test`와 변이 테스트를 함께 둔다. 각 조건을 지운 변이를 넣었을 때 기존 테스트는 모두 통과했고, `security_baseline_test`만 실패했다(아래 "변이 기록").

### NULL 비교 주의
`submit_transaction`·`cancel_transaction`·`attach_evidence` 등은 본문에서 `author_id <> auth.uid()`로 작성자를 확인한다. 세션이 없으면 이 비교가 NULL이 되어 거부하지 못한다. 지금은 모든 RPC가 이 비교 전에 `lock_transaction`·`lock_request`·`can_write_year`·`can_revise`를 거치고, 세션이 없으면 이 헬퍼들이 거부하기 때문에 안전하다. 이 순서는 `security_baseline §2`가 고정한다. 새 RPC도 행을 읽는 헬퍼나 쓰기 권한 헬퍼를 먼저 부른다.

## 읽기 RPC와 헬퍼 (authenticated 실행)
- public invoker 6개: `allowed_actions`·`my_inbox`·`request_actions`·`my_request_inbox`(호출자의 RLS로 읽음)와 영수증 RPC `save_receipt_with_items`·`update_receipt_with_items`(표의 쓰기 권한이 없어 로그인 사용자가 부르면 42501, 데스크톱의 secret key만 씀).
- private 헬퍼 16개(정책·Storage 정책·`allowed_actions`가 부름): `is_org_member`·`can_read_year`·`shares_org_with`·`can_write_year`·`flow_step`·`caller_step`·`can_revise`·`has_open_revision`·`sign_outcome`·`can_read_evidence`·`is_attached_evidence`·`can_read_roster`와 인자 없는 집합 헬퍼 `my_org_ids`·`my_readable_year_ids`·`my_roster_org_ids`(20261221).
  - 결과는 boolean·단계 이름, 또는 호출자 자신이 읽을 수 있는 조직·연도 번호 집합뿐이다. 호출자 자신의 권한만 판정하며, 행 내용을 돌려주지 않는다.
  - **집합 헬퍼 4개는 정책 전용이다**(`my_handover_year_ids`는 초대·이름 정책용). 정책이 `col in (select private.my_*_ids())`로 쓰면 행마다 `security definer` 함수를 부르지 않고 문장당 한 번만 계산한다(InitPlan). 각각 같은 이름의 스칼라 헬퍼의 집합 형태이고(`my_org_ids` = `is_org_member`, `my_readable_year_ids` = `can_read_year`, `my_roster_org_ids` = `can_read_roster`) 접근 범위는 같다: `security_baseline §9`가 모든 사용자에 대해 두 형태가 같음을 확인한다. 쓰기 RPC·`shares_org_with`·Storage의 조회·갱신·삭제 정책은 스칼라 헬퍼를 그대로 부르고, Storage의 추가 정책은 `my_roster_org_ids`를 쓴다.
- 운영자용·내부용 private 함수 43개는 authenticated도 실행하지 못한다. `seed_default_categories`, 잠금·적용 헬퍼, 트리거 함수 등이 여기에 해당한다.
- 정확한 호출 계약(인자 이름·기본값·반환형)은 `verify/live_check.sql`의 `allow` 목록이 원본이다.

## 학생 명단 읽기 범위 (3계단)
- `students`·`student_payments`는 `can_read_roster(org)` = 그 조직 open·pending 연도의 active 임원만 읽는다. 지난 임원(닫힌 연도만 가진 사람)·물러난 임원·다른 조직·비임원은 0행이다: `students_fees §2·§5·§8`.
- `cohort_fees`는 개인정보가 아니어서 조직 임원(`is_org_member`)이 읽는다.
- 남의 미제출 초안에 걸린 학생 연결은 그 초안처럼 숨는다(정책이 거래를 `exists`로 다시 읽음): `students_fees §5`.
- DB에는 학번·이름·학적 상태·입학년도만 둔다. 엑셀의 다른 열은 브라우저에서 버린다.
- 명단 오류 메시지에는 줄 번호만 넣는다(값이 서버 로그에 남지 않게).
- 변경 요청(`change_requests`)은 연도 단위 읽기(`can_read_year`)다. 다만 학생 관련 요청(`student_cohort`·`legacy_payments`·`student_entry_type`)은 명단 열람(`can_read_roster`)도 만족해야 읽는다. 그래서 연도가 닫히면 지난 임원은 이 요청과 그 서명·반려 사유(`request_signoffs`는 요청 `exists`로 따라감)를 못 본다: `students_fees §9`. 그래도 요청 내용에는 **내부 번호(`student_id`)·금액·근거만** 넣고 학번·이름은 넣지 않는다. `check_request`가 세 kind(`cohort_fee` 포함) 모두 정해진 키 밖의 값을 거부하고, 메모는 문자열만 받는다. 명단을 못 읽는 사람에게 내부 번호는 누구인지 알 수 없는 값이다(Web은 `학생 #id`로 표시). 과거 납부 요청의 메모(`note`)에도 학생 이름을 적지 않도록 화면에서 안내한다.

## 은행 거래내역 (4-1)
- `bank_rows`는 명단과 같은 범위(`can_read_roster`)만 읽는다(출금 행도 같음: 보낸분·송금메모에 이름이 들어옴): `bank_rows §4`.
- DB에는 거래일시·적요·보낸분/받는분·송금메모·출금/입금액·잔액만 둔다. 계좌번호·거래점·PDF·파일 이름은 저장하지 않는다(API가 파싱 직후 버림).
- 행은 지우거나 고치지 않는다(삭제·truncate 트리거). 바뀌는 것은 거래 연결(`transaction_id`)뿐이고, 그 변경만 `audit_log`에 남는다. 이때 보낸분·송금메모는 로그에 넣지 않는다: `bank_rows §6`.
- 가져오기는 행마다 로그를 남기지 않는다(`imported_by`·`imported_at`이 행에 있음).

## 행사 참가비 (5-1)
- `event_participants`·`event_payments`는 명단과 같은 범위(`can_read_roster`)만 읽는다. 남의 미제출 초안에 걸린 연결은 초안처럼 숨는다: `event_fees §3·§4`.
- 참가비 구분은 학생(학생회비 납부)·학생(미납)·교수·외부 4종이다. 어느 학생이 납부했는지는 여기 저장하지 않고 화면이 회비 기록으로 판단한다. `event_payments`는 거래×참가자별 금액이다(1건 송금으로 여러 명 납부).
- `event_fees`(행사별 참가비)는 개인정보가 아니어서 조직 임원(`is_org_member`)이 읽고, 승인된 변경 요청 `event_fee`로만 바뀐다. 요청 내용은 행사 번호·구분·금액뿐이다: `event_fees §1`.
- **참가자 이름은 감사 로그에 남기지 않는다**(`name` 열을 뺀다). 참가자 오류 메시지에는 줄 번호만 넣는다: `event_fees §2·§7`.

## 학생 환불과 다중 증빙 (5-2)
- 환불은 '환불' 지출 거래에 학생을 붙인 것이다(`student_refunds`, 거래당 1행). **환불 자체의 상태는 없다**: 연결된 거래가 승인된 기록(`approved`·`record`)일 때만 환불로 센다. 취소 요청(void) 행은 연결도 요구도 없다.
- **순납부액** = 과거 납부(음수 조정 포함) + 승인된 학생회비 입금 연결 − 승인된 환불. 연결할 때(`set_refund_link`)·제출할 때·**최종 승인 직전**(`sign_transaction`)에 학생 행을 잠그고 본다. 같은 학생의 두 환불이 각각 한도 안이어도 둘 다 승인될 수는 없다: `refund_engine §7`, 동시 실행 확인은 PR 설명. 수정본은 바꾸는 원본의 환불을 빼고 계산한다. 잠금 순서는 거래 → 학생으로 모든 경로가 같다.
- 이 마이그레이션 전에 이미 올라간 '환불' 거래는 학생 연결이 없다. 승인 대기 중인 것은 **최종 승인 때 거부**된다(반려 → 학생 연결 → 다시 제출): `refund_engine §7c`. 이미 승인된 것은 순납부액에 잡히지 않는다(과거 환불을 소급해 연결하지 않음). 적용 전에 '환불' 항목의 진행 중 거래를 점검한다.
- 제출할 때 `set_refund_link`의 계산액·사유 규칙을 다시 본다(연결 뒤 금액을 바꾼 경우): `refund_engine §6`.
- ~~알려진 빈틈 2~~ (20261220에서 닫음): 환불 거래에는 일반 증빙(`evidence_path`)을 붙일 수 없다(`attach_evidence` 거부 + 트리거). 일반 증빙은 `can_read_year`로 지난 임원도 읽기 때문이다. 단, 이 마이그레이션 전에 이미 일반 증빙이 붙은 환불 거래가 있는지는 라이브에서 `select count(*) from public.transactions t join public.categories c on c.id = t.category_id where c.student_refund and t.evidence_path <> ''`로 확인해야 한다(있으면 처리 방법을 따로 정함). Storage 객체 존재 확인은 2계단 결정대로 하지 않는다.
- 알려진 빈틈(`shortcut:` 주석): 환불 뒤에 학생회비 입금을 무효화하거나(승인과 동시에 일어나는 경우 포함) 과거 납부를 음수로 조정하면 순납부액이 음수가 될 수 있다. 막지 않는다.
- `student_refunds`·`transaction_evidences`는 명단과 같은 범위(`can_read_roster`)만 읽고, 남의 미제출 초안은 초안처럼 숨는다. 통장 사본·학적 변동 확인서는 영수증보다 민감해서 지난 임원은 연도를 읽을 수 있어도 못 본다. Storage의 `can_read_evidence`도 같은 범위로 추가 증빙 경로를 판정한다: `refund_engine §8·§9`.
- `fee_policies`(연도별 환불 세칙)는 개인정보가 아니어서 조직 임원이 읽는다. 승인된 변경 요청 `fee_policy`로만 새 **버전**이 생기고, 행은 고치거나 지우지 않는다(트리거). 적용 중인 세칙 = 가장 최근 연도의 최신 버전: `refund_engine §3`.
- 입학 구분(`students.entry_type`, 요율표를 고름)은 금액에 영향을 주므로 변경 요청 `student_entry_type`으로만 바꾼다. 요청은 명단 열람 범위(`can_read_roster`)만 읽는다.
- 감사 로그에는 계산 기록의 `reason`(조정 사유 자유 입력)과 추가 증빙의 `label`을 남기지 않는다: `refund_engine §9`.

## 증빙 올리기와 옛 영수증 표 (`20261233_receipts_read_only.sql`·`20261234_storage_upload_officers.sql`)
- **올리기**: `receipt-images` 버킷에는 자기 폴더(`<uid>/…`)에, 열린·준비 중 연도의 활성 임원만 새 파일을 올린다(`private.my_roster_org_ids`, 명단 읽기와 같은 사람들). 마감한 연도에만 자리가 있는 사람·물러난 사람·자리가 없는 계정은 42501이다: `evidence §10`.
- 기존 파일 위에 올리는 것(upsert)도 먼저 INSERT 조건을 통과해야 하므로 같은 규칙이다. 조회·갱신·삭제 조건은 바꾸지 않았다. 자리를 잃은 사람도 자기가 올린 파일은 보고, 거래에 붙지 않은 것은 지울 수 있다: `evidence §7·§10`.
- `storage.objects`의 소유자는 `supabase_storage_admin`이라 SQL Editor가 거부할 수 있다. 그때는 `20261234` 머리말의 식을 Dashboard > Storage > Policies에 넣고 `live_check`의 `storage_policies`로 확인한다.
- **옛 영수증 표**(`receipts`·`receipt_items`): 로그인 사용자는 자기 행을 읽기만 한다. 쓰는 화면과 API가 없어졌고, 데스크톱·배치는 secret key로 쓴다: `security_baseline §10`, `live_check`의 `legacy_tables`. 1210의 쓰기 정책은 남아 있지만 표 권한이 없어 효력이 없다. 1220을 다시 돌리면 쓰기 권한이 되살아나므로 돌리지 않는다.

## 감사 로그(`audit_log`) 읽기 범위
- `audit_log.transaction_id`(20261221)는 `student_payments`·`event_payments`·`student_refunds`·`transaction_evidences` 행의 거래 번호를 새 행(없으면 옛 행)에서 읽는 **생성 열**이다. 이 로그는 수정할 수 없어서 UPDATE 백필 대신 생성 열을 쓴다. 읽기 정책은 이 열로 거래를 `exists` 확인하고(값이 없는 과거 납부 로그는 예전처럼 거래 없이 허용), 인덱스 `audit_log_transaction_id`가 거래별 연결 이력 조회를 받친다. 정책의 조직 판정은 기록된 행의 `org_id`를 `my_roster_org_ids()`와 비교한다. 의미는 20261219와 같다.
- 정책은 원본 행을 `exists`로 다시 읽는다. 그래서 원본 표의 RLS를 그대로 따른다(`transactions`·`categories`·`events`·`students`·`cohort_fees`·`event_fees`·`fee_policies`, `bank_rows`는 명단 열람 범위, 그 밖은 false).
  - `student_payments`는 초안 연결이 지워질 수 있어서, 기록된 행 자체의 조직·거래로 판정한다(`can_read_roster` + 거래 `exists`).
  - `student_refunds`·`transaction_evidences`도 `event_payments`처럼 기록된 행의 조직·거래로 판정한다(`can_read_roster` + 거래 `exists`).
  - `event_payments`도 같다. `event_participants`는 뺀 참가자의 기록이 남도록 기록된 행의 조직으로만 판정한다(`can_read_roster`): `event_fees §7·§9`.
  - 다른 조직과 멤버십이 없는 사용자는 세 표 모두 0행이다: `security_baseline §3`.
- 남의 미제출 초안 기록은 0행이다: `ledger_approval §1`, `security_baseline §3`.
- **의도된 동작: 거래를 제출하면, 그 연도를 읽는 임원은 초안 시절 기록(`old_row` 포함)까지 본다.** 승인자가 거래가 어떻게 만들어졌는지 확인할 수 있게 하기 위해서다. `security_baseline §3`이 이 동작을 고정한다. - **학생 이름은 기록하지 않는다.** `students` 로그는 `name`을 빼고, 바뀌었을 때만 `"name": "변경됨"`을 남긴다: `students_fees §6`.
- 수정·삭제·직접 쓰기는 거부된다: `ledger_approval §9`(수정하거나 삭제할 수 없습니다, 42501). 초안 학생 연결의 삭제는 `op = 'DELETE'`로 남는다.

## 공개 결산 (6-2A, `20261224_settlement_public_view.sql`)
- **anon 100% 차단 원칙을 지키면서 학우에게 결산을 보이는 방법**: 업무 테이블은 anon에게 계속 닫혀 있다. 학우가 보는 것은 임원이 발행할 때 DB 안에서 미리 마스킹해 얼려 둔 복사본(`public_settlement_snapshots`: `summary_json`·`masked_ledger_json`)이다. anon이 실행할 수 있는 함수는 `get_public_settlement(slug)` 하나이고, 이 함수는 slug 일치 + 폐기 안 됨 + 만료 안 됨인 1건의 json만 돌려준다. **없음·폐기·만료·형식 오류는 모두 NULL**이라 slug가 존재하는지 알 수 없다. 내부 id·발행자·조직·연도 id는 응답에 없다: `public_settlement §5·§6`.
- **slug**는 `replace(gen_random_uuid()::text, '-', '')`(32자 hex, 122비트). 형식은 CHECK로 고정한다(`pgcrypto`·`gen_random_bytes` 의존 없음). 알려진 한계: 호출 횟수 제한과 연도당 발행 수 제한은 없다(122비트라 추측은 현실적이지 않고, 막으려면 Supabase 쪽 rate limit이 필요하다).
- **마스킹은 발행 RPC 안에서, Excel 공개용(`engine/settlement_export.py`)·Web `lib/settlement.ts`와 같은 규칙으로 한다**: 승인된 `record` 행만, 같은 날은 수입 먼저, 전년도 정정은 `max(occurred_on, 연도 시작일)` 하나의 날짜로 기초·기간에 한 번만, 수입 행 거래처와 학생 돈 항목(학생회비·환불·행사 참가비) 행의 거래처는 비우고 적요는 항목 이름으로 바꾼다. **복사하지 않는 것**: `memo`·증빙 경로·학생·납부·환불·은행 행·사용자·조직·연도·거래 id. 장부 행과 요약의 모든 숫자는 한 SQL 문에서 나와 서로 어긋나지 않는다: `public_settlement §4·§5`(숫자·순서·잔액을 정확히 비교, 기대 json은 테스트에 적혀 있음, 응답 전체에서 이름·메모·경로·id 문자열 검색).
- **표는 바뀌지 않는다**: `revoked_at`·`revoked_by`를 한 번 채우는 갱신 외에는 트리거가 막고(`guard_settlement_snapshot`), 삭제·TRUNCATE는 `forbid_change`가 막는다. authenticated도 직접 쓰기는 42501, anon은 표 조회조차 42501: `public_settlement §1`. 읽기는 `my_readable_year_ids()` 정책 하나(그 연도 또는 이후 연도 임원): `§8`.
- **감사**: `audit_log.row_id`가 bigint라 uuid 키는 기존 `write_audit_log()`를 쓸 수 없다. 표에 bigint `seq`를 두고 전용 트리거 함수 `private.write_snapshot_audit()`가 `seq`를 `row_id`로 기록한다. 로그에는 두 json 본문을 넣지 않는다. 읽기 정책은 `seq`로 원본 행을 따라간다: `public_settlement §8`.
- **마감 동결 중 발행·폐기를 허용한 근거**: 발행은 장부에 쓰지 않고(승인된 행을 읽어 복사만 한다), 동결 중에는 승인된 행이 바뀔 수 없어서 복사본이 낡을 일이 없다. 마감 확정된 연도의 공식 결산을 공개하는 것이 이 기능의 주 용도이기도 하다. 폐기는 반대로 잘못 공개한 것을 즉시 거두는 안전 장치라 동결과 무관해야 한다. 동결 뒤 정정이 생기면(다음 연도의 전년도 정정) 새 복사본을 발행해야 하고 옛 복사본은 폐기·만료 전까지 발행 당시 그대로다.

## 예산 (6-3A, `20261225_budgets.sql`)
- **읽기**: `budgets`·`budget_lines`는 `my_readable_year_ids()` 정책 하나로 읽는다(그 연도 또는 이후 연도 임원, **임시 예산 포함**). 이전 연도 임원·다른 조직은 0행, anon은 표 조회조차 42501, 직접 쓰기·TRUNCATE도 42501: `budgets §1·§5`. 변경 이력은 원본 행을 따라간다(`audit_log` 정책에 두 분기): `budgets §5`.
- **쓰기 경계**: 편성은 확인·승인·대행 권한 역할(총무·학회장·부학회장)의 활성 임원, 승인은 학회장 자리(공석이면 부학회장) **한 명**이고 본인이 쓴 초안도 승인할 수 있다(2026-12-21 결정: 예산은 돈이 나가는 행위가 아니라 기준선이고 모든 버전이 이력에 남는다). 둘 다 `can_write_year`를 통과해야 하므로 마감 요청 동결 중에는 막힌다: `security_baseline §2b`.
- **불변성**: 승인·대체된 예산과 그 항목은 트리거가 막는다(승인됨 → 대체됨 한 번만, 그때 다른 열은 그대로). 임시 예산의 항목만 통째로 바뀌고(삭제 후 삽입, UPDATE는 항상 거부) 예산 행 삭제·TRUNCATE는 항상 거부: `budgets §1`. **알려진 한계(`shortcut:` 주석)**: 임시 예산의 항목 삭제(교체)는 감사 로그에 남지 않는다(`write_audit_log()`는 `new.id`를 기록하는데 삭제에는 없다). 승인본은 불변이고 삽입이 기록되므로 승인된 내용은 모두 추적된다.
- **집행률** `get_budget_execution`은 호출자의 `can_read_year`를 확인한 뒤 definer로 승인·진행 중인 `expense`·`record` 거래의 금액 합만 돌려준다(행·거래 번호·작성자는 응답에 없다). 결재 진행액은 음수일 수 있다(수정본이 원본보다 작을 때, 다른 항목으로 옮길 때): `budgets §4`가 모든 매칭 규칙을 정확한 숫자로 확인한다.
- **승인 화면 보호**: `approve_budget`의 `p_expected_updated_at`은 선택이다. 화면이 보낸 시각이 지금 값과 다르면(그 사이 초안이 고쳐짐) 거부한다. 생략하면 검사하지 않으므로 Web은 항상 보내야 한다.
- 동시 쓰기: 두 RPC 모두 연도 행을 `for no key update`로 잠근 뒤(마감 요청의 `for update`가 이를 기다린다) 동결·권한을 다시 본다. 같은 연도의 편성과 승인은 서로 직렬화된다. 승인은 잠금 뒤에 학회장 자리도 다시 본다: 기다리는 사이 초대를 수락한 새 학회장이 취임했으면 부학회장의 대행 승인은 거부된다(`concurrency §3`). 편성도 잠금 뒤에 역할을 다시 본다(20261229): 기다리는 사이 총무 자리를 내려놓은 겸직 임원의 저장은 거부되고, 다른 자리를 내려놓았으면 저장된다(`concurrency §4`). 초안 저장은 `clock_timestamp()`로 `updated_at`을 갱신해 한 트랜잭션 안의 연속 저장도 낡은 승인 토큰을 거부한다.

## 임원 초대 (7-1, `20261227_officer_invites.sql`)
- **토큰**: `gen_random_uuid()` 두 개를 이은 64자 hex(244비트). DB와 감사 로그에는 SHA-256(`token_hash`)만 남고, 원문은 `create_officer_invite` 응답에 한 번 나간다. 24시간, 1회용.
- **표**: `officer_invites`는 `pending → accepted|cancelled` 한 번만 바뀌고(`guard_officer_invite`), 삭제·TRUNCATE·직접 쓰기는 거부: `officer_invites §2`. 초대받은 이메일은 표에 남고 지워지지 않는다(읽기 = 아래 범위의 임원).
- **읽기**: 그 연도 또는 이후 연도 임원(`my_readable_year_ids`), 그리고 `my_handover_year_ids`(준비 중인 다음 연도 → 직전 연도의 활성 임원 전원; 학회장·부학회장이 모두 빈 열린 연도 → 직전 연도의 초대 관리자 한 사람). 뒤 경우에 열리는 것은 **초대 행과 수락자 이름뿐**이고 연도·멤버십·장부는 닫혀 있다: `officer_invites §6·§7`.
- **감사**: 전용 트리거 `private.write_officer_invite_audit()`가 `target_email`을 뺀다(감사 로그는 지울 수 없다). `memberships`도 이제 감사 대상이다(20261227 이후의 추가·변경, 운영자 작업 포함). 두 표 모두 로그 읽기는 원본 행을 따라간다.
- **preview**는 쓰기가 없고, 링크 자체를 쓸 수 없는 경우(없는 토큰·만료·취소·사용됨·다른/미확인 이메일·닫힌 연도·만든 사람의 권한 상실)에 같은 `NULL`을 돌려준다: `officer_invites §3`. 동결·이미 채워진 역할·본인의 겸직은 preview에서는 보이고 accept가 거부한다.
- **관리자 조회**(`get_year_invite_manager(연도)`, `20261232_invite_manager_rpc.sql`): 쓰기가 없고, `private.invite_manager`의 답을 그 연도를 읽는 사람(`can_read_year`)과 `my_handover_year_ids`에 드는 직전 연도 임원에게만 준다. 나머지(다른 조직·물러난 사람·세션 없음·없는 연도)는 모두 관리자가 없는 연도와 같은 `NULL`이다: `officer_invites §6·§7`, `membership_governance §7`, `security_baseline §2`. 다음 연도의 해임 기록은 직전 연도 임원에게 보이지 않지만, 학회장이 현직인데 부학회장이 관리자라는 답에서 학회장이 다음 연도에서 해임됐음을 알 수 있다. 초대할 차례가 넘어온 것을 알리는 것이 목적이므로 의도된 공개다.
- **발급자 권한**: 수락·preview 때 `invite_manager(연도) = created_by`를 다시 본다. 만든 사람이 회수되거나 자리가 바뀌거나 대행이 끝나면 남은 링크는 거부된다(행은 `pending`으로 남고, 현재 관리자가 취소한 뒤 다시 발급). 24시간 안에 같은 사람이 권한을 되찾으면 다시 유효하다: `officer_invites §5·§7`.
- **겸직**: 초대 수락만 같은 연도의 두 번째 역할을 거부한다. 운영자 등록(겸직 허용)은 그대로다.
- **계정만 있고 임원이 아닌 사람**: 영수증 OCR·사진 변환·은행 PDF API는 활성 임원에게만 답한다(`api/auth.py`의 `require_active_officer`, 본문을 읽기 전에 403). 가입을 열기 전에 필요하다고 적었던 FastAPI의 멤버십 검사가 이것이다. FastAPI만 지키고, DB와 Storage는 각자의 정책을 따른다. 확인된 임원만 30초 기억하므로 자리를 잃은 사람은 최대 30초 더 쓸 수 있다. 열린·준비 중 연도의 자리만 센다(`private.my_roster_org_ids`와 같은 사람들). 마감해도 멤버십은 `active`로 남으므로 연도 상태를 함께 묻는다: `tests/test_api_officer_gate.py`, `tests/test_api_security.py`, `org_year_membership`의 `check_gate`.
- 알려진 한계: 계정이 없는 사람은 수락할 수 없다. 호출 횟수 제한은 없다(244비트).

## 임원 사직·해임 (7-2, `20261229_membership_governance.sql`)
- **해임은 두 사람이 한다**: 한 임원이 요청하고 다른 임원이 승인한다. 요청자·승인자·대상자는 서로 다른 세 사람이고(표의 CHECK와 RPC 둘 다), 승인할 때 세 사람이 모두 현직인지 본다. 그래서 승인 때 3명을 다시 세지 않는다. 임원이 4명 이상이어도 두 사람이면 된다: `membership_governance §1·§5`.
- **물러나는 사람과 함께 닫히는 요청**(`private.end_membership` 한 곳): 그 자리에 대한 진행 중인 요청과, 그 사람이 낸 진행 중인 요청(그 연도에 다른 자리가 남아 있으면 유지). 요청자가 사직한 뒤 남은 한 사람이 혼자 승인하는 경우를 막는다. 이때 `cancelled_by`는 그 일을 한 사람(사직한 본인 또는 해임을 승인한 사람)이다: `§2·§5`, `concurrency §4`.
- **고립 방지는 사직에만 있다**: 마지막 임원의 사직과, 후임을 초대할 사람이 없어지는 사직을 거부한다. 해임에는 적용하지 않는다(적용하면 부학회장 자리를 비워 둔 학회장을 해임할 수 없다). 해임 뒤 초대할 사람이 없으면 운영자가 등록한다: `§2·§5`.
- **해임된 사람은 그 연도의 초대를 관리하지 않는다**: 연임 학회장이 해임된 뒤 직전 연도(또는 현재 연도) 학회장 자격으로 자신을 다시 초대하는 길을 `private.invite_manager`가 막는다. 다음 순서인 부학회장에게 넘어가고, 없으면 아무도 없다. 스스로 사직한 사람은 해당하지 않는다: `§7`.
- **자리 단위**: 사직·해임은 멤버십 하나에 대한 것이다. 겸직이면 다른 자리는 남는다.
- **동결**: 사직·요청·승인은 연도 행을 `for no key update`로 잠근 뒤 마감 요청을 본다(마감 요청·승인의 `for update`와 서로 기다린다). 이유는 그 연도의 활성 임원에게만 말한다. 마감 때까지 남은 요청은 승인할 수 없고 철회만 된다: `§6`, `concurrency §4`.
- **읽기**: 그 연도 또는 이후 연도 임원(`my_readable_year_ids`). 물러난 사람은 그 연도나 이후 연도에 다른 활성 자리가 없으면 그 연도를 더 읽지 못하고, 자신의 해임 기록도 보지 못한다: `§8`.
- **사유는 지워지지 않는다**: `membership_removals.reason`, `memberships.revoked_reason`, 감사 로그에 남고 이후 연도 임원도 읽는다. 화면에서 민감한 개인정보를 적지 않도록 안내해야 한다.
- 알려진 한계: 해임 요청에는 만료가 없다. 총무가 대상자면 마감을 요청해 승인을 미룰 수 있다(학회장 자리가 마감 요청을 철회하면 풀린다). 준비 중 연도의 유일한 임원도 사직할 수 없다(직전 연도 학회장이 다른 임원을 먼저 초대해야 한다). 초대 관리자가 해임된 사람을 같은 연도에 다시 초대하는 것은 막지 않으며, 해임 전에 그 사람 앞으로 만든 초대도 만료 전이면 유효하다(필요하면 취소한다).

## 인수인계 확인 (7-3, `20261230_handover_acknowledgements.sql`)
- **막지 않는 확인이다**: 차기 연도 임원이 마감된 직전 연도를 넘겨받았다고 한 번 남긴다. `open_next_fiscal_year`를 비롯해 어떤 함수도 이 기록을 보지 않는다: `handover_acknowledgements §5`.
- **사람 단위, 한 번**: 마감 기록과 사람마다 한 줄이다(`unique (closing_id, user_id)`). 겸직이어도 한 번이고, 두 연도에 걸쳐 연임한 사람도 확인한다. 고치거나 지울 수 없고, 물러난 뒤에도 남는다: `§1·§4`.
- **동결 중에도 된다**(2026-12-23 결정): 장부도 자리도 바꾸지 않는다. 차기 연도가 마감되면 그때부터 거부한다. 차기 연도 행을 `for no key update`로 잠근 뒤 자격과 연도 상태를 다시 보므로, 사직·해임·마감과 겹치면 먼저 끝난 쪽을 따른다: `§3·§5`, `concurrency §5`.
- **읽기**: 마감된 연도와 그 이후 연도의 임원. 정책의 두 조건 중 뒤쪽(차기 연도)은 앞쪽에 포함된다(차기 연도를 읽는 사람은 그 앞 연도도 읽는다): `§6`.
- **이름만 열린다**: `private.shares_org_with`가 "내가 읽는 연도의 인계를 확인한 사람"의 이름을 더한다. 직전 연도 임원에게 차기 연도의 `memberships`·`fiscal_years`는 여전히 보이지 않으므로, 확인한 사람의 역할과 아직 확인하지 않은 사람 수는 알 수 없다: `§6`.
- 메모는 지워지지 않고 이후 연도 임원도 읽는다(감사 로그 포함). 화면에서 민감한 개인정보를 적지 않도록 안내해야 한다.
- 알려진 한계: 앱의 마감 기록 없이 운영자가 닫은 연도는 확인할 수 없다.

## 운영자와 조직 추가 (`20261236_operator_organizations.sql`)
- **운영자**는 `private.operators`에 든 계정이다. 이 표는 SQL Editor에서만 바꾼다(`supabase/register_operator.sql`). 쓰는 함수가 없고, API 역할은 권한이 없어 읽지도 못한다: `operator_organizations §1·§2`, `live_check`의 `operators_closed`. 계정을 지우면 함께 빠진다: `§9`. RLS는 켜져 있고 정책은 없어서 Security Advisor에 `rls_enabled_no_policy`(INFO)가 1건 나올 수 있다. 의도한 상태다.
- **운영자여도 다른 조직의 장부·은행 내역·학생 명단·임원 명단은 볼 수 없다.** 어떤 정책도 `private.operators`를 보지 않는다. 읽는 것은 `operator_organizations()`가 돌려주는 조직 번호·이름·영문 식별자·연도·승인 역할의 이름과 맡은 사람 이름뿐이다: `§6`이 값 전체와 표 13개의 0행을 확인한다. 운영자가 아니면 NULL이다.
- **초대 권한도 없다.** 새 조직의 첫 승인 자리만 만들 때 정하고, 나머지 두 자리는 그 사람이 앱에서 초대한다: `§5·§6`. 자리가 비어 초대할 사람이 없어진 조직은 지금처럼 SQL로 등록한다.
- **역할 이름은 조직마다 다르다.** 권한 판정은 모두 역할의 권한 표시(`can_approve`·`can_proxy_approve`·`can_confirm`)로 하고 이름을 비교하지 않는다. 다만 오류 문구 일부는 '총무'·'학회장'·'부학회장'이라고 적는다(마감·다음 연도·공개 결산·예산·이월금 함수). 화면은 권한이 없는 사람에게 그 버튼을 보이지 않는다.
- 알려진 한계: 역할 이름·영문 식별자·시작 월은 앱에서 바꿀 수 없고 조직을 지울 수도 없다. 승인 자리를 잘못 등록했으면 SQL로 고친다.

## 연도 마감과 동결 (6-1)
- `fiscal_year_closings`(요청 이력)는 `my_readable_year_ids()` 정책 하나로만 읽고(그 연도 또는 이후 연도 임원), 쓰기 grant가 없다. 요청은 삭제할 수 없고(`forbid_change`), 결정된 요청(`closed`·`cancelled`)과 요청의 내용(잔액·경고 스냅샷)은 트리거가 바꾸지 못하게 한다. 연도당 `requested`·`closed` 요청은 부분 고유 인덱스로 하나, 승인자는 요청자와 다른 사람이어야 한다(CHECK): `fiscal_year_close §1·§6·§7`.
- **동결은 `can_write_year`의 조건 하나다.** 거래·증빙·변경 요청·항목 순서·명단·학생 수정·은행 가져오기와 연결·행사 참가자 쓰기 RPC가 모두 이 함수로 끝나므로(직접 또는 `lock_*` 경유) 한 곳에서 막힌다. 연도 상태 값은 새로 만들지 않았다(`closing`을 넣으면 명단 읽기 정책·open 하나만 허용하는 인덱스·`y.status = 'open'` 검사가 깨진다). 27개 쓰기 RPC(28개 호출)가 모두 동결 중 거부되고 철회 뒤 같은 호출이 성공하는 것을 `security_baseline §2b`가 확인한다. 거부는 이유를 말한다: 장부·명단·은행·참가자 쓰기는 권한 오류를 내기 직전에 `private.refuse_if_frozen(연도)`를 불러 "마감 요청 중에는 장부를 바꿀 수 없습니다"로, 예산 RPC 2개는 자기 문구로 답한다. 임원 초대(7-1)와 사직·해임(7-2)은 장부 쓰기가 아니라서 이 함수 대신 각자 마감 요청을 확인한다. 이 이유는 그 연도의 활성 임원에게만 알린다. 다른 조직·차기 임원·회수된 임원은 평소와 같은 거부를 받아 남의 마감 여부를 알 수 없다(같은 §2b).
- 마감 검사(`private.year_close_checks`) 하나를 준비 상태 조회·요청·승인이 함께 쓴다. 개수만 돌려주고 행은 돌려주지 않는다(남의 초안은 보이지 않음). 막는 것(CHK-01 진행 중 거래·초안·반려, CHK-02 진행 중 변경 요청, CHK-06 마감 잔액)과 소명이 필요한 것(CHK-03 증빙 없는 승인 지출, CHK-04 중복 의심·미연결 은행 행, CHK-05 통장 잔액 차이)은 마이그레이션 머리말에 있다. 그 해 활성 멤버십이 없는 작성자의 초안·반려는 아무도 치울 수 없어서 세지 않는다.
- 마지막 은행 행(CHK-05)은 마지막 시각의 행 중 뒤따르는 행이 없는(잔액 연쇄의 끝) 행이다. 20261222 이전에 가져온 행은 같은 초에서 id가 금액 순이라 id로 고르면 틀린다. 같은 초의 +X/-X 순환은 연쇄 끝이 없어 `id desc`로 돌아간다(1222 이후 가져온 행에는 맞다, `shortcut:` 주석).
- 동시 쓰기: 요청·승인은 연도 행을 `for update`로 잠가서, 아직 커밋하지 않은 쓰기(외래 키가 연도 행에 거는 key-share 잠금)를 기다린 뒤 검사한다. 알려진 틈(`shortcut:` 주석): `can_write_year`를 통과했지만 아직 INSERT 전인 쓰기는 기다리지 않는다. 요청 중에 그런 쓰기가 들어오면 승인 때 다시 검사로 걸러지지만, 승인 뒤에 들어오면 닫힌 연도에 남는다. 막으려면 모든 쓰기 RPC가 연도를 먼저 잠가야 한다. 연도 마감의 이월 잔액이 0 미만이거나 1억 초과이면 요청이 거부된다(`transactions.amount` 범위).
- 로컬 스텁에는 기본 권한이 없어서 "authenticated에 쓰기 grant", "private 헬퍼에 authenticated 실행 권한", "definer의 `search_path` 제거"는 `live_check`가 잡는다(`authenticated_allowlist`·`table_grants`·`definer_empty_search_path`). 명시적 grant를 넣은 변이로 테스트도 확인했다.

## 카탈로그 조직 격리 (6-3B-2, `20261226_org_scoped_catalog.sql`)
- `catalog_merchants`·`catalog_items`·`catalog_aliases`의 `org_id`: null = 전역 시드(그 전부터 있던 행), 값 = 그 조직의 카탈로그.
- **읽기**: 전역 시드 + 내가 멤버였던 조직의 행(`my_org_ids`, 지난 임원 포함). **쓰기**: 열린·인계 대기 연도의 활성 임원이 자기 조직 행만(`my_roster_org_ids`). 전역 시드는 authenticated 누구도 쓰지 못하고, 행을 null이나 다른 조직으로 옮길 수도 없다: `org_scoped_catalog §2·§3`. anon·TRUNCATE는 42501.
- API는 호출자 JWT로 카탈로그를 읽기만 한다. `SUPABASE_SECRET_KEY`를 읽지 않는다. 저장·학습 경로(`/receipts/batch`·`/receipts/confirm`)는 없앴다.
- secret key는 RLS를 우회하므로 데스크톱·배치 저장소는 `org_id`가 없으면 전역 시드만 읽고 아무것도 쓰지 않는다.
- 조직 임원은 자기 조직 카탈로그의 행을 직접 고칠 수 있다(변경 요청·감사 로그 없음). 카탈로그는 OCR 제안용이고 장부 값이 아니다.
- `org_id`가 있는 조직은 삭제할 수 없다(외래 키). 1210·1220을 다시 돌리면 열린 읽기 정책이 살아나거나 쓰기 권한이 회수되므로 돌리지 않는다.

## 변이 기록
변이는 해당 PR 설명에 기록한다(#22 21개, #23 30개, #24 5개, #25 23개, 모두 테스트가 잡음; #23의 1개는 동등 변이); 6-3A 예산 134개: 처음 8개가 살아남아 테스트 1건(수입 원본의 지출 수정본)을 보강한 뒤 127개 검출, 나머지 7개는 로컬에서 동등). 이 기준선 PR에서 확인한 변이는 다음과 같다.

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

6-1 PR(연도 마감)의 변이 80개는 모두 잡혔다(`fiscal_year_close`·`security_baseline`, 처음 6개가 살아남아 테스트를 보강했다: 철회 권한의 임원 확인, 통장 차액만으로 메모 요구, 요청의 부분 고유 인덱스, 권한 부여 변이 2개, `search_path` 제거는 `live_check`; CodeRabbit 반영 뒤 연쇄 끝 행 6개와 잠금 수준 2개를 더함, 잠금은 함수 본문 고정으로). 대상: 동결 조건(제거·잘못된 상태), 요청·철회·승인·준비·열기의 자리·연도 상태·중복·메모·잔액·재검사, 검사 항목마다(진행 중 거래·초안·반려·퇴임 작성자 예외, 변경 요청, 증빙 파일·추가 문서, 환불, 중복 의심, 미연결 은행 행, 한국 시각 경계, 마지막 행 선택, 차액 부호), 이월 거래(금액·상태·서명·날짜), 표 제약·트리거·정책·audit 분기·grant.

6-2A PR(공개 결산)의 변이 68개 중 64개를 `public_settlement`·`security_baseline`이 잡았고 2개는 `live_check`(`definer_empty_search_path`: 공개 읽기·발행 함수의 `search_path` 제거)가 잡았다. 처음 살아남은 2개로 테스트를 보강했다(이미 폐기된 행을 다른 값으로 다시 폐기·되살리기 거부, 폐기 쌍 CHECK는 삽입으로). 남은 2개는 로컬·라이브 모두 동치다: `get_public_settlement`의 `revoke … from public`을 빼거나 `grant … to anon`을 뺀 변이는 Supabase 기본 권한(`default_acl`이 새 함수에 anon·authenticated·service_role 실행을 주고 PUBLIC에는 주지 않음)이 같은 상태를 만들기 때문이다. 대상: 승인·기록 필터, 수입·학생 돈 거래처 비움, 학생 돈 적요 치환과 세 플래그, `memo` 복사, 같은 날 정렬(수입 먼저·id), 전년도 정정 날짜, 기초·기말·기간 경계, 이월, 발행·폐기 권한(역할 플래그·활성 여부·발행자 예외·존재 유추 차단), 연도 상태·기간·제목·기한 검사, 공개 읽기의 폐기·만료·id·발행자 노출·definer, 보호 트리거 3종, 표 grant(anon·authenticated), 정책, 감사 트리거·본문 제외·행위자·정책 분기, 요약 정렬·집계, slug 형식·제약 CHECK.

3계단 PR(학생 명단·회비)의 변이 49개는 모두 테스트가 잡았다. `students_fees`가 48개를 잡았고, anon 실행 권한 부여 1개는 `security_baseline §1`만 잡았다. 대상은 다음과 같다.
- `import_roster`: 권한, 빈 목록, 입학년도 범위, 이미 있는 학번에도 범위 검사, 학번 중복, 상태 값, 문자열이 아닌 이름, unknown 대상(졸업생 포함·제외)
- `can_read_roster`: 닫힌 연도 포함, open만, 조직 무시, 물러난(revoked) 임원 허용(기존 7종 테스트는 통과, §8 추가로 잡음)
- `update_student`: 읽기·쓰기·낡은 화면
- `set_payment_links`: 상태, 항목, 취소 요청 행, 합, 중복, 조직, 인원 한도, NULL로 지우기
- `save_draft`: 연결 삭제 누락, 종류 변경을 빠뜨린 조건
- `submit_transaction`: 항목·합·취소 요청 행 재검사
- 변경 요청: 학생회비 숨김, 같은 회비, 다른 조직 학생(과거 납부·입학년도), 0원 과거 납부, 요청 내용의 허용 밖 키(세 kind 최상위·행), 문자열이 아닌 메모
- 감사: 이름 기록, 삭제 미기록
- 연결 보호 트리거, 정책 4종(학생 요청 읽기 포함), 테이블 쓰기 grant, anon 실행 grant

4-1 PR(은행 거래내역)의 변이 37개는 모두 테스트(`bank_rows`·`security_baseline`)가 잡았다. 대상: 잔액 연쇄·시간 순서, 허용 키·거래일시 형식·금액 규칙·길이·1~5000건·객체 검사, 이어짐 검사(없음·앞쪽·뒤쪽), 가져오기 권한, 시간대(읽기·저장), 중복 키, 연결의 방향·금액·상태·취소 요청 행·조직·연도·명단 열람, 거래당 1행, 파일 안 순번, 없는 날짜, NULL 허용, 연결 해제 권한, 같은 짝 재연결은 로그 없음, 감사(이름·메모 마스크, 가져오기 미기록, 정책 분기), 읽기 정책, 삭제 금지 트리거, 쓰기 grant.

5-1 PR(행사 참가비)의 변이 64개는 모두 테스트가 잡았다. `event_fees`가 63개를 잡았고, anon 실행 권한 부여 1개는 `security_baseline §1`만 잡았다. 대상: 시드 표시·숨김 거부, 참가비 요청 검사(구분 4종)와 덮어쓰기, 참가자 추가·삭제, 납부 연결(작성자·상태·항목·금액·중복·전원 소속·합), `save_draft`·`submit_transaction` 재검사(하나만 맞아도 통과하는 변이 포함), 거래×참가자 unique, 감사 이름 제외, 읽기 정책·감사 분기, 보호 트리거, 쓰기 grant.

조직 단위 잠금은 두 세션으로 따로 확인했다. 잠금을 빼면 두 번째 반영이 첫 반영으로 추가된 학생을 보지 못해 unknown 처리가 빠진다.

7-2 PR(임원 사직·해임)의 변이 155개 중 153개를 `membership_governance`·`concurrency`·`budgets`·`security_baseline`·`officer_invites`·`live_check`가 잡았다(처음 6개가 살아남아 테스트 4건을 보강: 기록의 `id` 변경, 마감된 연도의 초대 관리자, 다른 연도 임원까지 세는 3명, 이후 연도 기록을 앞 연도 임원이 읽는 정책). 남은 2개는 결과가 같다: `cancel_membership_removal`의 연도 잠금(갱신 문장의 행 잠금과 상태 조건이 같은 결과를 냄)과 `approve_membership_removal`의 행 잠금(연도 잠금이 이미 직렬화함). 대상: 전이 가드(열마다), 초대 관리자의 해임자 제외, 연도 잠금 앞뒤 확인·동결·연도 상태, 함께 닫히는 요청, 사직·요청·철회·승인의 조건마다, 마감 요청과 예산 편성의 잠금 뒤 자리 확인, CHECK·외래 키·부분 고유 인덱스, 트리거, 정책, grant, `search_path`, 감사 분기.

7-3 PR(인수인계 확인)의 변이 68개 중 66개를 `handover_acknowledgements`·`concurrency`·`officer_invites`·`live_check`가 잡았다(처음에는 "바로 다음 연도" 대신 이후 연도 아무거나 받는 변이가 살아남아, 중간 연도가 비어 있는 조직을 테스트에 넣었다). 남은 2개는 결과가 같다: 연도 잠금을 더 센 `for update`로 바꾼 것과, 읽기 정책에서 차기 연도 조건을 뺀 것(직전 연도 조건에 포함됨). 대상: 잠금 앞뒤 확인, 연도·마감 상태, 다음 연도 찾기, 메모, 중복, 이름 헬퍼, 트리거, 정책, grant, 제약, 감사 분기.

초대 관리자 조회 PR(`20261232`)의 변이 17개 중 16개를 `officer_invites`·`membership_governance`·`security_baseline`·`live_check`가 잡았다. 남은 1개는 결과가 같다: "그 연도를 읽는 사람" 대신 "그 조직의 open·pending 연도 임원"에게 알리는 것으로, 열린 연도보다 앞선 연도가 `pending`일 때만 달라지는데 RPC로는 그 상태가 되지 않는다(`open_next_fiscal_year`는 앞 연도의 마감을 요구). 대상: 알리는 범위(모두에게·둘 중 하나만·둘 다 만족할 때·조직 전체·그 연도 임원만·본인일 때만·해임된 사람 제외), 답(학회장 자리·부른 사람), `security definer`, `search_path`, anon·PUBLIC·authenticated 실행 권한.

증빙 올리기·옛 영수증 표 PR(`20261233`·`20261234`)의 변이 38개는 모두 `evidence`·`security_baseline`·`live_check`가 잡았다(마이그레이션과 `schema.sql`을 따로 망가뜨림). 정책의 명령·대상 역할을 넓힌 것과 `schema.sql`에서 표 권한을 남긴 것 8개는 `live_check`만 잡았다. 대상: 자리 조건(제거·마감 연도 포함·다른 헬퍼·부정·or), 폴더·버킷 조건, 정책의 명령·대상 역할, 옛 정책을 남긴 채 추가·지우기만 함, 표 2개의 쓰기 권한 3종, 읽기 권한과 secret key 쓰기의 유지, 표 유무 확인.

이미 짝이 있는 은행 내역 PR(`20261235`)의 변이 16개 중 15개를 `bank_rows`·`concurrency`가 잡았다. 남은 1개는 결과가 같다: `r.transaction_id is not null`을 뺀 것(빈 값과의 비교는 참이 되지 않는다). 대상: 거절을 뺌·뒤집음·같은 짝까지 거절·말없이 넘어감, 은행 행의 잠금·잠근 뒤 다시 읽기·검사 순서, 오류 문구, 연결 해제, 자리를 옮긴 방향·금액·상태·취소 요청 검사, 거래당 1행 오류.

운영자 조직 추가 PR(`20261236`)의 변이 89개는 모두 `operator_organizations`·`security_baseline`·`membership_governance`·`live_check`가 잡았다(처음에는 목록 변이 3개가 살아남아, 연도나 역할이 없는 조직과 열린 연도가 없는 조직을 테스트에 넣었다). 대상: 운영자 확인(두 함수), 명단 표의 권한·RLS·정책·계정 삭제, 목록의 값·순서·빈 자리, 입력값마다 검사 제거·NULL·경계 앞뒤·공백, 이메일 확인 여부와 대소문자, 이미 있는 이름, 역할 권한 표시, 회계연도 기간, 기본 항목, 승인 자리, 실행 권한, `search_path`, `register_operator.sql`.

`live_check.sql` 변이(로컬, 모두 해당 행이 false): anon 권한 부여, PUBLIC 권한 부여, ACL NULL인 새 함수, 기본 권한으로 생긴 새 public 함수, definer의 search_path 변경·제거, authenticated 권한 회수, 오버로드 추가, 인자 기본값 변경, 테이블 권한 PUBLIC 경유 부여(TRUNCATE)·뷰 anon 조회, 열 하나만 anon 조회 부여, Storage 정책 식 NULL·조건 부정 뒤집기·대상 역할에 anon 추가, 목록 밖 Storage 정책 추가, 한 표의 정책을 지우고 다른 표에 정책 추가, 업무 테이블에 쓰기 정책 추가, authenticated의 SELECT 회수, storage.objects RLS 끄기, 학생회비 항목 숨김·표시 해제. 확장 함수는 `ext=<이름>`으로 분류되어 나온다.

## 새 RPC를 추가할 때
1. 행을 읽는 헬퍼(`lock_*`)나 `can_write_year`를 먼저 부르고, `revoke all ... from public, anon` 뒤 `grant execute ... to authenticated`를 둔다. definer는 `set search_path = ''`. 장부 쓰기라면 `can_write_year`가 거부했을 때 권한 오류를 내기 직전에 `private.refuse_if_frozen(연도)`를 부른다(`lock_*`는 이미 부른다).
2. `verify/live_check.sql`의 `allow` 목록에 호출 계약 문자열을 넣는다.
3. 조건마다 실패 경로 테스트를 쓰고, 그 조건을 지운 변이가 테스트를 실패시키는지 확인한다.
4. `security_baseline §2`의 세션 없는 호출 표에 추가한다(지금 43개, 검사 개수 갱신).
5. 이 문서의 표를 갱신한다.

## 새 테이블을 추가할 때
Supabase 기본 권한(`default_acl` 행) 때문에 public의 새 테이블에는 anon·authenticated 전체 권한이 붙는다(2026-12-13 라이브 확인). 같은 마이그레이션에서 `revoke`하고, `verify/live_check.sql`의 `t` 목록에 넣는다. 목록에 없는 표는 `tables_rls_on`·`policies_one_select_each`·`table_grants`가 보지 않는다. 영수증·카탈로그 5개 표는 정책이 표마다 달라 `t` 목록에 넣지 않고 `legacy_tables` 검사가 따로 본다(anon 0, authenticated는 영수증 2개 표는 읽기만, 카탈로그 3개 표는 읽기·쓰기를 RLS 아래에서, TRUNCATE·REFERENCES·TRIGGER 없음). 카탈로그 3개 표의 정책 식은 `catalog_policies`가 본다. 참고: PG17의 `MAINTAIN` 권한은 다른 업무 표에 아직 남아 있다(PostgREST로는 쓸 수 없음).
