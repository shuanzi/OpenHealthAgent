"""Build and exercise two amd64 containers with a fresh private synthetic warehouse."""

import argparse
import json
import os
import re
import secrets
import select
import subprocess
import sys
import time
import uuid
from pathlib import Path

from p6_e2e import FIXTURE, SubprocessPrivacyGuard, _privacy_markers
from railway_network_checks import verify_egress_guards, verify_host, verify_networks

ROOT = Path(__file__).resolve().parents[1]
COMPOSE = ROOT / "deployment/railway/compose.synthetic.yaml"


def run(*, internal_only=False):
    name = "oha-rw1-" + uuid.uuid4().hex[:12]
    worker = secrets.token_hex(32)
    device = "fixture-" + uuid.uuid4().hex
    key = secrets.token_hex(32)
    env = dict(
        os.environ, RW_WORKER_TOKEN=worker, RW_FIXTURE_DEVICES=json.dumps({device: key})
    )
    cmd = ["docker", "compose", "--project-name", name, "-f", str(COMPOSE)]

    def compose(*args, stdin=None, check=True):
        result = subprocess.run(
            [*cmd, *args],
            input=stdin,
            env=env,
            text=True,
            capture_output=True,
            check=False,
            timeout=300,
        )
        if check and result.returncode:
            raise RuntimeError("compose step failed: " + args[0])
        return result

    def query(sql):
        script = "import sqlite3,sys;print(sqlite3.connect('/data/db/health.db').execute(sys.stdin.read()).fetchone()[0])"
        return int(
            compose(
                "exec", "-T", "health-server", "python", "-c", script, stdin=sql
            ).stdout
        )

    def verify_internal():
        # Client process receives only a fresh synthetic device identity via stdin.
        script = (Path(__file__).with_name("railway_container_probe.py")).read_text()
        proc = subprocess.run(
            [
                "docker",
                "run",
                "--rm",
                "-i",
                "--platform",
                "linux/amd64",
                "--network",
                name + "_synthetic",
                "--entrypoint",
                "python",
                name + "-health-server",
                "-c",
                script,
            ],
            input=json.dumps({"id": device, "key": key, "payload": payload}),
            text=True,
            capture_output=True,
            check=False,
            timeout=100,
        )
        if proc.returncode:
            # Probe uses only fixed assertion labels. Do not print requests or tracebacks.
            label = proc.stderr.strip().splitlines()[-1:] or ["missing result"]
            if label[0].startswith("probe: "):
                raise RuntimeError(label[0])
            frames = re.findall(r'File "<string>", line (\d+)', proc.stderr)
            kind = re.match(r"[A-Za-z.]+(?:Error|Exception|Timeout)", label[0])
            raise RuntimeError(
                f"container probe exit {proc.returncode}, lines {frames}, "
                f"category {kind.group() if kind else 'process failure'}"
            )
        print(proc.stdout.strip(), flush=True)

    def verify_startup():
        settings = json.loads(compose("config", "--format", "json").stdout)["services"][
            "health-server"
        ]["environment"]
        probe = Path(__file__).with_name("railway_startup_probe.py").read_text()
        for mode, mounts in [
            ("unmounted", []),
            ("scratch", ["--tmpfs", "/data:uid=10001,gid=10001,mode=0700"]),
        ]:
            # Forward env names only on the command line. Never log expanded Compose settings.
            keys = [arg for key in settings for arg in ("--env", key)]
            proc = subprocess.run(
                [
                    "docker",
                    "run",
                    "--rm",
                    "--network",
                    "none",
                    "--platform",
                    "linux/amd64",
                    *mounts,
                    *keys,
                    "--entrypoint",
                    "python",
                    name + "-health-server",
                    "-c",
                    probe,
                    mode,
                ],
                env={**os.environ, **settings},
                check=False,
                capture_output=True,
                text=True,
                timeout=20,
            )
            if proc.returncode:
                raise RuntimeError("startup fail-closed check failed: " + mode)
        print(
            "missing/unwritable volume, path escape, invalid credentials/profile and occupied ports rejected",
            flush=True,
        )

    def terminate_during_upload():
        script = Path(__file__).with_name("railway_drain_probe.py").read_text()
        args = [
            "docker",
            "run",
            "--rm",
            "-i",
            "--platform",
            "linux/amd64",
            "--network",
            name + "_synthetic",
            "--entrypoint",
            "python",
            name + "-health-server",
            "-c",
            script,
        ]
        with subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        ) as client:
            try:
                batch = {**payload, "batch_id": str(uuid.uuid4())}
                client.stdin.write(
                    json.dumps({"id": device, "key": key, "payload": batch}) + "\n"
                )
                client.stdin.flush()
                if (
                    not select.select([client.stdout], [], [], 12)[0]
                    or client.stdout.readline().strip() != "receiving-body"
                ):
                    raise RuntimeError("in-flight request did not reach receive")
                compose(
                    "exec",
                    "-T",
                    "health-worker",
                    "node",
                    "--import",
                    "/rw1/worker_egress.mjs",
                    "--input-type=module",
                    "-e",
                    "import {clientFromEnv} from '/app/lib/client.mjs'; await clientFromEnv().contextGet();",
                )
                compose("kill", "-s", "SIGTERM", "health-server")
                client.stdin.write("finish\n")
                client.stdin.flush()
                if client.wait(timeout=12):
                    raise RuntimeError("in-flight transaction did not drain")
                return batch
            finally:
                if client.poll() is None:
                    client.kill()

    def wait_count(sql, minimum, *, attempts=35):
        for _ in range(attempts):
            if query(sql) >= minimum:
                return
            time.sleep(1)
        raise RuntimeError("persistent state did not converge")

    def verify_report_recovery():
        # Faults affect only this run's fresh volume. Keep the real worker, DB and file writer.
        def server_python(code, stdin=None):
            return compose(
                "exec", "-T", "health-server", "python", "-c", code, stdin=stdin
            )

        def mutate(sql):
            server_python(
                "import sqlite3,sys; db=sqlite3.connect('/data/db/health.db'); "
                "db.executescript(sys.stdin.read()); db.close()",
                stdin=sql,
            )

        eligible = query(
            "SELECT count(*) FROM event_outbox WHERE event_type != 'health.raw.ingested'"
        )
        if eligible == 0:
            raise RuntimeError("missing fixture events for recovery")
        mutate(
            "CREATE TRIGGER rw1_block BEFORE INSERT ON insights BEGIN SELECT RAISE(ABORT,'fixture'); END;"
        )
        compose("up", "-d", "health-worker")
        for _ in range(30):
            if (
                "event processing failed"
                in compose("logs", "--no-color", "health-worker").stdout
            ):
                break
            time.sleep(1)
        else:
            raise RuntimeError("missing negative control for report DB write")
        compose("stop", "health-worker")
        acks = "SELECT count(*) FROM audit_log WHERE action='event.ack'"
        if query("SELECT count(*) FROM insights") or query(acks):
            raise RuntimeError("failed DB write produced report or ack")
        # Expire the first test lease immediately. Leave the second one to expire naturally.
        mutate(
            "DROP TRIGGER rw1_block; UPDATE event_outbox SET next_retry_at=NULL WHERE status='pending';"
        )
        target = "/data/inbox/openclaw/today-brief.json"
        server_python(f"from pathlib import Path; Path('{target}').mkdir(parents=True)")
        compose("up", "-d", "health-worker")
        wait_count("SELECT count(*) FROM insights", eligible)
        compose("kill", "-s", "SIGKILL", "health-worker")
        if query(acks):
            raise RuntimeError("failed file materialization was acknowledged")
        server_python(f"from pathlib import Path; Path('{target}').rmdir()")
        compose("up", "-d", "health-worker")
        wait_count(
            "SELECT NOT EXISTS(SELECT 1 FROM event_outbox WHERE status!='consumed')",
            1,
            attempts=85,
        )
        if (
            query("SELECT count(*) FROM insights") != eligible
            or query(acks) != eligible
        ):
            raise RuntimeError(
                "restarted worker duplicated or lost reports or acknowledgements"
            )
        server_python(
            f"import json; from pathlib import Path; assert json.loads(Path('{target}').read_text())['report_id']"
        )
        print(
            "report DB/file failure, worker kill after commit, lease recovery and unique report/ack checks passed",
            flush=True,
        )

    payload = json.loads(FIXTURE.read_text())
    payload["device_id"] = device
    payload["batch_id"] = str(uuid.uuid4())
    try:
        compose("build")
        image_guard = SubprocessPrivacyGuard(_privacy_markers(payload, key, worker))
        for service in ("health-server", "health-worker"):
            image = name + "-" + service
            for cmdline in (
                ["docker", "image", "inspect", image],
                [
                    "docker",
                    "image",
                    "history",
                    "--no-trunc",
                    "--format",
                    "{{.CreatedBy}}",
                    image,
                ],
            ):
                image_guard.capture(subprocess.check_output(cmdline, timeout=10))
        image_guard.require_clean()
        verify_startup()
        compose("up", "-d", "--wait", "--wait-timeout", "55", "health-server")
        # Both probes must fail without the warehouse, and must not recreate an empty DB.
        db, hidden = "/data/db/health.db", "/data/db/rw1-offline.db"
        compose("exec", "-T", "health-server", "mv", db, hidden)
        try:
            probe = """
              for (const target of [':8080/healthz', ':8787/readyz']) {
                const r = await fetch('http://health-server.railway.internal' + target);
                if (r.status !== 503 || (await r.json()).status !== 'unavailable') process.exit(1);
              }
            """
            compose(
                "run",
                "--no-deps",
                "--rm",
                "-T",
                "health-worker",
                "node",
                "--input-type=module",
                "-e",
                probe,
            )
            compose("exec", "-T", "health-server", "test", "!", "-e", db)
        finally:
            compose("exec", "-T", "health-server", "mv", hidden, db)
        verify_internal()
        memory = compose(
            "exec",
            "-T",
            "health-server",
            "cat",
            "/sys/fs/cgroup/memory.peak",
            "/sys/fs/cgroup/memory.max",
        ).stdout.split()
        if (
            len(memory) != 2
            or not 0 < int(memory[0]) <= int(memory[1]) == 512 * 1024**2
        ):
            raise RuntimeError("server peak memory exceeded the configured limit")
        print(f"server peak memory {int(memory[0]) // 1024**2} MiB under 512 MiB limit")
        if query("SELECT count(*) FROM ingest_batches") != 2:
            raise RuntimeError("unexpected batch count after replay and rejection")
        if query("SELECT count(*) FROM health_samples WHERE is_deleted=1") != 1:
            raise RuntimeError("missing tombstone")
        if not query("SELECT count(*) FROM event_outbox WHERE status='pending'"):
            raise RuntimeError("missing backlog while worker offline")
        verify_report_recovery()
        if not internal_only:
            verify_networks(compose, name)
        verify_egress_guards(compose)
        # Only the controlled worker process handles its token and aggregated context.
        context_check = """
          import {clientFromEnv} from '/app/lib/client.mjs';
          const client = clientFromEnv();
          const context = await client.contextGet();
          if (context.data_quality?.partial_authorization !== true) process.exit(1);
          for (const [method, path] of [
            ['GET', '/readyz'], ['GET', '/api/v1/openclaw/context'], ['GET', '/api/v1/openclaw/events?consumer=health-assistant'],
            ['POST', '/api/v1/openclaw/reports'], ['POST', '/api/v1/openclaw/events/fixture/ack'],
            ['POST', '/api/v1/openclaw/audit'],
          ]) {
            const headers = {'X-OpenClaw-Token':client.token, 'Host':'internal', 'X-Forwarded-Host':'internal'};
            const denied = await fetch('http://health-server.railway.internal:8080' + path,
              {method, headers, redirect:'error'});
            if (denied.status !== 404) process.exit(2);
            if (path === '/readyz') continue;
            const badToken = await fetch('http://health-server.railway.internal:8787' + path,
              {method, headers:{'X-OpenClaw-Token':'invalid'}, redirect:'error'});
            if (badToken.status !== 401) process.exit(3);
          }
        """
        cross_check = compose(
            "exec",
            "-T",
            "health-worker",
            "node",
            "--input-type=module",
            "-e",
            context_check,
            check=False,
        )
        if cross_check.returncode:
            raise RuntimeError(
                f"worker context or route matrix failed (code {cross_check.returncode})"
            )
        drained_batch = terminate_during_upload()
        compose("stop", "health-worker")
        cid = compose("ps", "--all", "--quiet", "health-server").stdout.strip()
        stopped = subprocess.run(
            ["docker", "wait", cid],
            capture_output=True,
            text=True,
            check=True,
            timeout=35,
        )
        if stopped.stdout.strip() != "0":
            raise RuntimeError(
                "server did not exit cleanly after SIGTERM: " + stopped.stdout.strip()
            )
        compose("up", "-d", "--wait", "--wait-timeout", "55", "health-server")
        if query("SELECT count(*) FROM ingest_batches") != 3:
            raise RuntimeError("in-flight write or volume lost on restart")
        compose("up", "-d", "health-worker")
        markers = _privacy_markers(payload, key, worker) | {drained_batch["batch_id"]}
        if internal_only:
            print("internal-only run; loopback publication NOT_RUN")
        else:
            markers.add(verify_host(compose, device, key, worker, drained_batch))
            if query("SELECT count(*) FROM ingest_batches") != 4:
                raise RuntimeError(
                    "unexpected persisted count after host signed ingest"
                )
        wait_count(
            "SELECT NOT EXISTS(SELECT 1 FROM event_outbox WHERE status!='consumed')", 1
        )
        print(
            "server/worker restart retained the warehouse; final event backlog zero",
            flush=True,
        )
        logs = compose("logs", "--no-color").stdout
        if "rw1-unexpected-egress" in logs:
            raise RuntimeError("synthetic runtime attempted unknown egress")
        guard = SubprocessPrivacyGuard(markers)
        guard.capture(logs)
        guard.require_clean()
        print(
            "container chain, replay, persisted report/ack, restart and log checks passed",
            flush=True,
        )
    finally:
        compose("down", "--volumes", "--remove-orphans", "--rmi", "local")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--internal-only",
        action="store_true",
        help="skip the separate host publication gate",
    )
    try:
        run(internal_only=parser.parse_args().internal_only)
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        print("RW1 check failed:", error, file=sys.stderr)
        sys.exit(1)
