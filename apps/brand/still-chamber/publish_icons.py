"""发布已完成的整批图标；每个文件原子替换，发布失败或中断时恢复原文件。"""

import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile

staging, repo = map(Path, sys.argv[1:])
pending = {}
backups = {}
published = []
temporary = []


def interrupted(signum, _frame):
    # 生成工具被中断时回滚发布，防止留下一批只替换了部分文件的资源。
    raise SystemExit(128 + signum)


def sibling_copy(source, target):
    blocked = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
    signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
    try:
        descriptor, name = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent)
        os.close(descriptor)
        path = Path(name)
        temporary.append(path)
    finally:
        signal.pthread_sigmask(signal.SIG_UNBLOCK, blocked)
    shutil.copyfile(source, path)
    path.chmod(0o644)
    return path


for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(signum, interrupted)

try:
    # 先把所有新文件和备份准备在目标同一文件系统，避免跨卷 rename。
    for source in sorted(p for p in staging.rglob("*") if p.is_file()):
        target = repo / source.relative_to(staging)
        target.parent.mkdir(parents=True, exist_ok=True)
        pending[target] = sibling_copy(source, target)
        backups[target] = sibling_copy(target, target) if target.exists() else None
    for target, prepared in pending.items():
        os.replace(prepared, target)
        published.append(target)
except BaseException:
    # 回滚期间忽略重复信号，让第一次中断的恢复与临时文件清理完成。
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_IGN)
    for target in reversed(published):
        backup = backups[target]
        try:
            if backup is None:
                target.unlink(missing_ok=True)
            else:
                os.replace(backup, target)
        except OSError as exc:
            if backup is not None and backup in temporary:
                temporary.remove(backup)
            print(f"回滚失败，已保留备份 {backup}: {exc}", file=sys.stderr)
    raise
finally:
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_IGN)
    for path in temporary:
        path.unlink(missing_ok=True)
