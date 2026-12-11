FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# 非 root で動かす。生成した保守用パスワードの置き場所（appuser だけが読める）
RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser \
    && install -d -o appuser -g appuser -m 700 /run/lab_maint

COPY nursecall.py registry.py ./
RUN chown -R appuser:appuser /app

USER appuser
EXPOSE 8000
CMD ["uvicorn", "nursecall:app", "--host", "0.0.0.0", "--port", "8000"]
