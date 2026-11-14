FROM python:3.12-slim-bookworm@sha256:6a0e06f5ba0b373d051aabd3fffb9b873f27f9a2a3a14bcbe37dee6f0e3bbc70 AS runtime-base
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/app
COPY deployment/railway/relay/requirements-runtime.lock /tmp/runtime.lock
RUN pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: --require-hashes -r /tmp/runtime.lock && mkdir /data && chown 10001:10001 /data && chmod 0700 /data
COPY services/health-server/health_server/__init__.py services/health-server/health_server/relay_*.py services/health-server/health_server/http_protocol.py /app/health_server/
COPY deployment/railway/relay/init_volume.py /opt/rm5/init_volume.py
USER 10001:10001
EXPOSE 8080
CMD ["python", "-m", "health_server.relay_runtime"]

FROM runtime-base AS validation
USER root
COPY deployment/railway/relay/requirements-test.lock /tmp/test.lock
RUN pip install --disable-pip-version-check --no-cache-dir --require-hashes -r /tmp/test.lock
COPY scripts/relay_queue_tests /validation/tests
COPY scripts/relay_runtime_probe.py /validation/runtime_probe.py
COPY fixtures/relay_result_v1_vectors.json /fixtures/relay_result_v1_vectors.json
USER 10001:10001
CMD ["python", "-m", "pytest", "-q", "-c", "/dev/null", "--noconftest", "-p", "no:cacheprovider", "/validation/tests"]

# The default output is the runtime, with no validation entrypoint or tests.
FROM runtime-base AS runtime
