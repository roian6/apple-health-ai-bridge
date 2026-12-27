"""Bounded reads and same-filesystem, identity-checked profile publication."""

import ctypes
import errno
import hashlib
import os
import secrets
import stat
import sys
from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Final

from health_bridge.cli_installation import check_parent, present
from health_bridge.private_files import (
    PRIVATE_FILE_MODE,
    ensure_private_directory,
    require_private_parent,
)
from health_bridge.storage._database_lock_files import require_path_identity

LIMIT: Final = 1024 * 1024


class UnsupportedError(OSError):
    """Atomic publication is unavailable on this filesystem."""


class ChangedError(ValueError):
    """The selected file changed while editing."""


@dataclass(frozen=True, slots=True)
class Snapshot:
    data: bytes = field(repr=False)
    identity: tuple[int, ...]

    @property
    def digest(self) -> str:
        return hashlib.sha256(self.data).hexdigest()


class PublicationError(OSError):
    """The rename completed but the parent directory did not sync."""

    def __init__(self, saved: Snapshot) -> None:
        super().__init__()
        self.saved: Snapshot = saved


def _identity(info: os.stat_result) -> tuple[int, ...]:
    if (
        info.st_uid != os.geteuid()
        or not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or info.st_mode & 0o022
        or not info.st_mode & stat.S_IWUSR
        or not info.st_mode & stat.S_IRUSR
        or info.st_size > LIMIT
    ):
        raise ValueError
    return (
        info.st_dev,
        info.st_ino,
        info.st_ctime_ns,
        info.st_mtime_ns,
        info.st_size,
        info.st_mode,
    )


def read(path: Path, *, private: bool = False) -> Snapshot | None:
    check_parent(path.parent)
    if path.parent.resolve() != path.parent:
        raise ValueError
    if not present(path):
        return None
    info = path.lstat()
    initial = _identity(info)
    if private and stat.S_IMODE(info.st_mode) != PRIVATE_FILE_MODE:
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        if _identity(os.fstat(fd)) != initial:
            raise ChangedError
        data = os.read(fd, LIMIT + 1)
        if (
            len(data) != info.st_size
            or _identity(path.lstat()) != initial
            or _identity(os.fstat(fd)) != initial
        ):
            raise ChangedError
        return Snapshot(data, initial)
    finally:
        os.close(fd)


def _check(path: Path, parent: int, before: Snapshot | None) -> None:
    require_path_identity(path.parent, os.fstat(parent))
    if read(path) != before:
        raise ChangedError
    require_path_identity(path.parent, os.fstat(parent))
    if (
        before
        and _identity(os.stat(path.name, dir_fd=parent, follow_symlinks=False))
        != before.identity
    ):
        raise ChangedError


def _stage(fd: int, data: bytes) -> os.stat_result:
    os.fchmod(fd, 0o600)
    if len(data) > LIMIT or os.write(fd, data) != len(data):
        raise OSError
    os.fsync(fd)
    return os.fstat(fd)


def _rename(src: int, name: str, dst: int, target: str, *, swap: bool) -> None:
    # Directory-bound variants keep both parents pinned on Linux and Darwin.
    # RENAME_EXCHANGE and RENAME_SWAP both use 2. Exclusive moves use
    # RENAME_NOREPLACE (Linux) or RENAME_EXCL (Darwin).
    try:
        symbol, exclusive = {"linux": ("renameat2", 1), "darwin": ("renameatx_np", 4)}[
            sys.platform
        ]
        function: Callable[[int, bytes, int, bytes, int], int] = ctypes.CFUNCTYPE(
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_uint,
            use_errno=True,
        )((symbol, ctypes.CDLL(None, use_errno=True)))
    except (KeyError, AttributeError, OSError) as exc:
        raise UnsupportedError from exc
    if function(
        src, os.fsencode(name), dst, os.fsencode(target), 2 if swap else exclusive
    ):
        error = ctypes.get_errno()
        if error in {errno.ENOSYS, errno.ENOTSUP, errno.EINVAL}:
            raise UnsupportedError
        if error in {errno.EEXIST, errno.ENOENT}:
            raise ChangedError
        raise OSError(error, "Atomic rename failed")


@contextmanager
def _staging(path: Path, parent: int) -> Generator[tuple[Path, int], None, None]:
    """Keep displaced entries private. Never sweep an unresolved late save."""
    name = ".bridge-" + secrets.token_hex(16)
    os.mkdir(name, 0o700, dir_fd=parent)
    folder = path.parent / name
    directory = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        require_path_identity(folder, os.fstat(directory))
        yield folder / "profile", directory
    finally:
        try:
            require_path_identity(folder, os.fstat(directory))
            os.rmdir(name, dir_fd=parent)
        except OSError as exc:
            if exc.errno != errno.ENOTEMPTY:
                raise
        finally:
            os.close(directory)


def _matches(path: Path, expected: Snapshot) -> bool:
    # A rename can change ctime. Recheck every other field and the exact
    # bytes, including for in-place edits that keep the original inode.
    try:
        moved = read(path)
    except (ValueError, OSError):
        return False
    return (
        moved is not None
        and moved.identity[:2] == expected.identity[:2]
        and moved.identity[3:] == expected.identity[3:]
        and moved.data == expected.data
    )


def _publish(path: Path, parent: int, before: Snapshot | None, data: bytes) -> Snapshot:
    with _staging(path, parent) as (tmp, directory):
        fd = os.open(
            tmp.name,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
            dir_fd=directory,
        )
        try:
            try:
                staged = Snapshot(data, _identity(_stage(fd, data)))
                _check(path, parent, before)
                require_path_identity(tmp, os.fstat(fd))
                _rename(directory, tmp.name, parent, path.name, swap=before is not None)
            except (ValueError, OSError):
                # The rename did not commit. Discard only our own staging file.
                require_path_identity(tmp, os.fstat(fd))
                os.unlink(tmp.name, dir_fd=directory)
                raise
            if before and not _matches(tmp, before):
                # Restore the late save only over our own publication. If a
                # second save races the exchange, preserve both versions.
                if _matches(path, staged):
                    try:
                        _rename(directory, tmp.name, parent, path.name, swap=True)
                    except OSError as exc:
                        raise ChangedError from exc
                    if _matches(tmp, staged):
                        os.unlink(tmp.name, dir_fd=directory)
                raise ChangedError
            if before:
                os.unlink(tmp.name, dir_fd=directory)
            if not _matches(path, staged):
                raise ChangedError
            return Snapshot(data, _identity(os.fstat(fd)))
        finally:
            os.close(fd)


def replace(path: Path, before: Snapshot | None, data: bytes) -> Snapshot:
    ensure_private_directory(path.parent)
    require_private_parent(path.parent)
    parent = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        installed = _publish(path, parent, before, data)
        try:
            os.fsync(parent)
        except OSError as exc:
            raise PublicationError(installed) from exc
        return installed
    finally:
        os.close(parent)


def remove(path: Path, before: Snapshot) -> None:
    parent = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with _staging(path, parent) as (tmp, directory):
            _check(path, parent, before)
            _rename(parent, path.name, directory, tmp.name, swap=False)
            if not _matches(tmp, before):
                # Never overwrite a second editor's save at the public path.
                try:
                    _rename(directory, tmp.name, parent, path.name, swap=False)
                except OSError as exc:
                    raise ChangedError from exc
                raise ChangedError
            os.unlink(tmp.name, dir_fd=directory)
            if present(path):
                raise ChangedError
        os.fsync(parent)
    finally:
        os.close(parent)
