FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app

WORKDIR /app

COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

COPY app/ /app/

# Deterministically materialize the pre-evolution v1 production SQLite database
RUN python /app/data/seed_legacy.py /app/data/legacy_prod.db && \
    pytest -q /app/tests_legacy

CMD ["/bin/bash"]
