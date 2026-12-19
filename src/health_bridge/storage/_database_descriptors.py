import errno
import os
import stat
from collections.abc import Generator
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path
from threading import RLock
from typing import Final, TypeAlias

_Identity: TypeAlias = tuple[int, int]
SQLITE_PRIVATE_SIDECAR_SUFFIXES: Final = ("-journal", "-wal", "-shm")


def _other_open_files(retired: set[int]) -> set[_Identity]:
    # Inspect descriptors without opening any aliases. /dev/fd also lists
    # the directory descriptor, which may already be closed during iteration.
    identities: set[_Identity] = set()
    for path in Path("/dev/fd").iterdir():
        if not path.name.isdecimal() or int(path.name) in retired:
            continue
        try:
            entry = os.fstat(int(path.name))
        except OSError as exc:
            if exc.errno != errno.EBADF:
                raise
        else:
            identities.add((entry.st_dev, entry.st_ino))
    return identities


@dataclass(slots=True)
class DescriptorLifetime:
    # Counts overlapping access scopes; descriptors retire only after SQLite closes.
    users: int = 0
    retired: list[int] = field(default_factory=list)
    validated: dict[int, tuple[int, int, bool]] = field(default_factory=dict)
    transitions: RLock = field(default_factory=RLock)
    sidecars: set[_Identity] = field(default_factory=set)

    def reclaim_unlinked_sidecars(self) -> None:
        # Even the sole user can hand off to a new scope before flock release.
        # Reclaim under transitions after every SQLite close or failed open.
        # Once unlinked, SQLite cannot reopen an inode by path. It can still
        # hold POSIX locks through an existing descriptor, so only close a
        # group of aliases if every descriptor for that inode is retired.
        with _MUTEX:
            if not self.sidecars:
                return
            candidates: dict[int, _Identity] = {}
            for fd in self.retired:
                entry = os.fstat(fd)
                identity = (entry.st_dev, entry.st_ino)
                if not entry.st_nlink and identity in self.sidecars:
                    candidates[fd] = identity
            if not candidates:
                return
            try:
                # A renamed inode can reappear at validation. Its already
                # retired aliases must not pin each other across the two sets.
                live = _other_open_files(set(candidates) | _DEFERRED)
            except OSError:
                # Without a complete inventory defer to the last access scope.
                return
            for fd, identity in candidates.items():
                if identity in live:
                    continue
                self.retired.remove(fd)
                self.sidecars.discard(identity)
                _ = self.validated.pop(fd, None)
                _ = _OWNERS.pop(identity, None)
                os.close(fd)


_MUTEX: Final = RLock()
_OWNERS: Final[dict[Path | _Identity, DescriptorLifetime]] = {}
# SQLite can attach a sidecar after validation and keep it open after a
# rename. No pathname can reliably assign such an alias to a single scope.
_DEFERRED: Final[set[int]] = set()
_CONTROL_FDS: Final[set[int]] = set()
_CURRENT: Final[ContextVar[DescriptorLifetime | None]] = ContextVar(
    "database_descriptors",
    default=None,
)
_MAX_RETIRED: Final = 256
# A save validates the database and up to three sidecars three times, plus
# the database flock. Leave the rest of the budget to primary operations
# when a reader pins those descriptors across multiple background saves.
_BACKGROUND_LIMIT: Final = 16


def register_control_descriptor(fd: int) -> None:
    # Concurrent flock users must not pin one another's retired descriptors.
    with _MUTEX:
        _CONTROL_FDS.add(fd)


def _close_unused_aliases() -> None:
    if not _DEFERRED:
        return
    if not _OWNERS:
        while _DEFERRED:
            os.close(_DEFERRED.pop())
        return
    try:
        live = _other_open_files(_DEFERRED | _CONTROL_FDS)
    except OSError:
        # Without an inventory, wait until all SQLite scopes have exited.
        return
    for fd in _DEFERRED.copy():
        entry = os.fstat(fd)
        if (entry.st_dev, entry.st_ino) not in live:
            _DEFERRED.remove(fd)
            os.close(fd)


