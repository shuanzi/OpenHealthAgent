"""Verify locally built RW4 images without networking, mounts or runtime credentials."""

import argparse
import hashlib
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INTEGRATION = ROOT / "deployment/railway/rw3-private"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    sources = {
        name: hashlib.sha256((INTEGRATION / name).read_bytes()).hexdigest()
        for name in ("protocol.py", "receiver.py", "sender.py")
    }
    checks = {
        "server": ["python", "-c",
            "import os,importlib.util; from pathlib import Path; from sqlcipher3 import dbapi2; "
            "assert os.getuid()==10001; assert not Path('/data/db/health.db').exists(); "
            "assert importlib.util.find_spec('pytest') is None; assert Path('/opt/rw4/init_volume.py').is_file(); "
            "assert dbapi2.connect(':memory:').execute('PRAGMA cipher_version').fetchone()[0]"],
        "worker": ["node", "-e",
            "const fs=require('node:fs'); if(process.getuid()!==10001 || "
            "!fs.existsSync('/app/bin/openclaw-health-worker.mjs')) process.exit(1)"],
        "integration": ["python", "-c",
            "import os,hashlib,json,sys; from pathlib import Path; "
            "assert os.getuid()==10001; expected=json.load(sys.stdin); "
            "assert set(p.name for p in Path('/rw3').iterdir())==set(expected); "
            "assert all(hashlib.sha256((Path('/rw3')/p).read_bytes()).hexdigest()==h "
            "for p,h in expected.items()); assert not Path('/data/db/receipts.db').exists(); "
            "assert Path('/opt/rw4/init_volume.py').is_file(); "
            "import receiver,sender,protocol"],
    }
    images = []
    for role, command in checks.items():
        tag = f"openhealthagent-rw4-{role}:local"
        subprocess.run([
            "docker", "run", "--rm", "-i", "--platform", "linux/amd64",
            "--network", "none", "--read-only", "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges", tag, *command,
        ], input=json.dumps(sources), text=True, check=True, timeout=30)
        image_id = subprocess.check_output(
            ["docker", "image", "inspect", "--format", "{{.Id}}", tag], text=True
        ).strip()
        images.append({"role": role, "local_tag": tag, "local_image_id": image_id, "runtime_uid": 10001})
        print(f"PASS {role}: local image, non-root, no mounts or network")
    if args.report:
        args.report.write_text(json.dumps({
            "images": images, "integration_sources_sha256": sources, "published": False,
        }, indent=2) + "\n")


if __name__ == "__main__":
    main()
