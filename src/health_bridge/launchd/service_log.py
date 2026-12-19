"""Bound the LaunchAgent's existing private stderr file without replacing its inode."""

from __future__ import annotations

import os
import stat
import sys
from contextlib import contextmanager, redirect_stderr
from io import TextIOBase
from pathlib import Path
from threading import Lock
from typing import TYPE_CHECKING, Final, final

from typing_extensions import override

from health_bridge.launchd.models import service_paths
from health_bridge.private_files import PRIVATE_FILE_MODE, require_private_parent

if TYPE_CHECKING:
    from collections.abc import Generator

_MAX_BYTES: Final = 1 << 20


@final
class _ServiceLog(TextIOBase):
    def __init__(self, fd: int, path: Path) -> None:
        super().__init__()
        self._fd = fd
        self._path = path
        self._lock = Lock()

    def _size(self) -> int:
        entry = os.fstat(self._fd)
        if (
            not stat.S_ISREG(entry.st_mode)
            or entry.st_uid != os.geteuid()
            or entry.st_nlink != 1
            or stat.S_IMODE(entry.st_mode) != PRIVATE_FILE_MODE
            or not os.path.samestat(entry, self._path.lstat())
        ):
            raise PermissionError
        return entry.st_size

    def _rotate(self, size: int) -> None:
        # launchd owns the descriptor. Keep the most recent complete lines in
        # place so no archive or untracked private artifact survives uninstall.
        half = _MAX_BYTES // 2
        source = os.open(self._path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not os.path.samestat(os.fstat(source), os.fstat(self._fd)):
                raise PermissionError
            tail = os.pread(source, half, size - half).partition(b"\n")[2]
        finally:
            os.close(source)
        if self._size() != size:
            raise PermissionError
        os.ftruncate(self._fd, 0)
        _ = os.lseek(self._fd, 0, os.SEEK_SET)
        _ = os.write(self._fd, tail)

    @override
    def write(self, s: str, /) -> int:
        encoded = s.encode("utf-8")
        with self._lock:
            try:
                size = self._size()
                if len(encoded) > _MAX_BYTES // 2:
                    return len(s)
                if size + len(encoded) > _MAX_BYTES:
                    self._rotate(size)
                _ = os.lseek(self._fd, 0, os.SEEK_END)
                _ = os.write(self._fd, encoded)
            except OSError:
                # Never fall back to an unsafe or unbounded destination.
                pass
        return len(s)


def write_service_event(line: str) -> bool:
    """Bypass handlers that may have captured the original launchd fd."""
    stream = sys.stderr
    if not isinstance(stream, _ServiceLog):
        return False
    _ = stream.write(line + "\n")
    return True


@contextmanager
def bounded_service_stderr(*, managed: bool) -> Generator[None, None, None]:
    if not managed:
        yield
        return
    try:
        fd = sys.stderr.fileno()
        path = service_paths(Path.home().resolve(strict=True)).stderr_log
        # Leave terminals, journald and arbitrary shell redirections alone.
        match = os.path.samestat(os.fstat(fd), path.lstat())
    except (OSError, ValueError):
        yield
        return
    if not match:
        yield
        return
    require_private_parent(path.parent)
    with redirect_stderr(_ServiceLog(fd, path)):
        yield
