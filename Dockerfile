# The API server for x86-64 Linux. CI builds this image and reads two receipts with it (scripts/smoke_ocr.py).
FROM python:3.13-slim-trixie

# OpenCV needs libGL and glib, PaddlePaddle needs OpenMP
RUN apt-get update \
    && apt-get install -y --no-install-recommends libgl1 libglib2.0-0t64 libgomp1 \
    && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home app
WORKDIR /app

COPY requirements.lock .
RUN pip install --no-cache-dir --require-hashes -r requirements.lock

COPY api api
COPY engine engine

# The OCR models are part of the image: a starting server downloads nothing. A fixed folder, because Cloud Run changes HOME.
# Running them once here stops the build if they cannot run; the checksums stop it if they are not the models we tested.
ENV PYTHONUNBUFFERED=1 \
    PADDLE_PDX_CACHE_HOME=/opt/paddlex \
    PADDLE_PDX_DISABLE_MODEL_SOURCE_CHECK=True
COPY models.sha256 /opt/paddlex/official_models/
RUN python -c "import numpy as np; from engine.ocr_paddle import PaddleOcrBackend; b = PaddleOcrBackend(); b.recognize_pages(b.unwarp([np.full((64, 64, 3), 255, np.uint8)]))" \
    && cd /opt/paddlex/official_models && sha256sum -c models.sha256

USER app
# One worker: the request limits are counted in this process's memory
CMD ["sh", "-c", "exec uvicorn api.app:app --host 0.0.0.0 --port ${PORT:-8000} --workers 1"]
