# notification-service image (POC 4, Stage 5). The same two-stage pattern as python-validator's Dockerfile: the
# libraries are installed in a first image, and only they and the code are copied into a slim runtime image, run as a
# user without root rights.

# --- Stage 1: install the libraries. confluent-kafka and psycopg-binary come as wheels with their C parts compiled in
# (librdkafka, libpq), so no compiler and no system package is needed.
FROM python:3.14-slim AS builder
WORKDIR /build
ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1
COPY requirements.txt .
RUN pip install --no-cache-dir --upgrade pip && \
    pip install --no-cache-dir --user -r requirements.txt

# --- Stage 2: run.
FROM python:3.14-slim AS runner
# Debian's security fixes at build time (ADR-012), as in python-validator.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*
# No package manager in a running service (as in python-validator: pip's vendored libraries had a CVE).
RUN python -m pip uninstall --yes pip
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1
ENV PATH=/home/appuser/.local/bin:$PATH
RUN groupadd -r appgroup && useradd -r -g appgroup -m appuser
COPY --from=builder /root/.local /home/appuser/.local
# Only what runs: the code, and Alembic's settings and migrations (the job notification-db-migrate runs them from this
# image). Not tests/, not setup/ (the database script is run by the administrator's psql, not by this image).
COPY app ./app
COPY alembic.ini ./
COPY migrations ./migrations
RUN chown -R appuser:appgroup /app /home/appuser/.local
USER appuser
EXPOSE 8087
# One process: uvicorn serves /health and the read endpoint; the application starts the Kafka consumer on a thread.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8087"]
