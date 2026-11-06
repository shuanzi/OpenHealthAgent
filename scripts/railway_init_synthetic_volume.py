"""Initialize the two private directories on RW2's fresh Railway volume, then drop root."""

import os
import stat
import sys
from pathlib import Path


def fail():
    raise RuntimeError("unexpected synthetic volume layout or ownership")


def initialize():
    if (
        os.geteuid() != 0
        or os.getenv("RAILWAY_ENVIRONMENT_NAME") != "synthetic"
        or os.getenv("RAILWAY_SERVICE_NAME") != "health-server"
        or os.getenv("HEALTH_SERVER_DEPLOYMENT_PROFILE") != "railway-synthetic"
        or os.getenv("RAILWAY_VOLUME_MOUNT_PATH") != "/data"
        or not any(
            row.split()[4] == "/data"
            for row in Path("/proc/self/mountinfo").read_text().splitlines()
        )
    ):
        fail()

    flags = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
    volume = os.open("/data", flags)
    try:
        root = os.fstat(volume)
        if root.st_uid != 0 or root.st_mode & 0o022:
            fail()
        if set(os.listdir(volume)) - {"lost+found", "db", "inbox"}:
            fail()
        for name in ("db", "inbox"):
            try:
                os.mkdir(name, 0o700, dir_fd=volume)
            except FileExistsError:
                pass
            directory = os.open(name, flags, dir_fd=volume)
            try:
                info = os.fstat(directory)
                if info.st_dev != root.st_dev or stat.S_IMODE(info.st_mode) != 0o700:
                    fail()
                if (info.st_uid, info.st_gid) == (10001, 10001):
                    continue
                if info.st_uid != 0 or os.listdir(directory):
                    fail()
                os.fchown(directory, 10001, 10001)
            finally:
                os.close(directory)
    finally:
        os.close(volume)


if __name__ == "__main__":
    try:
        initialize()
        os.setgroups([])
        os.setgid(10001)
        os.setuid(10001)
        if os.getresuid() != (10001,) * 3 or os.getresgid() != (10001,) * 3:
            fail()
        print("RW2 volume initialized; runtime uid/gid=10001", flush=True)
        os.execv(sys.executable, [sys.executable, "-m", "health_server.railway_runtime"])
    except (OSError, RuntimeError):
        sys.exit("RW2 volume initialization refused")
