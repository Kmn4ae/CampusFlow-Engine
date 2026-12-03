# CampusFlow-Engine 기술 변경 및 고도화 보고서 (Release Report)

본 문서는 `CampusFlow-Engine`의 각 커밋별 **수정 사항**, **추가된 기술 요소**, **이전 버전 대비 개선점**, **도입 이유(로컬 및 향후 SaaS 확장 관점)**를 누적 기록합니다.

---

## v0.1.11 (최신) — 오타 별칭(Tier 0) 학습 · 구 오타 자동 정리 · `main.py` 검수/원본 이미지 UI 강화

### 1. 수정된 부분
* `supabase/schema.sql` 및 원격 마이그레이션(`add_catalog_aliases_table`):
  * `public.catalog_aliases` 테이블(`business_number`, `raw_text`, `canonical_name`, `confirm_count`) 및 `uq_catalog_aliases_biz_raw` 유니크 제약, 인덱스, RLS 정책(`authenticated` 읽기 전용) 추가
* `engine/schemas.py`: `LineItem.raw_name`, `ReceiptData.raw_merchant_name` 필드 추가(자동 교정 전 OCR 원문 보존)
* `engine/catalog.py`, `engine/supabase_store.py`:
  * `AliasEntry`, `find_alias()`, `upsert_alias()`, `delete_item_by_name()`을 SQLite/Supabase 양쪽 `CatalogStore`에 동일 구현
  * `SupabaseReceiptStore.update_receipt()` 및 `SaveReceiptResult.updated_existing` 추가(기존 영수증 수정 시 `receipts` 헤더와 `receipt_items` 품목 일괄 갱신)
* `engine/normalizer.py`:
  * **Tier 0(최우선 오타 별칭 치환)** 추가: 사용자가 확정한 `raw_text → canonical_name` 별칭이 있으면 바코드/자모 유사도보다 먼저 100% 정확도로 즉시 치환
  * `learn()` 시 수정된 `(raw_name → name)` 쌍을 별칭으로 자동 등록하고, `catalog_items`에 잘못 남아있던 구 오타 행(`canonical_name == raw_name`)을 자동 삭제해 오타가 정답을 이기는 구조적 버그 제거
* `engine/__init__.py`: `ReceiptOcrEngine.learn(..., update_if_duplicate=False)` 옵션 및 현재 연결된 저장소 표시용 `storage_backend_label` 프로퍼티 추가
* `main.py`:
  * 상단에 **`수정 확정 (DB 반영)`** 버튼 추가(엑셀 저장 없이 DB·카탈로그·별칭 즉시 반영) 및 우측 상단 **`[저장 DB: ...]`** 연결 상태 배지 표시
  * 오른쪽 패널을 **`원본 영수증 사진`(확대/축소/창 맞춤)** + **`OCR 인식 원문`** 2개 탭(`ttk.Notebook`)으로 확장
  * 왼쪽 품목 영역에 **스크롤 컨테이너**, **실시간 품목 합계/총액 차액 검산 바**, **자동 교정 출처 표시(`교정←원문`)**, **품목 행 추가(`+`) / 삭제(`-`)** 기능 추가
* `tests/test_normalizer.py`, `tests/test_supabase_store.py`: Tier 0 별칭 치환·구 오타 자동 정리·기존 영수증 수정 반영(`update_if_duplicate=True`) 단위 테스트 추가 (전체 24건)

### 2. 기술적으로 추가된 요소
* **Tier 0 `오타 원문 → 정답` 별칭 학습 + 구 오타 정리 파이프라인**: `raw_name`을 GUI 수정 단계까지 유지함으로써, 사용자가 한 번이라도 오타를 고쳐 확정하면 `별칭 등록 + 구 오타 제거 + 정답 학습 + 기존 영수증 원장 UPDATE`가 하나의 흐름으로 원자적으로 동작
* **원본 이미지 대조 & 실시간 회계 검수 UI**: 외부 이미지 뷰어 없이 `main.py` 한 화면에서 원본 영수증과 추출 폼을 나란히 대조하고 수량·단가·금액 변경 즉시 검산 차액을 확인 가능

### 3. 이전 버전(`96fccc9`) 대비 개선점
* 이전에 오타가 사전에 한 번 들어가면 이후 정답으로 고쳐도 구 오타가 유사도 1.0으로 이겨버리던 재발 버그를 원천 차단
* 이미 Supabase에 등록된 영수증을 `main.py`에서 열어 수정 확정하면 중복 스킵 대신 실제 DB 원장(`receipts`/`receipt_items`)까지 깔끔하게 갱신
* 엑셀을 매번 저장하지 않고도 오타 수정 즉시 DB 반영 가능, 현재 저장 대상이 Supabase인지 로컬 SQLite인지 화면에서 즉시 확인 가능

