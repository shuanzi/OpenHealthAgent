"""Filesystem coordination for the optional plaintext summary Inbox."""

from contextlib import contextmanager
import fcntl
import logging
import os
from pathlib import Path
import re
import stat
from tempfile import mkdtemp
from threading import Lock, Thread


logger = logging.getLogger(__name__)
_MARKER = ".openhealth-summary"
_OUTPUT = re.compile(r"(?:[0-9]{4}-(?:[0-9]{2}-[0-9]{2}|W[0-9]{2})\.md|latest-health-context\.json)")


@contextmanager
def directory_lock(path, *, wait=True):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if wait:
                raise
            yield False
        else:
            yield True
    finally:
        os.close(fd)


def _discard_staging(path):
    # Remove the marker last so a kill during cleanup is recoverable too.
    marker = path / _MARKER
    outputs = [p for p in path.iterdir() if p != marker]
    if any(not _OUTPUT.fullmatch(p.name) or p.is_symlink() or not p.is_file() for p in outputs):
        logger.warning("unexpected staging contents, skipping Inbox cleanup")
        return
    for output in outputs:
        output.unlink()
    marker.unlink()
    path.rmdir()


def _remove_abandoned(root):
    for path in root.glob(".summary-*"):
        try:
            marker = path / _MARKER
            if not stat.S_ISDIR(path.lstat().st_mode) or not stat.S_ISREG(marker.lstat().st_mode):
                continue
            with directory_lock(path, wait=False) as locked:
                if locked and stat.S_ISREG(marker.lstat().st_mode):
                    _discard_staging(path)
        except FileNotFoundError:
            # Unmarked directory, or another process already removed it.
            continue
        except OSError as exc:
            # Only recovery of an old directory is best-effort. Errors from
            # staging or replacing the current publication must still propagate.
            logger.warning("skipping inaccessible Inbox staging directory: %s", type(exc).__name__)


@contextmanager
def inbox_staging(root):
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    _remove_abandoned(root)
    path = Path(mkdtemp(dir=root, prefix=".summary-"))
    with directory_lock(path):
        # A directory is eligible for cleanup only after its owner holds
        # the lock. Process exit releases it even after an abrupt kill.
        (path / _MARKER).touch()
        try:
            yield path
        finally:
            _discard_staging(path)


class DeferredInbox:
    """One mobile listener, at most one blocked writer and one newer snapshot."""

    def __init__(self):
        self._lock = Lock()
        self._latest = None

    def submit(self, generation, publish):
        with self._lock:
            if self._latest is None:
                Thread(target=self._drain, name="inbox-publisher", daemon=True).start()
            elif self._latest[0] >= generation:
                return
            self._latest = generation, publish

    def _drain(self):
        while True:
            with self._lock:
                generation, publish = self._latest
            try:
                publish()
            except Exception as exc:
                # Durable pending dates stay available for a later request.
                logger.warning("deferred Inbox publication failed: %s", type(exc).__name__)
            with self._lock:
                if self._latest[0] == generation:
                    self._latest = None
                    return
