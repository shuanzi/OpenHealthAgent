"""Check the RW1 Compose network and its loopback publication without contacting external hosts."""

import http.client
import json
import re
import subprocess
import time
import uuid

from p6_e2e import _signature


def verify_networks(compose, name):
    def inspect(kind, object_id, field):
        output = subprocess.check_output(
            [
                "docker",
                kind,
                "inspect",
                "--format",
                "{{json ." + field + "}}",
                object_id,
            ],
            text=True,
            timeout=10,
        )
        return json.loads(output)

    private, loopback = name + "_synthetic", name + "_loopback"
    if not inspect("network", private, "Internal") or inspect(
        "network", loopback, "Internal"
    ):
        raise RuntimeError("unexpected bridge isolation")
    for service, networks, published in (
        ("health-server", {private, loopback}, {"8080/tcp"}),
        ("health-worker", {private}, set()),
    ):
        cid = compose("ps", "-q", service).stdout.strip()
        interfaces = inspect("container", cid, "NetworkSettings.Networks")
        ports = inspect("container", cid, "NetworkSettings.Ports")
        mounts = inspect("container", cid, "Mounts")
        volumes = {m["Destination"] for m in mounts if m["Type"] == "volume"}
        expected_volumes = {"/data"} if service == "health-server" else set()
        if volumes != expected_volumes or any(
            m["RW"] for m in mounts if m["Type"] == "bind"
        ):
            raise RuntimeError(
                "unexpected data volume or writable bind mount for " + service
            )
        if (
            interfaces.keys() != networks
            or {p for p, bindings in ports.items() if bindings} != published
        ):
            raise RuntimeError("unexpected network or published port for " + service)
        if service == "health-server":
            bindings = ports["8080/tcp"]
            if len(bindings) != 1 or bindings[0]["HostIp"] != "127.0.0.1":
                raise RuntimeError("unexpected host binding for 8080")
            bridge_ip = interfaces[loopback]["IPAddress"]
    # Use the actual bridge IP so that a DNS error cannot count as an access denial.
    probe = """
import socket, sys
with socket.socket() as s:
    s.settimeout(2)
    try:
        s.connect((sys.argv[1], 8787))
    except (ConnectionRefusedError, TimeoutError):
        sys.exit(0)
    sys.exit(1)
"""
    result = subprocess.run(
        [
            "docker",
            "run",
            "--rm",
            "--platform",
            "linux/amd64",
            "--network",
            loopback,
            "--entrypoint",
            "python",
            name + "-health-server",
            "-c",
            probe,
            bridge_ip,
        ],
        capture_output=True,
        check=False,
        timeout=15,
    )
    if result.returncode:
        raise RuntimeError("private port isolation check failed")
    print(
        "bridge checks passed: only host 127.0.0.1 -> 8080, private 8787 isolated, worker internal only",
        flush=True,
    )


def verify_egress_guards(compose):
    # Both canaries target loopback. Even a broken guard cannot send them off-host.
    server_probe = """
import runpy, socket
runpy.run_path('/rw1/server_egress.py')
with socket.socket() as s:
    try:
        s.connect(('127.0.0.1', 8080))
    except PermissionError as exc:
        if str(exc) != 'synthetic server egress denied': raise
    else:
        raise SystemExit(1)
"""
    worker_probe = """
try {
  await fetch('http://127.0.0.1:8080/healthz', {redirect: 'error'});
  process.exitCode = 1;
} catch (error) {
  if (error.message !== 'synthetic worker egress denied') throw error;
}
"""
    for service, command in (
        ("health-server", ["python", "-c", server_probe]),
        (
            "health-worker",
            [
                "node",
                "--import",
                "/rw1/worker_egress.mjs",
                "--input-type=module",
                "-e",
                worker_probe,
            ],
        ),
    ):
        result = compose("exec", "-T", service, *command)
        if result.stderr.splitlines().count("rw1-unexpected-egress") != 1:
            raise RuntimeError("missing egress denial for " + service)
    print(
        "unknown outbound targets denied by server socket and worker fetch guards",
        flush=True,
    )


def verify_host(compose, device, key, worker, payload):
    port = compose("port", "health-server", "8080").stdout.strip()
    if not re.fullmatch(r"127\.0\.0\.1:[1-9][0-9]{0,4}", port):
        raise RuntimeError("host loopback mapping unavailable")

    def request(expected, method, path, body=b"", headers=None):
        # Direct loopback only. Ignore HTTP proxies and never follow a redirect.
        conn = http.client.HTTPConnection(port, timeout=3)
        try:
            conn.request(method, path, body, headers or {})
            response = conn.getresponse()
            if response.status != expected:
                raise RuntimeError(
                    f"loopback check expected {expected}, received {response.status}"
                )
            return response.read()
        finally:
            conn.close()

    def signed(method, path, body=b""):
        stamp = int(time.time())
        return {
            "Content-Type": "application/json",
            "X-Device-ID": device,
            "X-Timestamp": str(stamp),
            "X-Signature": _signature(key, method, path, stamp, body),
        }

    if json.loads(request(200, "GET", "/healthz")) != {"status": "ok"}:
        raise RuntimeError("unexpected host readiness")
    request(
        404, "GET", "/api/v1/openclaw/context", headers={"X-OpenClaw-Token": worker}
    )
    ingest = "/api/v1/mobile/ingest-batch"
    # Re-sign the in-flight batch from before SIGTERM, then submit a fresh batch.
    body = json.dumps(payload).encode()
    request(202, "POST", ingest, body, signed("POST", ingest, body))
    batch_id = str(uuid.uuid4())
    body = json.dumps({**payload, "batch_id": batch_id}, separators=(",", ":")).encode()
    request(202, "POST", ingest, body, signed("POST", ingest, body))
    target = "/api/v1/mobile/sync-status?device_id=" + device
    headers = signed("GET", target)
    request(401, "GET", target)
    request(200, "GET", target, headers=headers)
    request(401, "GET", target, headers=headers)
    print(
        "host healthz 200, signed ingest 202, signed sync 200, unsigned/replayed sync 401, private route 404",
        flush=True,
    )
    return batch_id