### 4. 기술적 요소를 추가한 이유
* 외부 유료 API 없이 **데이터베이스 축적(Active Learning) 중심 전략**으로 정확도를 끌어올리려면, ① 사용자의 오타 수정이 **100% 누락 없이 DB와 별칭 사전에 반영**되어야 하고, ② GUI에서 **원본 대조·수정·확정이 1~2클릭 안에 끝나야** 데이터가 빠르게 쌓이기 때문입니다.

---

## v0.1.10 (`96fccc9`) — 감열지 숫자 혼동 산술 자동 복구 · POS 품목코드 보존 · 비표준 POS 헤더/할인 대응

### 1. 수정된 부분
* `engine/parser.py`:
  * **감열지 숫자 혼동 산술 자동 복구 (`_repair_confused_digits`)**: 총합계가 독립 교차 검증(공급가액+부가세 일치 또는 2회 이상 동일 합계)되었을 때, 품목 금액 합계와 차이가 나면 감열지/도트매트릭스 빈출 숫자 혼동 쌍(`0↔8/9/6`, `1↔7`, `3↔8`, `5↔6`) 중 합계를 정확히 맞추는 **유일한 최소(≤2개) 교정 조합**이 존재할 때만 자동 복구하고 `warnings`에 수정 내역을 투명하게 기록
  * **대괄호 POS 품목코드 보존 (`[1065598]` 등)**: 기존에 무시하던 품목 바로 아래 `[4~14자리]` 코드를 직전 품목의 `LineItem.barcode`로 연결 보존
  * **푸터 음수 할인 줄 조건부 반영 (`pending_discounts`)**: `합계수량/금액` 아래와 과세/부가세 요약 사이에 오는 `할인 -420` 형태 줄을 수집해, 적용 시 총합계 오차가 줄어드는 경우에만 음수 할인 품목으로 반영
  * **무라벨 10자리 사업자번호 자동 탐지**: 헤더 상단(상위 8줄)에 라벨 없이 인쇄된 10자리 숫자 중 `0`으로 시작하는 전화번호를 제외하고 국세청 체크섬(`is_valid_korean_biz_number`)을 통과하는 번호를 사업자등록번호로 추출
  * **상호명 정제 강화**: `_HEADER_SKIP_KEYWORDS`에 `"계산서"` 추가(예: `[ 중간계산서 ]` 오탐 방지) 및 상호 뒤 붙은 전화번호 제거(`_strip_trailing_phone`)
  * **2자리 연도 시각 보완 병합**: 상단에 날짜만(`2021/10/31`), 하단 전표에 2자리 연도+시각(`21/10/3122:23:19`)이 따로 있는 경우 날짜 일치 검증 후 `2021/10/31 22:23:19`로 통합
* `engine/normalizer.py`:
  * **코드 길이별 Tier 1 스코프 분리**: 4~7자리 POS 자체 품목코드는 동일 가맹점(`business_number`) 내에서만 100% 매칭해 타 매장 코드 충돌을 차단하고, 8~14자리 국제 바코드(EAN/JAN)만 전역 매칭 허용
* `tests/test_parser.py`, `tests/test_normalizer.py`: 계산서 헤더 스킵, 대괄호 POS 코드 보존, 가맹점 스코프 POS 코드 vs 전역 EAN 바코드 매칭, 무라벨 사업자번호·전화번호 제거·푸터 할인·감열지 숫자 혼동 자동 복구·2자리 연도 시각 병합 단위 테스트 추가 (전체 22건)

### 2. 기술적으로 추가된 요소
* **회계 불변식 기반 감열지 숫자 혼동 복구 (`_DIGIT_CONFUSIONS` + 유일해 검증)**:
  * 사전 TTA(원본 크롭 재인식·2배 확대) 실험 결과 동일 경량 OCR 모델에서는 한글 품질이 오히려 저하되는 한계를 확인하고, 대신 **확정된 총합계(`subtotal + tax == total`)라는 도메인 제약조건**으로 숫자 오인식(`2,109→2,100`, `3,380→3,300`)을 결정론적으로 복구
  * 복수 후보가 존재해 모호하면 절대 임의 수정하지 않고 원문 유지(오보정 0%)
* **POS 내부 품목코드 활용 Active Learning**: 바코드가 없어도 `[1065598]` 같은 POS 품목코드가 인쇄되는 매장(생활용품점 등)에서 코드를 `barcode` 컬럼에 축적해, 재방문 시 흐린 한글 오타(`보를퍼`/`본들퍼`)와 무관하게 **Tier 1 100% 정확도 교정** 가능

