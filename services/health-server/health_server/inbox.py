"""Filesystem coordination for the optional plaintext summary Inbox."""

from contextlib import contextmanager
import fcntl
import logging
import os
from pathlib import Path
import re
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
        marker = path / _MARKER
        if path.is_symlink() or marker.is_symlink() or not marker.is_file():
            continue
        try:
            with directory_lock(path, wait=False) as locked:
                if locked and marker.is_file():
                    _discard_staging(path)
        except FileNotFoundError:
            # The publisher or another cleaner already removed this directory.
            continue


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
