import os
import secrets
import sys
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from typing import Final

import health_bridge.storage._database_lock_files as database_lock_files
from health_bridge.private_files import require_private_parent
from health_bridge.storage._database_descriptors import (
    database_descriptor_lifetime,
    retire_database_descriptor,
)
from health_bridge.storage._database_lock_files import (
    DatabaseLockPlan,
    open_database_lock_fd,
    open_lock_file_fd,
    prepare_darwin_stable_lock,
    require_darwin_lock_identities,
    require_path_identity,
)

DATABASE_LIFECYCLE_LOCK_SUFFIX: Final = ".lifecycle.lock"
DATABASE_ACCESS_LOCK_SUFFIX: Final = ".access.lock"
_SEQUENCE_PREFIX: Final = b"HB-receiver-v1:"
_SEQUENCE_BYTES: Final = 8
_SEQUENCE_SIZE: Final = len(_SEQUENCE_PREFIX) + _SEQUENCE_BYTES
_TICKET_BYTES: Final = 16
_RECEIVER_SIZE: Final = _SEQUENCE_SIZE + _TICKET_BYTES
_RECEIVER_LOCK: Final = DatabaseLockPlan(
    suffix=".receiver.lock",
    exclusive=True,
    create=True,
    nonblocking=True,
    lock_database=False,
    optional_lock_file=False,
)


def _receiver_sequence(fd: int) -> tuple[int, bytes]:
    data = os.pread(fd, _RECEIVER_SIZE + 1, 0)
    header, ticket = data[:_SEQUENCE_SIZE], data[_SEQUENCE_SIZE:]
    # A short first write leaves a zero-filled header. An interrupted
    # upgrade leaves the complete legacy sequence followed by a short ticket.
    if not data or (
        0 < len(ticket) <= _TICKET_BYTES and header == bytes(_SEQUENCE_SIZE)
    ):
        return secrets.randbits(62), ticket
    if _SEQUENCE_SIZE <= len(data) <= _RECEIVER_SIZE and header.startswith(
        _SEQUENCE_PREFIX
    ):
        generation = int.from_bytes(header[-_SEQUENCE_BYTES:], "big")
        if generation < 1 << 63:
            return generation, ticket
    message = "invalid receiver generation file"
    raise OSError(message)


def register_receiver_start(db_path: Path) -> bytes:
    """Publish the latest start before scheduling any retryable worker I/O."""
    require_private_parent(db_path.parent)
    path = Path(f"{db_path}{_RECEIVER_LOCK.suffix}")
    fd = open_lock_file_fd(path, _RECEIVER_LOCK)
    if fd is None:
        raise FileNotFoundError
    try:
        require_path_identity(path, os.fstat(fd))
        _, previous = _receiver_sequence(fd)
        # Grow the slot atomically before publishing. A file-size limit
        # leaves the original sequence intact. Never replace the flock inode
        # or retry a short write over a newer contender's ticket.
        if len(previous) < _TICKET_BYTES:
            os.ftruncate(fd, _RECEIVER_SIZE)
        ticket = secrets.token_bytes(_TICKET_BYTES)
        if os.pwrite(fd, ticket, _SEQUENCE_SIZE) != len(ticket):
            message = "incomplete receiver ticket write"
            raise OSError(message)
        return ticket
    finally:
        retire_database_descriptor(fd, database_file=False)


def receiver_generation(db_path: Path, ticket: bytes, *, advance: bool) -> int | None:
    """Only the most recently registered start may reserve or claim."""
    require_private_parent(db_path.parent)
    plan = replace(_RECEIVER_LOCK, create=False, exclusive=advance)
    with _database_file_lock(db_path, plan) as fd:
        if fd is None:
            raise FileNotFoundError
        generation, latest = _receiver_sequence(fd)
        if len(ticket) != _TICKET_BYTES or ticket != latest:
            return None
        if not advance:
            return generation
        generation += 1
        if generation >= 1 << 63:
            message = "receiver generation out of range"
            raise OSError(message)
        data = _SEQUENCE_PREFIX + generation.to_bytes(_SEQUENCE_BYTES, "big")
        if os.pwrite(fd, data, 0) != len(data):
            message = "incomplete receiver generation write"
            raise OSError(message)
        os.fsync(fd)
        return generation