### 3. 이전 버전(`76433ed`) 대비 개선점
* 신규 투입된 중간계산서·편의점 영수증 2건 포함 **전체 12/12건 회계 검산 일치(100%)** 및 사업자번호·거래일시·상호명 정확 추출 달성
* 도트매트릭스/감열지 특유의 `0↔8/9` 숫자 깨짐으로 검산이 틀어지던 편의점 영수증이 자동으로 정확히 복구되며, 복구 이력이 경고 로그에 남아 검수 투명성 확보

### 4. 기술적 요소를 추가한 이유
* 경량 모바일 OCR의 글자 단위 오타를 무거운 모델 교체나 무분별한 재인식(속도 저하·한글 붕괴)으로 해결하려 하기보다, **① 회계 산술 불변식(유일해 숫자 복구), ② POS 품목코드 기반 100% 카탈로그 매칭, ③ 체크섬 기반 무라벨 사업자번호 식별**처럼 결정론적이고 안전한 도메인 추론 레이어로 오차를 줄이기 위함입니다.

---

## v0.1.9 (`76433ed`) — 중복 영수증 업로드 방지 · Supabase Storage 원본 이미지 보관

### 1. 수정된 부분
* `supabase/schema.sql` 및 원격 마이그레이션(`add_receipt_dedup_and_storage_bucket`):
  * `public.receipts`에 `file_hash`, `receipt_fingerprint`, `image_path` 컬럼 추가
  * 멀티테넌트 격리(`coalesce(user_id, '00000000-0000-0000-0000-000000000000'::uuid)`) 기반 `file_hash` 유니크 부분 인덱스(`uq_receipts_user_file_hash`) 및 `receipt_fingerprint` 부분 인덱스(`idx_receipts_user_fingerprint`) 추가
  * Private Storage 버킷 `receipt-images`(최대 10MiB, `jpeg/png/webp/heic/pdf` 허용) 및 `storage.objects` 소유자 격리 RLS 정책 4종(`SELECT`, `INSERT`, `UPDATE`, `DELETE`) 적용
* `engine/schemas.py`, `engine/config.py`, `.env.example`: `ReceiptData`에 `file_hash`, `receipt_fingerprint`, `image_path`, `duplicate_of_id`, `duplicate_reason` 필드 추가 및 `storage_bucket`, `upload_receipt_images` 설정 추가
* `engine/supabase_store.py`: `compute_file_hash()`(SHA-256), `compute_receipt_fingerprint()`(`사업자번호|YYYYMMDDHHMM|총합계`, 한국어 오전/오후 24시간 정규화 포함), `SupabaseReceiptStore.find_duplicate()`/`update_image_path()`, `SupabaseStorageStore`(Private 버킷 업로드·Signed URL 발급) 구현
* `engine/__init__.py`: `process()`에서 해시·지문 계산 및 기존 DB 중복 사전 감지 경고 표시, `learn()`에서 중복 행 삽입 차단 + 누락된 원본 이미지 자동 보완 업로드(`image_backfilled`) 및 신규 영수증 원본 Storage 보관 연동
* `main.py`, `examples/ingest_folder.py`: 중복 감지/이미지 보관 결과를 GUI 알림 및 배치 CLI 로그(`[OK]`, `[DUPLICATE+IMAGE]`, `[DUPLICATE]`)로 표시, `--no-upload`/`--allow-duplicate` 옵션 추가
* `tests/test_supabase_store.py`: SHA-256 해시, 오전/오후 지문 정규화, 2중 중복 감지, Storage 업로드·Signed URL, 중복 시 누락 이미지 보완 업로드 단위 테스트 추가 (전체 19건)

### 2. 기술적으로 추가된 요소
* **2단계 하이브리드 중복 방지 (SHA-256 파일 해시 + 거래 지문)**:
  1. **1차 (`file_hash`)**: 동일한 파일을 이름을 바꿔 재업로드해도 DB 유니크 부분 인덱스 및 사전 조회로 100% 차단
  2. **2차 (`receipt_fingerprint`)**: 같은 영수증을 다시 촬영하거나 크롭해 파일 바이트가 달라도 `10자리 사업자번호 + 분 단위 거래일시(오전/오후 정규화) + 총합계` 조합으로 중복 거래 감지
* **결정론적 ASCII 경로 기반 Private Storage 보관 (`SupabaseStorageStore`)**:
  * 원본 파일명에 한글·공백이 있어도 안전한 `{user_id|local}/{YYYY}/{MM}/{sha256[:16]}{ext}` 경로로 업로드(`x-upsert: true`)해 중복 저장으로 인한 용량 낭비 방지
  * 외부 SDK 추가 없이 기존 `httpx`만으로 `/storage/v1/object/...` 업로드 및 `/storage/v1/object/sign/...` 임시 서명 URL 발급 지원
