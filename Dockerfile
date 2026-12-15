FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    HF_HOME=/opt/huggingface \
    TRANSFORMERS_CACHE=/opt/huggingface/transformers \
    FOOD_MODEL_ID=destinykim679/food-log-mlops-swin-food101 \
    FOOD_MODEL_REVISION=d38f4f74b4b5d1a9de3e74161b84486ea7e9db8e

WORKDIR /app

RUN apt-get update \
    && apt-get install -y --no-install-recommends libgomp1 \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN python -m pip install --upgrade pip \
    && python -m pip install -r requirements.txt

COPY model.py ./
RUN mkdir -p data/uploads /opt/huggingface

# Download the production model while building and verify that it can infer.
RUN python - <<'PY'
from pathlib import Path
from PIL import Image
from model import classify

sample = Path('/tmp/model-smoke.jpg')
Image.new('RGB', (224, 224), (128, 128, 128)).save(sample)
result = classify(sample)
assert result['model_version'].startswith('destinykim679/food-log-mlops-swin-food101@')
assert len(result['predictions']) == 3
print('Model smoke test passed:', result['model_version'])
sample.unlink()
PY

# 앱 코드는 모델 다운로드 레이어 뒤에 복사해 app.py 변경 시 모델 캐시를 재사용한다.
COPY app.py ./
COPY static ./static

# 배포 revision(커밋 SHA). /api/version과 X-App-Revision 헤더로 노출된다.
ARG GIT_SHA=unknown
ENV APP_REVISION=${GIT_SHA}

VOLUME ["/app/data"]
EXPOSE 8000
# /healthz는 모델 사전 로드가 끝난 뒤에만 200을 반환한다.
HEALTHCHECK --interval=15s --timeout=5s --start-period=90s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/healthz', timeout=4)"

CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8000"]
