"""Bounded reads and same-directory, identity-checked profile publication."""

import hashlib
import os
import secrets
import stat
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


def replace(path: Path, before: Snapshot | None, data: bytes) -> Snapshot:
    ensure_private_directory(path.parent)
    require_private_parent(path.parent)
    parent = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    tmp = ".bridge-" + secrets.token_hex(16)
    try:
        fd = os.open(
            tmp,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
            dir_fd=parent,
        )
        try:
            staged = _stage(fd, data)
            require_path_identity(path.parent / tmp, staged)
            _check(path, parent, before)
            if before:
                os.replace(tmp, path.name, src_dir_fd=parent, dst_dir_fd=parent)
            else:
                # Never overwrite a late creator of a previously missing file.
                os.link(
                    tmp,
                    path.name,
                    src_dir_fd=parent,
                    dst_dir_fd=parent,
                    follow_symlinks=False,
                )
                os.unlink(tmp, dir_fd=parent)
            require_path_identity(path, staged)
            installed = Snapshot(data, _identity(os.fstat(fd)))
            try:
                os.fsync(parent)
            except OSError as exc:
                raise PublicationError(installed) from exc
            return installed
        finally:
            try:
                if os.path.samestat(
                    os.fstat(fd), os.stat(tmp, dir_fd=parent, follow_symlinks=False)
                ):
                    os.unlink(tmp, dir_fd=parent)
            except FileNotFoundError:
                pass
            finally:
                os.close(fd)
    finally:
        os.close(parent)


def remove(path: Path, before: Snapshot) -> None:
    parent = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        _check(path, parent, before)
        os.unlink(path.name, dir_fd=parent)
        os.fsync(parent)
    finally:
        os.close(parent)