@contextmanager
def database_lifecycle_lock(
    db_path: Path,
    *,
    exclusive: bool,
    create: bool,
    nonblocking: bool = False,
) -> Generator[None, None, None]:
    with _database_file_lock(
        db_path,
        DatabaseLockPlan(
            suffix=DATABASE_LIFECYCLE_LOCK_SUFFIX,
            exclusive=exclusive,
            create=create,
            nonblocking=nonblocking,
            lock_database=False,
            optional_lock_file=False,
        ),
    ):
        yield


@contextmanager
def database_access_lock(
    db_path: Path,
    *,
    exclusive: bool,
    create: bool,
    nonblocking: bool = False,
    background: bool = False,
) -> Generator[None, None, None]:
    with (
        database_descriptor_lifetime(db_path, background=background),
        _database_file_lock(
            db_path,
            DatabaseLockPlan(
                suffix=DATABASE_ACCESS_LOCK_SUFFIX,
                exclusive=exclusive,
                create=create,
                nonblocking=nonblocking,
                lock_database=True,
                optional_lock_file=not create,
            ),
        ),
    ):
        yield


@contextmanager
def _database_file_lock(
    db_path: Path,
    plan: DatabaseLockPlan,
) -> Generator[int | None, None, None]:
    if os.name != "posix":
        message = "database file locking is unavailable on this platform"
        raise OSError(message)
    if not hasattr(os, "O_NOFOLLOW"):
        message = "database file locking requires O_NOFOLLOW"
        raise OSError(message)
    stable_lock = prepare_darwin_stable_lock(db_path, plan)
    stable_lock_path = stable_lock.path if stable_lock is not None else db_path
    stable_lock_fd = stable_lock.fd if stable_lock is not None else None
    try:
        with _held_path_flock(
            stable_lock_fd,
            stable_lock_path,
            exclusive=plan.exclusive,
            nonblocking=plan.nonblocking,
        ):
            if stable_lock is not None:
                require_darwin_lock_identities(db_path, stable_lock)
            lock_path = Path(f"{db_path}{plan.suffix}")
            lock_fd = open_lock_file_fd(lock_path, plan)
            try:
                with _held_path_flock(
                    lock_fd,
                    lock_path,
                    exclusive=plan.exclusive,
                    nonblocking=plan.nonblocking,
                ):
                    database_fd = (
                        open_database_lock_fd(db_path, create=plan.create, reuse=True)
                        if plan.lock_database and sys.platform != "darwin"
                        else None
                    )
                    try:
                        with _held_path_flock(
                            database_fd,
                            db_path,
                            exclusive=plan.exclusive,
                            nonblocking=plan.nonblocking,
                        ):
                            yield lock_fd
                    finally:
                        if database_fd is not None:
                            retire_database_descriptor(database_fd)
            finally:
                if lock_fd is not None:
                    retire_database_descriptor(lock_fd, database_file=False)
    finally:
        if stable_lock is not None:
            retire_database_descriptor(stable_lock.fd, database_file=False)


@contextmanager
def _held_path_flock(
    fd: int | None,
    path: Path,
    *,
    exclusive: bool,
    nonblocking: bool,
) -> Generator[None, None, None]:
    if fd is None:
        yield
        return
    opened_stat = os.fstat(fd)
    require_path_identity(path, opened_stat)
    database_lock_files.flock(
        fd,
        exclusive=exclusive,
        nonblocking=nonblocking,
    )
    try:
        require_path_identity(path, opened_stat)
        yield
    finally:
        database_lock_files.flock_unlock(fd)