* **중복 건 누락 이미지 자동 보완(Backfill)**: 이미 DB에만 적재된 기존 영수증에 원본 파일을 다시 투입하면 중복 행을 만들지 않고 `receipt-images` 버킷에 원본만 올려 `receipts.image_path`를 자동 연결

### 3. 이전 버전(`ab03bed`) 대비 개선점
* 동일 영수증 실수 재업로드 시 정산 금액이 이중 집계되던 위험을 DB 제약조건과 애플리케이션 레벨 양쪽에서 차단
* 추출 텍스트뿐 아니라 **원본 영수증 사진/PDF 자체를 비공개 클라우드 스토리지에 안전하게 연결 보관**할 수 있어 정산 감사·웹 검수 뷰(원본 ↔ 추출값 대조)의 기반 완성

### 4. 기술적 요소를 추가한 이유
* 정산·경비 처리 시스템에서 가장 치명적인 운영 사고 중 하나가 **중복 청구(이중 등록)**이며, 실무에서는 반드시 **원본 증빙 이미지 보관**이 요구됩니다.
* Storage 버킷을 처음부터 `public = false` + `{user_id}/...` 경로 기반 RLS 4종(`SELECT/INSERT/UPDATE/DELETE`)으로 구성해 두어, 향후 멀티테넌트 웹 앱과 Supabase Auth를 붙일 때 보안 재설계 없이 즉시 안전하게 사용할 수 있습니다.

---

## v0.1.8 (`ab03bed`) — Supabase PostgreSQL 정식 연동 · 영수증/카탈로그 스키마 · 배치 적재 CLI

### 1. 수정된 부분
* `supabase/schema.sql` *(신규)*: PostgreSQL/Supabase용 4개 테이블(`catalog_merchants`, `catalog_items`, `receipts`, `receipt_items`), B-tree/부분 인덱스, Row Level Security(RLS) 정책 정의 및 원격 프로젝트 마이그레이션(`create_receipt_ocr_tables`) 적용
* `engine/supabase_store.py` *(신규)*: 추가 SDK 의존성 없이 기존 `httpx`로 PostgREST API를 호출하는 `SupabaseCatalogStore`(`CatalogStore` Protocol 구현) 및 `SupabaseReceiptStore`(영수증 본문·품목 일괄 저장), `.env` 자동 로더(`load_dotenv`, `get_supabase_credentials`) 구현
* `engine/__init__.py`: 환경변수/`.env`에 `SUPABASE_URL`과 `SUPABASE_SECRET_KEY`(또는 `SUPABASE_SERVICE_ROLE_KEY`)가 있으면 자동으로 Supabase 모드로 전환하고, 미설정 시 로컬 `SQLiteCatalogStore`로 자동 폴백하도록 통합. `engine.learn(receipt, source_filename=...)` 호출 시 카탈로그 학습 + 영수증 원장(`receipts`/`receipt_items`) 동시 저장
* `main.py`: `엑셀 저장` 시 `source_filename`을 함께 전달해 Supabase DB 저장 결과(`id=...`) 또는 로컬 SQLite 저장 여부를 상태 메시지로 표시
* `examples/ingest_folder.py` *(신규)*: 폴더 내 영수증 이미지/PDF를 일괄 인식해 Supabase(또는 로컬 SQLite)로 적재하는 배치 CLI 스크립트 추가
* `.env.example` *(신규)*, `.gitignore`: Supabase 접속 환경변수 템플릿 추가 및 `.env`, `.env.local` 시크릿 파일 커밋 차단
* `tests/test_supabase_store.py` *(신규)*: 네트워크 없이 `httpx.MockTransport`로 Supabase 카탈로그 조회/업서트, 영수증 저장, `.env` 로드를 검증하는 단위 테스트 추가 (전체 16건)

### 2. 기술적으로 추가된 요소
* **Zero-Dependency PostgREST 어댑터 (`httpx` 기반)**: 무거운 외부 클라이언트 패키지 설치 없이 `Prefer: resolution=merge-duplicates` 기반 `UPSERT`, `confirm_count` 누적, 외래키 기반 `receipts → receipt_items` 저장 구현
* **보안 최우선 PostgreSQL 스키마 (RLS + Identity PK + 인덱스)**:
  * 모든 테이블에 `bigint generated always as identity` PK(상호는 `business_number` PK)와 `enable row level security` 적용
  * `receipts`/`receipt_items`는 `(select auth.uid()) = user_id` 소유자 격리 정책, `catalog_*`는 `authenticated` 읽기 전용 정책(쓰기는 백엔드 시크릿 키 전용, `anon` 접근 전면 차단)으로 Supabase Security Advisor **0건 경고** 달성
