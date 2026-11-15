FROM python:3.12-slim-bookworm@sha256:6a0e06f5ba0b373d051aabd3fffb9b873f27f9a2a3a14bcbe37dee6f0e3bbc70
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/app
COPY deployment/railway/relay/requirements-runtime.lock /tmp/runtime.lock
RUN pip install --disable-pip-version-check --no-cache-dir --only-binary=:all: --require-hashes -r /tmp/runtime.lock
COPY services/health-server/health_server/__init__.py services/health-server/health_server/relay_*.py services/health-server/health_server/http_protocol.py /app/health_server/
COPY scripts/rm5_boundary_probe.py scripts/rm5_execution_slots.py scripts/phone_results_remote_probe.py /app/
USER 10001:10001
CMD ["python", "-c", "import os,subprocess,sys; sys.exit(subprocess.run([sys.executable,'/app/rm5_boundary_probe.py'],input=os.environ['RM5_PROBE_CONFIG'].encode()).returncode)"]
