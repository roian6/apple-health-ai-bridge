import os
import stat
from collections.abc import Generator
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path
from threading import RLock
from typing import Final


@dataclass(slots=True)
class DescriptorLifetime:
    # Counts overlapping access scopes; descriptors retire only after SQLite closes.
    users: int = 0
    retired: list[int] = field(default_factory=list)
    validated: dict[int, tuple[int, int, bool]] = field(default_factory=dict)
    transitions: RLock = field(default_factory=RLock)
    wal_connections: int = 0
    sidecars: set[int] = field(default_factory=set)
    journals: set[int] = field(default_factory=set)

    def track_sidecar(self, fd: int, path: Path) -> None:
        self.sidecars.add(fd)
        if path.name.endswith("-journal"):
            self.journals.add(fd)

    def connection_closed(self, *, wal_attached: bool) -> None:
        # Called under transitions, after SQLite close. Access scopes can
        # overlap indefinitely even when no SQLite connection remains.
        if wal_attached:
            self.wal_connections -= 1
        # SQLite locks the database and WAL shared memory, never the rollback
        # journal. A completed transaction can unlink a journal even while
        # another connection remains open. Keep all WAL descriptors pinned
        # until last close, and always retain linked files.
        candidates = self.journals if self.wal_connections else self.sidecars
        with _MUTEX:
            for fd in candidates.intersection(self.retired):
                entry = os.fstat(fd)
                if entry.st_nlink:
                    continue
                self.retired.remove(fd)
                self.sidecars.remove(fd)
                self.journals.discard(fd)
                _ = self.validated.pop(fd, None)
                _ = _OWNERS.pop((entry.st_dev, entry.st_ino), None)
                os.close(fd)


_MUTEX: Final = RLock()
_OWNERS: Final[dict[Path | tuple[int, int], DescriptorLifetime]] = {}
_CURRENT: Final[ContextVar[DescriptorLifetime | None]] = ContextVar(
    "database_descriptors",
    default=None,
)
_MAX_RETIRED: Final = 256
# A save validates the database and up to three sidecars three times, plus
# the database flock. Leave the rest of the budget to primary operations
# when a reader pins those descriptors across multiple background saves.
_BACKGROUND_LIMIT: Final = 16


def resolve_database_path(path: Path, *, strict: bool = False) -> Path:
    try:
        return path.resolve(strict=strict)
    except (RuntimeError, OSError, ValueError):
        message = "database path is unavailable"
        raise OSError(message) from None


@contextmanager
def database_descriptor_lifetime(
    db_path: Path, *, background: bool = False
) -> Generator[None, None, None]:
    with _MUTEX:
        path = resolve_database_path(db_path)
        try:
            entry = db_path.stat(follow_symlinks=False)
            identity = (entry.st_dev, entry.st_ino)
        except FileNotFoundError:
            identity = None
        owner = _OWNERS.get(identity) if identity is not None else None
        owner = owner or _OWNERS.get(path) or DescriptorLifetime()
        limit = _BACKGROUND_LIMIT if background else _MAX_RETIRED
        if owner.users + len(owner.retired) >= limit:
            message = "database descriptor lifetime is busy"
            raise BlockingIOError(message)
        owner.users += 1
        _OWNERS[path] = owner
        if identity is not None:
            _OWNERS[identity] = owner
    token = _CURRENT.set(owner)
    try:
        yield
    finally:
        _CURRENT.reset(token)
        with _MUTEX:
            owner.users -= 1
            if owner.users == 0:
                for fd in owner.retired:
                    os.close(fd)
                for key in [key for key, value in _OWNERS.items() if value is owner]:
                    del _OWNERS[key]


def current_descriptor_lifetime() -> DescriptorLifetime:
    owner = _CURRENT.get()
    if owner is None:
        message = "database access lock required"
        raise RuntimeError(message)
    return owner


def borrow_database_descriptor(path: Path, *, writable: bool) -> int | None:
    """Reuse only idle, previously validated descriptors of the same access mode."""
    owner = _CURRENT.get()
    if owner is None:
        return None
    try:
        entry = path.stat(follow_symlinks=False)
    except FileNotFoundError:
        return None
    access = os.R_OK | os.W_OK if writable else os.R_OK
    if not stat.S_ISREG(entry.st_mode) or not os.access(path, access):
        return None
    key = (entry.st_dev, entry.st_ino, writable)
    with _MUTEX:
        if _OWNERS.get((entry.st_dev, entry.st_ino)) is not owner:
            return None
        for index, fd in enumerate(owner.retired):
            if owner.validated.get(fd) == key:
                # The caller repeats ownership, link and path identity checks.
                # Remove it from circulation until that scope retires it again.
                return owner.retired.pop(index)
    return None


def register_database_descriptor(
    fd: int, *, writable: bool, sidecar: Path | None
) -> None:
    owner = _CURRENT.get()
    if owner is None:
        return
    entry = os.fstat(fd)
    identity = (entry.st_dev, entry.st_ino)
    with _MUTEX:
        existing = _OWNERS.setdefault(identity, owner)
        if existing is not owner:
            message = "database identity changed during descriptor acquisition"
            raise OSError(message)
        owner.validated[fd] = (*identity, writable)
        if sidecar is not None:
            owner.track_sidecar(fd, sidecar)


def retire_database_descriptor(
    fd: int, *, database_file: bool = True, vanished_sidecar: Path | None = None
) -> None:
    # POSIX closes release *all* process record locks on this inode, including
    # SQLite's locks. Keep validation/flock descriptors until the last connection
    # and access scope has finished; SQLite manages its own descriptors separately.
    with _MUTEX:
        entry = os.fstat(fd)
        owner = _OWNERS.get((entry.st_dev, entry.st_ino))
        if owner is None and database_file:
            owner = _CURRENT.get()
            # A sidecar unlinked between open and validation is eligible for
            # cleanup, never reuse. Preserve any existing inode owner's locks.
            if (
                owner is not None
                and vanished_sidecar is not None
                and not entry.st_nlink
            ):
                owner.track_sidecar(fd, vanished_sidecar)
        if owner is None:
            os.close(fd)
        else:
            owner.retired.append(fd)