* **이중 백엔드 자동 전환 아키텍처**: `CatalogStore` 추상 인터페이스 덕분에 코어 파서·정규화기(`ReceiptNormalizer`) 코드를 단 한 줄도 수정하지 않고 `SQLite ↔ Supabase` 전환 완료

### 3. 이전 버전(`ce5c65f`) 대비 개선점
* 로컬 PC 1대에 갇혀 있던 학습 카탈로그(`~/.campusflow/catalog.db`)와 영수증 정산 이력이 클라우드 PostgreSQL(Supabase)에 중앙 축적되어, 여러 기기·사용자 간에 교정 지식을 공유 가능
* 폴더 단위 배치 적재 CLI(`examples/ingest_folder.py`)를 통해 기존에 모아둔 영수증 사진들을 한 번에 DB로 이관하고 검산 결과를 검증 가능

### 4. 기술적 요소를 추가한 이유
* `v0.1.7`에서 설계한 `CatalogStore` 추상화의 실전 확장 단계로, 개인 테스트 단계에서 곧바로 **실제 영수증 원장 + 공동 상품 사전 DB를 축적하는 SaaS 데이터 파이프라인**으로 넘어가기 위함입니다.
* 처음부터 RLS·`user_id` 컬럼·`image_path` 컬럼을 스키마에 포함해 두어, 향후 Supabase Auth 로그인·Storage 원본 이미지 업로드·웹 정산 대시보드 연동 시 테이블 재설계 없이 그대로 확장할 수 있도록 대비했습니다.

---

## v0.1.7 (`ce5c65f`) — 한글 자모 가중 유사도 기반 3단계 상품명 정규화 및 로컬 자동 학습

### 1. 수정된 부분
* `engine/catalog.py` *(신규)*: `CatalogStore` 추상 인터페이스(Protocol) 및 Supabase(PostgreSQL) 호환 스키마 기반 `SQLiteCatalogStore` 구현
* `engine/normalizer.py` *(신규)*: 한글 자모 분해(`to_jamo_sequence`), 감열지 혼동 가중치 유사도(`jamo_similarity`), 3단계 상품·상호 정규화 및 학습기(`ReceiptNormalizer`) 구현
* `engine/schemas.py`: `LineItem`에 `suggested_name`, `match_score` 필드 추가
* `engine/config.py`, `engine/__init__.py`: `enable_normalizer`, `catalog_db_path` 설정 및 `ReceiptOcrEngine.process()` 정규화 연동, `ReceiptOcrEngine.learn()` 공개 API 추가
* `main.py`: 품목 행 우측에 `→ 추천 교정` 1클릭 적용 버튼 추가 및 `엑셀 저장` 시 수정된 확정 데이터 자동 학습(`engine.learn()`) 연동
* `.gitignore`: 로컬 테스트 DB(`*.db`) 제외 추가
* `tests/test_normalizer.py` *(신규)*: 자모 가중 유사도, 바코드·상호·단가 3단계 매칭, 2글자 과보정 방지 단위 테스트 4건 추가 (전체 14건)

### 2. 기술적으로 추가된 요소
* **Supabase 호환 저장소 추상화 (`CatalogStore` → `SQLiteCatalogStore`)**: `catalog_merchants`, `catalog_items` 테이블 구조를 PostgreSQL/Supabase 스키마와 1:1 동일하게 설계해 향후 `SupabaseCatalogStore`로 무수정 교체 가능
* **한글 자모 분해 + 감열지 혼동 가중 편집거리**: 초·중·종성 분해 후 감열지 빈출 혼동 쌍(`ㄱ↔ㅋ`, `ㅂ↔ㅍ↔ㅁ`, `ㅈ↔ㅊ`, `ㅗ↔ㅛ`, `ㅓ↔ㅣ` 등)의 치환 비용을 `0.25`로 낮춰 한국어 OCR 오타 매칭 정확도 향상
* **3단계 계층형 매칭 + 과보정 안전장치**:
  1. **1순위(바코드)**: EAN/POS 바코드 완전 일치 시 100% 자동 교정
  2. **2순위(동일 사업자번호 + 단가 + 자모 유사도)**: 3글자 이상 고신뢰 매칭은 자동 교정, 2글자 짧은 단어(`아조→나쵸` 등)는 동일 단가+반복 확정 시에만 자동 교정하고 애매한 경우 `suggested_name` 추천으로만 노출
  3. **3순위(공통 인기 사전)**: 누적 2회 이상 검증된 품목에 한해 보수적 임계값(`≥ 0.88`) 적용

