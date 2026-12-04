# CampusFlow-Engine
Engineering Backend — PaddleOCR(3.x) 기반 영수증 OCR 및 엑셀 정산 엔진

로컬 Tkinter 검수 GUI 실행과 향후 SaaS 백엔드(FastAPI + 비동기 워커) 연동을 모두 수용할 수 있도록 코어 엔진(`engine/`)과 UI(`main.py`)를 분리해 구성했습니다.

## 주요 특징
- **Clean-room MIT 구조**: 외부 유료 LLM API 없이 로컬 무료 오픈소스(`PaddleOCR`, Apache 2.0)로 동작합니다.
- **메모리 기반 파이프라인**: 파일 경로뿐 아니라 `bytes` 입력 및 `BytesIO` 엑셀 출력을 지원해 SaaS API 워커에 바로 이식할 수 있습니다.
- **좌표 기반 줄 정렬 & 자동 검산**: `OcrToken` 좌표로 줄을 재구성하고, 품목 합계와 총합계 차액(`ReceiptValidation`)을 자동 검증합니다.
- **내장 회전/구김 보정 지원**: PaddleOCR 3.x의 `use_doc_orientation_classify` 및 선택적 `use_doc_unwarping` 옵션을 활용합니다.

## 빠른 시작

> **Python 3.13 권장** (지원 범위 3.10 ~ 3.13). macOS 기본 `python3`는 3.9라 import 단계에서 실패합니다.
> PaddlePaddle 휠이 3.13까지만 배포되어 3.14 이상에서는 OCR 엔진을 설치할 수 없습니다. 저장소의 `.python-version`이 3.13을 지정합니다.

Python 3.13 설치 (macOS, 택1):
```bash
uv python install 3.13          # uv 사용 시
brew install python@3.13        # Homebrew 사용 시
```

가상환경 생성 및 설치:
```bash
python3.13 -m venv .venv && source .venv/bin/activate   # uv 사용 시: uv venv --python 3.13 .venv
python -m pip install -e .
python -m pip install paddlepaddle   # OCR 런타임(CPU). GPU는 paddlepaddle-gpu. paddleocr가 자동 설치하지 않습니다.
python examples/cli_demo.py path/to/receipt.jpg
```

로컬 검수 GUI 실행:
```bash
python main.py
```

단위 테스트 실행 (PaddleOCR 모델 다운로드 없이 fixture 기반 검증):
```bash
python -m unittest discover -s tests  # .venv 활성화 상태에서
```

## 라이선스 고지
- 본 프로젝트(`CampusFlow-Engine`)는 `MIT License`를 따릅니다.
- OCR 엔진으로 사용하는 `PaddleOCR` 및 `PaddlePaddle`은 `Apache License 2.0`을 따릅니다.
