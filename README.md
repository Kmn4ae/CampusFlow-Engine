# CampusFlow-Engine
Engineering Backend — PaddleOCR(3.x) 기반 영수증 OCR 및 엑셀 정산 엔진

코어 엔진(`engine/`)과 SaaS 백엔드(FastAPI, `api/`)를 분리해 구성했습니다. 검수 화면은 CampusFlow-Web이 맡습니다.

## 주요 특징
- **Clean-room MIT 구조**: 외부 유료 LLM API 없이 로컬 무료 오픈소스(`PaddleOCR`, Apache 2.0)로 동작합니다.
- **메모리 기반 파이프라인**: 파일 경로뿐 아니라 `bytes` 입력 및 `BytesIO` 엑셀 출력을 지원해 SaaS API 워커에 바로 이식할 수 있습니다.
- **좌표 기반 줄 정렬 & 자동 검산**: `OcrToken` 좌표로 줄을 재구성하고, 품목 합계와 총합계 차액(`ReceiptValidation`)을 자동 검증합니다.
- **내장 회전/구김 보정 지원**: PaddleOCR 3.x의 `use_doc_orientation_classify` 및 선택적 `use_doc_unwarping` 옵션을 활용합니다.

## 빠른 시작

> Python **3.11 ~ 3.13** 필요 (3.14는 `paddlepaddle` 미지원) (macOS 기본 `python3`는 3.9라 import 단계에서 실패합니다). 권장 버전은 **3.13**입니다 (`.python-version`). 아래 `python3.13`은 설치된 3.11+ 실행 파일로 바꿔 쓸 수 있습니다 (`python3.13 --version`으로 확인).
> pyenv 사용자: `.python-version`이 3.13을 지정하므로, 3.13 없이 다른 버전(예: 3.12)을 쓰려면 먼저 `pyenv shell 3.12`로 이 셸의 버전을 바꾼 뒤 진행하세요.

```bash
python3.13 -m venv .venv && source .venv/bin/activate
python -m pip install -e .
python examples/cli_demo.py path/to/receipt.jpg
```

API 서버 실행:
```bash
python -m pip install -e '.[api]'
uvicorn api.app:app --port 8000
```

단위 테스트 실행 (PaddleOCR 모델 다운로드 없이 fixture 기반 검증):
```bash
python -m unittest discover -s tests  # .venv 활성화 상태에서
```

## 운영 서버

`Dockerfile`은 `requirements.lock`에 고정한 버전과 OCR 모델 3개를 담은 x86-64 Linux 이미지를 만듭니다. CI는 PR마다 이 이미지를 만들고, 인터넷을 끊은 채 가상 영수증 두 장을 읽혀 봅니다(`scripts/smoke_ocr.py`).

```bash
docker build -t campusflow-engine .
docker run -p 8000:8000 --env SUPABASE_URL --env SUPABASE_PUBLISHABLE_KEY --env CORS_ORIGINS --env ENABLE_HSTS campusflow-engine
```

| 환경변수 | 값 |
| --- | --- |
| `SUPABASE_URL` | Supabase 프로젝트 주소 |
| `SUPABASE_PUBLISHABLE_KEY` | publishable 키 |
| `CORS_ORIGINS` | 웹 사이트 주소(`https://`부터, 끝에 `/` 없이). 여러 개면 쉼표로 나눕니다. 사이트 주소를 바꾸면 여기도 바꿉니다 |
| `ENABLE_HSTS` | HTTPS로만 열리는 서버면 `true` |

- API는 사용자의 로그인 토큰으로만 조회합니다. `SUPABASE_SECRET_KEY`는 서버에 넣지 않습니다.
- 인스턴스와 워커는 하나만 둡니다. 요청 횟수 제한을 프로세스 메모리에서 셉니다.
- 메모리 4GiB, vCPU 2개를 권합니다. GitHub Actions에서 재어 보니 품목 26개짜리 영수증 한 장에 약 7초, 사진 72장을 이어서 읽은 뒤 OCR과 큰 HEIC 사진 변환 2건이 겹칠 때 최대 약 1.9GB였습니다. 줄이 많은 결산 PDF를 함께 만들면 더 늘어납니다.
- Google Cloud Run에서는 GitHub 저장소를 연결하고 빌드 유형을 Dockerfile로 고릅니다. 포트는 `PORT`를 따르고, 로그인은 API가 확인하므로 서비스는 공개 액세스로 엽니다. 최대 인스턴스는 1로 둡니다.

패키지를 바꿀 때는 `pyproject.toml`을 고친 뒤 고정 목록을 다시 만듭니다. 다른 패키지의 버전은 그대로 남습니다.

```bash
uv pip compile pyproject.toml --extra api --python-version 3.13 --python-platform x86_64-manylinux_2_28 --generate-hashes -o requirements.lock
```

## 라이선스 고지
- 본 프로젝트(`CampusFlow-Engine`)는 `MIT License`를 따릅니다.
- OCR 엔진으로 사용하는 `PaddleOCR` 및 `PaddlePaddle`은 `Apache License 2.0`을 따릅니다.