### 3. 이전 버전(`f7fe585`) 대비 개선점
* 흐린 사진에서 발생하던 `모카짐→포카칩`, `나죠→나쵸`, `곤큰→콘큰`, `쥬려스→츄러스` 같은 한글 1~2글자 오타를 외부 LLM 없이 수 밀리초 만에 자동 교정·추천 가능
* 사용자가 GUI에서 수정하고 저장할수록 로컬 카탈로그가 자동 축적되어 반복 방문 매장·상품의 수정 수고가 점진적으로 0에 수렴

### 4. 기술적 요소를 추가한 이유
* 외부 LLM API(비용·환각)나 무거운 서버 모델 없이도 실사용 데이터가 쌓일수록 정확도가 올라가는 **Active Learning 루프**를 구축하기 위함입니다.
* 로컬 단계에서는 설정 0개인 `SQLiteCatalogStore`로 가볍게 운영하고, 향후 Supabase SaaS 백엔드 전환 시 `CatalogStore` 어댑터만 교체해 코어 엔진 코드를 재사용할 수 있도록 설계했습니다.

---

## v0.1.6 (`f7fe585`) — 신뢰성 검증 레이어 · 역방향 2줄 품목 · 2-Pass 자동 재처리

### 1. 수정된 부분
* `engine/config.py`: `auto_retry_unwarping`, `blur_threshold=120.0`, `min_image_side=250` 설정 추가
* `engine/schemas.py`: `LineItem.barcode` 필드 및 `ReceiptValidation` 확장(`business_number_valid`, `tax_consistent`, `blur_score`)
* `engine/converter.py`: 전처리 전 원본 크롭 이미지의 선명도를 계산하는 `measure_sharpness()` 추가
* `engine/parser.py`: 역방향 2줄 품목 파서, 한국어 `오전`/`오후` 시각, 5자리 연도 오인식 복구, 국세청 사업자번호 체크섬, 3중 회계 검산, 바코드 보존, 면세 차액 산술 복원 추가
* `engine/__init__.py`: 흐림/저해상도 품질 진단 및 2-Pass 자동 굴곡 보정 재시도(`_needs_second_pass`, `_score_receipt`) 추가
* `engine/exporter.py`: `품목상세` 시트에 `바코드` 열 추가
* `main.py`: 검산은 일치하지만 흐림/체크섬 참고 경고가 있는 경우 주황색 안내 표시
* `tests/test_parser.py`: 역방향 2줄 품목, AM/PM 날짜, 바코드 보존, 체크섬·5자리 연도 복구 단위 테스트 추가 (총 10건)

### 2. 기술적으로 추가된 요소
* **역방향 2줄 품목 상태 머신 (`pending_num_line`)**: `[바코드] 단가 수량 금액`이 윗줄, `상품명`이 아랫줄에 오는 동네 마트/하나로마트 POS 양식 및 굴곡으로 줄이 병합된 케이스 처리
* **국세청(NTS) 10자리 사업자등록번호 체크섬 검증 (`is_valid_korean_biz_number`)**: 표준 가중치 `[1, 3, 7, 1, 3, 7, 1, 3, 5]` 모듈러 검증
* **5자리 연도 이상치 자동 복구 (`_repair_five_digit_year`)**: 흐린 사진에서 연도에 1자리가 중복 삽입된 경우(`20326` → `2026`) 현재 연도 기준 유효 범위로 복구
* **3중 회계 교차 검산**: ① `단가×수량-할인=금액` ② `∑품목=총합계` ③ `공급가액+부가세=총합계` (`tax_consistent`)
* **Laplacian 분산 기반 흐림(Blur) 감지 (`cv2.Laplacian(...).var()`)** 및 최소 해상도 경고
* **2-Pass 자동 폴백(Fast → Heavy)**: 1차 고속 인식 실패(검산 불일치·합계/품목 누락) 시에만 `use_doc_unwarping=True`(UVDoc)로 2차 재인식 후 정량 점수로 더 나은 결과 채택
* **상품 바코드(`LineItem.barcode`) 보존**: 기존에 버리던 8~14자리 EAN/POS 코드를 데이터 스키마와 엑셀에 유지

### 3. 이전 버전(`46a0715`) 대비 개선점
* **역방향 2줄 마트 영수증 대응**: 기존에는 가격이 한 줄씩 밀리고 마지막 품목이 누락되었으나, 전 품목 1:1 가격 매칭 및 검산 일치 달성
* **흐린 손촬영 영수증 내성 강화**: 5자리 연도 오인식 자동 복구로 날짜 누락 해소 + `blur_score` 경고로 사용자 검수 포인트 명확화
* **오류 침묵(Silent Failure) 차단**: 잘못된 사업자번호나 부가세 불일치가 경고 없이 통과되던 위험 제거