def _database_target_owner(
    identity: _Identity, *, fd: int | None = None
) -> DescriptorLifetime | None:
    owner = _inode_owner(identity)
    if owner is not None:
        if identity not in owner.sidecars:
            return owner
    elif not _OWNERS or identity not in _other_open_files(
        set() if fd is None else {fd}
    ):
        return None
    elif fd is not None:
        # The opened file differs from the inode admitted for this database.
        message = "database path changed before SQLite open"
        raise OSError(message)
    # An unclassified live descriptor could belong to a renamed SQLite
    # sidecar. Even a failed SQLite open would close its own descriptor and
    # release the writer's process locks.
    message = "invalid database file: active SQLite sidecar"
    raise OSError(message)


def _check_database_path(path: Path) -> None:
    for suffix in SQLITE_PRIVATE_SIDECAR_SUFFIXES:
        if Path(f"{path}{suffix}") in _OWNERS or (
            path.name.endswith(suffix)
            and Path(str(path).removesuffix(suffix)) in _OWNERS
        ):
            message = "invalid database file: active SQLite sidecar path"
            raise OSError(message)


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
        _check_database_path(path)
        try:
            entry = db_path.stat(follow_symlinks=False)
            identity = (entry.st_dev, entry.st_ino)
        except FileNotFoundError:
            identity = None
        owner = _database_target_owner(identity) if identity is not None else None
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
                _DEFERRED.update(owner.retired)
                for key in [key for key, value in _OWNERS.items() if value is owner]:
                    del _OWNERS[key]
            _close_unused_aliases()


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


def register_database_descriptor(fd: int, *, writable: bool, sidecar: bool) -> None:
    owner = _CURRENT.get()
    if owner is None:
        return
    entry = os.fstat(fd)
    identity = (entry.st_dev, entry.st_ino)
    with _MUTEX:
        existing = (
            _inode_owner(identity)
            if sidecar
            else _database_target_owner(identity, fd=fd)
        )
        if existing is not None and existing is not owner:
            message = "database identity changed during descriptor acquisition"
            raise OSError(message)
        _OWNERS[identity] = owner
        owner.validated[fd] = (*identity, writable)
        if sidecar:
            owner.sidecars.add(identity)


def _inode_owner(identity: _Identity) -> DescriptorLifetime | None:
    # Check before claiming an inode for a new scope as well as at retirement.
    owner = _OWNERS.get(identity)
    if owner is None:
        owner = _sidecar_owner(identity)
        if owner is not None:
            _OWNERS[identity] = owner
    return owner


def _sidecar_owner(identity: _Identity) -> DescriptorLifetime | None:
    # Journal mode and sidecars can change after initial validation.
    for path, owner in _OWNERS.items():
        if not isinstance(path, Path):
            continue
        for suffix in SQLITE_PRIVATE_SIDECAR_SUFFIXES:
            try:
                entry = Path(f"{path}{suffix}").stat(follow_symlinks=False)
            except OSError:
                continue
            if (entry.st_dev, entry.st_ino) == identity:
                owner.sidecars.add(identity)
                return owner
    return None


def retire_database_descriptor(
    fd: int, *, database_file: bool = True, vanished_sidecar: bool = False
) -> None:
    # POSIX closes release *all* process record locks on this inode, including
    # SQLite's locks. Keep validation/flock descriptors until the last connection
    # and access scope has finished; SQLite manages its own descriptors separately.
    with _MUTEX:
        _CONTROL_FDS.discard(fd)
        entry = os.fstat(fd)
        identity = (entry.st_dev, entry.st_ino)
        owner = _inode_owner(identity)
        if owner is None and database_file:
            owner = _CURRENT.get()
            # A sidecar unlinked between open and validation is eligible for
            # cleanup, never reuse. Preserve any existing inode owner's locks.
            if owner is not None and vanished_sidecar and not entry.st_nlink:
                owner.sidecars.add(identity)
        if owner is None:
            _DEFERRED.add(fd)
            _close_unused_aliases()
        else:
            owner.retired.append(fd)
