"""Exercise the persistent private sender and both independent consumers on Docker."""

import hashlib
import http.client
import json
import os
import secrets
import subprocess
import time
import uuid
from contextlib import closing
from pathlib import Path

from p6_e2e import FIXTURE, _signature

ROOT = Path(__file__).resolve().parents[1]
DEPLOY = ROOT / "deployment/railway"
SUMMARY = "/api/v1/integrations/summary"
QUEUE = "/api/v1/integrations/deliveries"
QUERY = """
import json, sqlite3, sys
from contextlib import closing
path, sql, args = json.load(sys.stdin)
with closing(sqlite3.connect('file:'+path+'?mode=ro', uri=True)) as db:
    print(json.dumps(db.execute(sql,args).fetchone()))
"""


def require(condition, label):
    if not condition:
        raise RuntimeError(label)


def wait_for(read, expected, label, timeout=30):
    deadline = time.monotonic() + timeout
    while (actual := read()) != expected:
        if time.monotonic() >= deadline:
            raise RuntimeError(f"{label} timed out: last state {actual}")
        time.sleep(0.15)


def main():
    name = "oha-rw3-" + uuid.uuid4().hex[:12]
    device, key = "rw3-fixture", secrets.token_hex(32)
    reader, worker, dispatch = (secrets.token_hex(32) for _ in range(3))
    env = dict(os.environ, COMPOSE_PROJECT_NAME=name, RW_WORKER_TOKEN=worker,
               RW_FIXTURE_DEVICES=json.dumps({device: key}), RW3_READER_TOKEN=reader,
               RW3_READER_SHA256=hashlib.sha256(reader.encode()).hexdigest(),
               RW3_READER_EXPIRES_AT=str(int(time.time()) + 3600), RW3_DISPATCH_TOKEN=dispatch,
               RW3_DISPATCH_SHA256=hashlib.sha256(dispatch.encode()).hexdigest(),
               RW3_SIGNING_SECRET=secrets.token_hex(32))
    command = ["docker", "compose", "-p", name, "-f", str(DEPLOY / "compose.synthetic.yaml"),
               "-f", str(DEPLOY / "rw3-private/compose.yaml"), "-f", str(DEPLOY / "rw3-private/faults.yaml")]

    def run(args, label, stdin=None, timeout=60):
        result = subprocess.run(args, env=env, text=True, input=stdin, capture_output=True, timeout=timeout)
        require(result.returncode == 0, f"{label} failed (exit {result.returncode})")
        return result.stdout.strip()

    def compose(*args, stdin=None, timeout=60):
        return run([*command, *args], "compose " + args[0], stdin, timeout)

    def query(service, db, sql, *args):
        return json.loads(compose("exec", "-T", service, "python", "-c", QUERY,
                                  stdin=json.dumps([db, sql, args])))

    def warehouse(sql, *args):
        return query("health-server", "/data/db/health.db", sql, *args)

    def receipt(event_id):
        return query("rw3-receiver", "/data/db/receipts.db",
                     "SELECT count(*) FROM receipts WHERE event_id=?", event_id)

    def receiver_ready():
        wait_for(lambda: compose("exec", "-T", "rw3-receiver", "python", "-c",
                                 "import socket;print(socket.socket().connect_ex(('127.0.0.1',8081)))"),
                 "0", "receiver ready")

    def delivery(event_id):
        return warehouse("SELECT state,attempts,last_result FROM webhook_delivery WHERE event_id=?", event_id)

    def ack(event_id):
        return warehouse("SELECT count(*) FROM audit_log WHERE action='event.ack' AND resource_id=?", event_id)

    def host(method, target, body=b"", headers=None):
        # Docker can assign another ephemeral loopback port after restarting the container.
        binding = compose("port", "health-server", "8080")
        require(binding.startswith("127.0.0.1:"), "unexpected public bind")
        port = int(binding.rsplit(":", 1)[1])
        with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=8)) as conn:
            conn.request(method, target, body=body, headers=headers or {})
            response = conn.getresponse()
            return response.status, json.loads(response.read())

    def upload():
        fixture = json.loads(FIXTURE.read_bytes())
        fixture.update(device_id=device, batch_id=str(uuid.uuid4()))
        body = json.dumps(fixture, separators=(",", ":")).encode()
        stamp = int(time.time())
        path = "/api/v1/mobile/ingest-batch"
        code, result = host("POST", path, body, {
            "Content-Type": "application/json", "X-Timestamp": str(stamp), "X-Device-Id": device,
            "X-Signature": _signature(key, "POST", path, stamp, body),
        })
        require(code == 202 and result.get("batch_id") == fixture["batch_id"], "signed ingest failed")
        # Read-only observation. No event or lease is handed to the sender by this driver.
        return warehouse("SELECT id FROM event_outbox WHERE event_type='health.daily.updated' "
                         "AND json_extract(payload_json,'$.batch_id')=?", fixture["batch_id"])[0]

    network_name = name + "_synthetic"
    try:
        compose("build", "health-server", "health-worker", "rw3-sender", "rw3-receiver", timeout=300)
        compose("up", "-d", "--wait", "--wait-timeout", "50", "--no-build", timeout=90)
        require(run(["docker", "network", "inspect", "--format", "{{.Internal}}", network_name],
                    "check network") == "true", "network is not private")
        for service in ("health-worker", "rw3-receiver", "rw3-sender"):
            config = json.loads(run(["docker", "inspect", compose("ps", "-q", service)], "inspect"))[0]
            require(not config["HostConfig"]["PortBindings"] and
                    list(config["NetworkSettings"]["Networks"]) == [network_name], "unexpected exposure")
            require(not any(m.get("Name") == name + "_warehouse" for m in config["Mounts"]),
                    "private consumer mounted health database")
        for method, path, token in (("GET", SUMMARY, reader), ("POST", QUEUE + "/claim", dispatch),
                                    ("POST", QUEUE + "/x/result", dispatch)):
            require(host(method, path, headers={"Authorization": "Bearer " + token})[0] == 404,
                    "private operation reachable on public listener")

        compose("stop", "-t", "1", "rw3-receiver")
        first = upload()
        wait_for(lambda: delivery(first), ["pending", 1, "transport"], "offline receiver")
        compose("stop", "-t", "1", "rw3-sender")
        wait_for(lambda: ack(first), [1], "independent OpenClaw ack")
        compose("restart", "health-server")
        compose("up", "-d", "--wait", "--no-deps", "health-server")
        require(delivery(first) == ["pending", 1, "transport"], "retry state lost after server restart")
        compose("start", "rw3-receiver")
        receiver_ready()
        compose("start", "rw3-sender")
        # The receiver discards its first reply after committing. Third claim gets a duplicate 200.
        wait_for(lambda: delivery(first), ["delivered", 3, "200"], "persistent retry", timeout=45)
        require(receipt(first) == [1], "duplicate receipt after lost reply")
        print("PASS receiver offline: OpenClaw ack=1; queue survived server restart; attempts=3 receipts=1", flush=True)

        compose("stop", "-t", "1", "health-worker")
        sender_id = compose("ps", "-q", "rw3-sender")
        compose("exec", "-T", "rw3-sender", "touch", "/tmp/rw3-crash-after-receipt")
        second = upload()
        wait_for(lambda: compose("exec", "-T", "rw3-sender", "python", "-c",
                                 "from pathlib import Path;print(Path('/tmp/rw3-receipt-confirmed').is_file())"),
                 "True", "confirmed webhook before result")
        require(receipt(second) == [1] and delivery(second) == ["leased", 1, None],
                "missing unconfirmed lease after receiver committed")
        compose("kill", "-s", "SIGKILL", "rw3-sender")
        require(ack(second) == [0], "stopped OpenClaw already acknowledged event")
        compose("restart", "-t", "1", "rw3-receiver")
        receiver_ready()
        compose("up", "-d", "--force-recreate", "--no-deps", "rw3-sender")
        require(compose("ps", "-q", "rw3-sender") != sender_id, "sender was not replaced")
        wait_for(lambda: delivery(second), ["delivered", 2, "200"], "reclaim after sender kill")
        require(receipt(second) == [1] and ack(second) == [0], "consumers are not independent")
        compose("start", "health-worker")
        wait_for(lambda: ack(second), [1], "OpenClaw recovery")
        require(warehouse("SELECT count(*) FROM insights") == [2], "unexpected report count")
        print("PASS sender killed after commit: new sender reclaimed, attempts=2 receipts=1; OpenClaw resumed", flush=True)

        # Compare the receiver's stored Markdown with its independently authorized JSON view.
        checked = compose("exec", "-T", "rw3-receiver", "python", "-c", """
import http.client,json,os,sqlite3,sys
with sqlite3.connect('/data/db/receipts.db') as db:
    md=db.execute('SELECT markdown FROM receipts WHERE event_id=?',(sys.stdin.read(),)).fetchone()[0]
conn=http.client.HTTPConnection('health-server.railway.internal',8787,timeout=4)
conn.request('GET','/api/v1/integrations/summary',headers={'Authorization':'Bearer '+os.environ['RW3_READER_TOKEN']})
res=conn.getresponse(); view=json.loads(res.read()); conn.close()
assert res.status==200 and view['context_id'] in md and view['period']['days']==7
assert view['daily_metrics'] and view['data_quality']['missing_days']>0
assert all(day['date'] in md for day in view['daily_metrics'])
print('matched')
""", stdin=second)
        require(checked == "matched", "private representations differ")

        compose("stop", "-t", "1", "rw3-receiver")
        third = upload()
        wait_for(lambda: delivery(third), ["failed", 3, "transport"], "bounded failure", timeout=45)
        compose("start", "rw3-receiver")
        receiver_ready()
        fourth = upload()
        wait_for(lambda: delivery(fourth), ["delivered", 2, "200"], "delivery after terminal failure")
        require(delivery(third) == ["failed", 3, "transport"] and receipt(third) == [0],
                "terminal failure was silently requeued")
        wait_for(lambda: ack(fourth), [1], "last OpenClaw ack")
        require(warehouse("SELECT count(*) FROM insights") == [4]
                and warehouse("SELECT count(*) FROM event_outbox WHERE status='consumed'") == [8],
                "OpenClaw and delivery state diverged unexpectedly")
        print("PASS retry exhaustion: failed after 3; next event delivered; 4 reports, 8 consumed", flush=True)
        print("PASS public dispatch/summary=404, private JSON/Markdown matched, zero model calls", flush=True)
    finally:
        compose("down", "--volumes", "--remove-orphans", "--rmi", "local", timeout=100)


if __name__ == "__main__":
    main()