### 4. 기술적 요소를 추가한 이유
* 경량 모바일 한글 OCR(`korean_PP-OCRv5_mobile_rec`)만으로는 초점 흐림이나 말린 영수증에서 자잘한 숫자/글자 오류가 불가피하므로, **모델 출력을 그대로 믿지 않는 도메인 검증·복구 레이어**가 필수적입니다.
* `blur_score`, `business_number_valid`, `LineItem.barcode`는 향후 SaaS 전환 시 **① 재촬영 안내 UX, ② 국세청/캐시 DB 상호명 자동 보정, ③ 바코드 기반 상품명 100% 자동 매칭**의 직접적인 입력 데이터로 활용됩니다.

---

## v0.1.5 (`46a0715`) — 범용 한국 POS 포맷 · 바코드 · 면세/과세 혼합 · 모폴로지 조명 보정

### 1. 수정된 부분
* `engine/config.py`: `line_y_tolerance_ratio` 미세 조정 (`0.6 → 0.48`)
* `engine/converter.py`: 단순 가우시안 블러 조명 보정을 축소 모폴로지 팽창(`cv2.dilate`) 기반 흰 종이 배경 추정으로 교체
* `engine/parser.py`: 품목 끝 바코드(8~14자리) 오탐 방지, 대괄호/띄어쓰기 상호 라벨 정제, 표 헤더 오탐 방지(`총품목수량` 제외), 면세+과세 공급가액 합산, 하이픈 없는 10자리 사업자번호 및 8자리 압축 날짜(`YYYYMMDD`) 지원, 단가×수량=금액 산술 수량 복구, 신뢰도·산술 기반 총합계 선택, 추출 필드 기준 저신뢰도 검증
* `tests/test_parser.py`: 가상 샘플 기반 범용 단위 테스트 확장 (총 8건)

### 2. 기술적으로 추가된 요소
* **모폴로지 흰 종이 표면 추정 (`cv2.dilate` + `cv2.GaussianBlur`)**: 굵은 2배 확대 글꼴(`합계`, `받을금액`)의 검은 잉크를 배경 평균에 섞지 않고 순수 그림자만 제거
* **면세 + 과세 분리 집계 (`exempt_subtotal` + `taxable_subtotal`)**
* **신뢰도·회계 일치 기반 총합계 랭킹 (`_pick_best_total`)** 및 **산술 기반 수량 오인식(`1↔7`) 교정**

### 3. 이전 버전(`09864a1`) 대비 개선점
* 마트 영수증의 13자리 바코드가 금액으로 오탐되던 치명적 버그 제거
* 상호명 없는 영수증에서 표 헤더나 환불 안내문이 상호명으로 들어가던 오탐 제거
* 2배 확대 굵은 합계 줄과 행 간격이 좁은 대형마트 영수증에서 `부가세`/`합계` 줄 분리가 안정화됨
* 장식 문구 때문에 발생하던 불필요한 저신뢰도 경고 해소

### 4. 기술적 요소를 추가한 이유
* 다양한 업종(카페·식당·편의점·대형마트)의 실전 영수증은 포맷 편차가 크므로, 특정 매장 규칙 대신 **표준 회계 불변식과 범용 POS 구조**로 확장성을 확보하기 위함입니다.

---

## v0.1.4 (`09864a1`) — 특정 샘플 과적합 제거 및 범용 조명·4열 할인 파서 정리

### 1. 수정된 부분
* `engine/config.py`, `engine/converter.py`, `engine/__init__.py`, `main.py`: `normalize_lighting` 옵션 추가
* `engine/parser.py`: `단가 | 수량 | 할인 | 금액` 4열 구조 지원, 천 단위 쉼표 공백/점(`53, 817`, `59.200`)·유니코드 대시(`–`) 날짜 정규화, 수량 `1개` 오인식(`↓개` 등) 복구, 환불/교환 안내문 필터 추가, 특정 샘플 맞춤 오타 하드코딩 삭제
* `tests/test_parser.py`: 실제 영수증 데이터 전면 삭제 및 가상 샘플 테스트로 교체

### 2. 기술적으로 추가된 요소
* **4열 할인 품목 검산 (`단가 * 수량 - 할인 == 금액`)**
* **OCR 숫자·날짜 구분자 정규화 (`_normalize_number_spacing`)**
* **상단 환불 정책 문구 필터 (`_POLICY_SKIP_KEYWORDS`)**

### 3. 이전 버전(`a023520`) 대비 개선점
* 특정 영수증 샘플에 대한 과적합 및 개인 결제 정보 노출 위험을 완전히 제거
* 할인 열이 포함된 한국 표준 POS 영수증에서 수량·단가가 밀리던 오류 해결

### 4. 기술적 요소를 추가한 이유
* 오픈소스 공개 및 SaaS 백엔드 운영 시 불특정 다수의 영수증에 일관되게 동작해야 하며, 테스트 코드에도 개인정보가 남지 않아야 하기 때문입니다.

