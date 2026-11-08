FROM python:3.12-slim-bookworm@sha256:6a0e06f5ba0b373d051aabd3fffb9b873f27f9a2a3a14bcbe37dee6f0e3bbc70 AS runtime-base
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/app/services/health-server
COPY deployment/railway/health-server/requirements-runtime.lock /tmp/runtime.lock
COPY deployment/railway/rw4-secure/requirements.lock /tmp/cipher.lock
RUN pip install --disable-pip-version-check --no-cache-dir --require-hashes -r /tmp/runtime.lock && pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: --require-hashes -r /tmp/cipher.lock && mkdir -p /data/db /data/inbox && chown -R 10001:10001 /data && chmod 0700 /data /data/db /data/inbox
COPY services/health-server/health_server /app/services/health-server/health_server
COPY contracts/schema_contract_v1.sql contracts/schema_contract_v2.sql contracts/schema_rw3_private_delivery.sql contracts/schema_rw4_storage.sql /app/contracts/
COPY deployment/railway/rw4-secure/init_volume.py /opt/rw4/init_volume.py
USER 10001:10001
CMD ["python", "-m", "health_server.railway_runtime"]

FROM runtime-base AS validation
USER root
COPY requirements-dev.txt /tmp/test-requirements.txt
RUN pip install --disable-pip-version-check --no-cache-dir -r /tmp/test-requirements.txt
USER 10001:10001

# Railway's default build must deploy runtime, never the validation stage.
FROM runtime-base AS runtime
