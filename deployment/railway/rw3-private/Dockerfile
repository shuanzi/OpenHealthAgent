FROM python:3.12-slim-bookworm@sha256:6a0e06f5ba0b373d051aabd3fffb9b873f27f9a2a3a14bcbe37dee6f0e3bbc70
WORKDIR /rw3
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY deployment/railway/rw3-private/protocol.py deployment/railway/rw3-private/receiver.py deployment/railway/rw3-private/sender.py ./
COPY deployment/railway/rw4-secure/init_volume.py /opt/rw4/init_volume.py
RUN mkdir -p /data/db && chown -R 10001:10001 /data && chmod 0700 /data /data/db
USER 10001:10001
CMD ["python", "/rw3/receiver.py"]