---

## v0.1.3 (`a023520`) — 한글 OCR 붕괴 수정 · 자동 크롭 · 기울기 보정 · 원문 뷰어

### 1. 수정된 부분
* `engine/config.py`: `use_textline_orientation=False`, `use_doc_orientation_classify=False`, `auto_crop_receipt=True`, `max_image_side=1600`, 탐지 임계값(`text_det_thresh=0.25`, `text_det_box_thresh=0.45`, `text_det_unclip_ratio=1.6`) 최적화
* `engine/converter.py`: RGB→BGR 채널 수정, 책상 배경 자동 크롭(`_auto_crop_receipt_bgr`) 추가
* `engine/ocr_paddle.py`: 텍스트 박스 4꼭짓점(`rec_polys`) 기반 기울기 각도 추정 및 좌표 수평 역회전(De-skew) 추가
* `engine/parser.py`: 띄어쓰기 라벨(`합 계`, `부 가 세`), `단가|수량|금액` 순서, 2줄 품목, `부가세 과세물품가액` 우선순위 버그 수정
* `main.py`: 우측 **OCR 인식 원문 뷰어** 및 전처리 토글·재인식 버튼 추가

### 2. 기술적으로 추가된 요소
* **다각형 기울기 중앙값 기반 좌표 역회전(Polygon Skew De-skewing)**
* **Otsu 기반 밝은 영수증 용지 자동 크롭**
* **PaddleX BGR 채널 규격 정렬**

### 3. 이전 버전(`1a08316`) 대비 개선점
* `PP-LCNet_x1_0_textline_ori`가 정상 한글·숫자를 180° 뒤집던 치명적 버그 제거로 한글 인식 복구
* 5° 이상 기울어진 사진에서도 좌측 품목명과 우측 금액이 정확히 같은 줄로 매칭됨
* 고화소 폰 사진 처리 시간 70초 이상 → ~15초로 4~5배 단축

### 4. 기술적 요소를 추가한 이유
* 실사진 영수증은 스캔 문서와 달리 배경 여백과 미세 기울기가 항상 존재하므로, 이미지 재추론 없이 좌표 수준에서 수평을 맞추고 불필요한 배경 연산을 제거해야 실용 속도와 정확도를 동시에 얻을 수 있습니다.

---

## v0.1.2 (`1a08316`) — Poppler 없는 PDF 렌더링 (`pypdfium2`)

### 1. 수정된 부분
* `engine/converter.py`, `pyproject.toml`, `requirements.txt`, `tests/test_converter.py`

### 2. 기술적으로 추가된 요소
* `pypdfium2` 기반 인메모리/경로 PDF 다중 페이지 렌더링 (`pdf2image`는 선택적 폴백)

### 3. 이전 버전(`02c5e22`) 대비 개선점
* macOS(`brew install poppler`)나 Linux(`apt install poppler-utils`) 등 외부 OS 바이너리 설치 없이 PDF 영수증/거래명세서 즉시 처리 가능

### 4. 기술적 요소를 추가한 이유
* 향후 SaaS Docker 컨테이너 배포 및 로컬 사용자 설치 시 시스템 의존성 오류를 없애기 위함입니다.

---

## v0.1.1 (`02c5e22`) — 초기 엔진 아키텍처 구축 (Clean-room)

### 1. 수정된 부분
* `engine/` 패키지(`config`, `schemas`, `converter`, `ocr_paddle`, `parser`, `exporter`), `main.py`, `examples/cli_demo.py`, `tests/test_parser.py`, `pyproject.toml` 신규 작성

### 2. 기술적으로 추가된 요소
* UI(`main.py`)와 완전 분리된 **무상태(Stateless) 메모리 기반(`bytes`/`np.ndarray`/`BytesIO`) 코어 엔진**
* `PaddleOCR` 3.x(`korean_PP-OCRv5_mobile_rec`, `PP-OCRv5_server_det`) 지연 로딩 래퍼 및 좌표 기반 줄 정렬
* `요약` / `품목상세` 2개 시트 엑셀 내보내기(`xlsxwriter`) 및 로컬 검수 Tkinter GUI

### 3. 이전 버전 대비 개선점
* 참고 프로젝트(`Invoice_ocr`)의 로컬 디스크 하드코딩, Tesseract 저인식률, 실선 표 의존성, 라이선스 미명시 한계를 제거하고 MIT 라이선스 기반으로 재설계

### 4. 기술적 요소를 추가한 이유
* 로컬 검수 앱으로 즉시 테스트하면서도, 추후 FastAPI + 비동기 워커 기반 SaaS 백엔드에 `engine/` 패키지를 수정 없이 그대로 이식할 수 있는 구조를 선제적으로 확보하기 위함입니다.
