import os
import sqlite3
import struct
from collections.abc import Generator
from contextlib import contextmanager
from contextvars import ContextVar
from pathlib import Path
from typing import Final

from health_bridge.storage._database_descriptors import retire_database_descriptor
from health_bridge.storage._database_lock_files import (
    open_database_lock_fd,
    require_path_identity,
    require_quiescent_database,
    validate_lock_stat,
)
from health_bridge.storage._database_locks import (
    DATABASE_LIFECYCLE_LOCK_SUFFIX,
    database_access_lock,
    database_lifecycle_lock,
)
from health_bridge.storage.sqlite_rows import fetch_one_int

_ACTIVE: Final[ContextVar[tuple[Path, sqlite3.Connection, bool] | None]] = ContextVar(
    "query_database",
    default=None,
)
_DATABASE_HEADER_SIZE: Final = 100
_JOURNAL_HEADER_SIZE: Final = 512
_MAX_PAGE_SIZE: Final = 65536


class DatabaseReadError(OSError):
    def __init__(self, reason: str = "unavailable") -> None:
        self.reason: str = reason
        super().__init__("Health Bridge database is unavailable.")


def _require_rollback_database(db_path: Path) -> os.stat_result:
    for suffix in ("-wal", "-shm"):
        sidecar = Path(f"{db_path}{suffix}")
        if sidecar.exists() or sidecar.is_symlink():
            reason = "wal"
            raise DatabaseReadError(reason)
    fd = open_database_lock_fd(db_path, create=False)
    try:
        entry = os.fstat(fd)
        require_path_identity(db_path, entry)
        header = os.pread(fd, _DATABASE_HEADER_SIZE, 0)
        if (
            len(header) != _DATABASE_HEADER_SIZE
            or header[:16] != b"SQLite format 3\x00"
            or header[18:20] != b"\x01\x01"
        ):
            raise DatabaseReadError
    finally:
        retire_database_descriptor(fd)
    journal = Path(f"{db_path}-journal")
    try:
        journal_fd = open_database_lock_fd(journal, create=False)
    except FileNotFoundError:
        return entry
    try:
        journal_stat = os.fstat(journal_fd)
        validate_lock_stat(journal, journal_stat)
        require_path_identity(journal, journal_stat)
        header = os.pread(journal_fd, 28, 0)
        sector_size = int.from_bytes(header[20:24], "big")
        page_size = int.from_bytes(header[24:28], "big")
        if (
            journal_stat.st_size < max(_JOURNAL_HEADER_SIZE, sector_size)
            or header[:8] not in (b"\x00" * 8, b"\xd9\xd5\x05\xf9\x20\xa1\x63\xd7")
            or not all(
                _JOURNAL_HEADER_SIZE <= size <= _MAX_PAGE_SIZE
                and size & (size - 1) == 0
                for size in (sector_size, page_size)
            )
        ):
            raise DatabaseReadError
    finally:
        retire_database_descriptor(journal_fd)
    return entry


def _sqlite_read_lock(fd: int, *, release: bool) -> None:
    """Share SQLite's lock-byte range without altering process-owned locks."""
    import fcntl  # noqa: PLC0415

    # SQLite src/os.h: SHARED_FIRST and SHARED_SIZE. An EXCLUSIVE writer
    # needs the entire range. Use an open-file-description lock so SQLite
    # cannot release it by closing another descriptor in the same process.
    start, size = 0x40000002, 510
    kind = fcntl.F_UNLCK if release else fcntl.F_RDLCK
    host = os.uname()
    if host.sysname == "Darwin":
        # Darwin sys/fcntl.h, struct flock and F_OFD_SETLK.
        command = 90
        record = struct.pack("@qqihh", start, size, 0, kind, os.SEEK_SET)
    elif (
        host.sysname == "Linux"
        and host.machine in {"aarch64", "x86_64"}
        and struct.calcsize("P") == struct.calcsize("q")
        and hasattr(fcntl, "F_OFD_SETLK")
    ):
        command = fcntl.F_OFD_SETLK
        record = struct.pack("@hhqqi0q", kind, os.SEEK_SET, start, size, 0)
    else:
        raise DatabaseReadError
    _ = fcntl.fcntl(fd, command, record)


@contextmanager
def _guard_first_read(
    db_path: Path,
    identity: os.stat_result,
    *,
    existing_only: bool,
) -> Generator[None, None, None]:
    if not existing_only:
        yield
        return
    fd = open_database_lock_fd(db_path, create=False)
    try:
        if not os.path.samestat(identity, os.fstat(fd)):
            raise DatabaseReadError
        _sqlite_read_lock(fd, release=False)
        try:
            # The earlier preflight cannot authorize the first SQL statement.
            # A writer can change journal mode in place during sqlite3.connect.
            # Check again under the guard, then hand off to SQLite's read lock.
            if not os.path.samestat(identity, _require_rollback_database(db_path)):
                raise DatabaseReadError
            yield
        finally:
            _sqlite_read_lock(fd, release=True)
    finally:
        retire_database_descriptor(fd)


@contextmanager
def connect_query_database(
    db_path: Path, *, existing_only: bool = False
) -> Generator[sqlite3.Connection, None, None]:
    try:
        active = _ACTIVE.get()
        if (
            active is not None
            and active[0] == db_path.resolve()
            and (not existing_only or (active[2] and db_path.absolute() == active[0]))
        ):
            yield active[1]
            return
        if existing_only:
            validate_lock_stat(db_path, db_path.lstat())
            try:
                _ = Path(f"{db_path}{DATABASE_LIFECYCLE_LOCK_SUFFIX}").lstat()
            except FileNotFoundError as exc:
                reason = "missing_lifecycle_lock"
                raise DatabaseReadError(reason) from exc
        with (
            database_lifecycle_lock(
                db_path,
                exclusive=False,
                create=False,
                nonblocking=True,
                existing_only=existing_only,
            ),
            database_access_lock(
                db_path,
                exclusive=False,
                create=False,
                nonblocking=True,
                existing_only=existing_only,
            ),
        ):
            identity = _require_rollback_database(db_path)
            if existing_only:
                validate_lock_stat(db_path, identity)
            connection = sqlite3.connect(
                f"{db_path.resolve(strict=True).as_uri()}?mode=ro",
                uri=True,
                timeout=0.25,
            )
            try:
                require_path_identity(db_path, identity)
                with _guard_first_read(db_path, identity, existing_only=existing_only):
                    if existing_only:
                        _ = connection.execute("pragma temp_store = memory")
                    _ = connection.execute("pragma query_only = on")
                    _ = connection.execute("pragma foreign_keys = on")
                    _ = connection.execute("begin")
                    _ = fetch_one_int(
                        connection, "select count(*) from schema_migrations"
                    )
                token = _ACTIVE.set((db_path.resolve(), connection, existing_only))
                try:
                    yield connection
                finally:
                    _ACTIVE.reset(token)
            finally:
                connection.close()
    except DatabaseReadError:
        raise
    except BlockingIOError as exc:
        reason = "busy"
        raise DatabaseReadError(reason) from exc
    except sqlite3.OperationalError as exc:
        reason = (
            "busy"
            if getattr(exc, "sqlite_errorcode", None)
            in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED)
            else "unavailable"
        )
        raise DatabaseReadError(reason) from exc
    except (OSError, sqlite3.Error, RuntimeError) as exc:
        raise DatabaseReadError from exc


@contextmanager
def quiescent_upgrade(db_path: Path) -> Generator[sqlite3.Connection, None, None]:
    """Hold both maintenance locks and hand off the header guard to SQLite."""
    with (
        database_lifecycle_lock(
            db_path, exclusive=True, create=False, nonblocking=True
        ),
        database_access_lock(db_path, exclusive=True, create=False, nonblocking=True),
    ):
        require_quiescent_database(db_path)
        identity = _require_rollback_database(db_path)
        validate_lock_stat(db_path, identity)
        cx = sqlite3.connect(
            f"{db_path.resolve(strict=True).as_uri()}?mode=rw", uri=True, timeout=0.25
        )
        try:
            require_path_identity(db_path, identity)
            with _guard_first_read(db_path, identity, existing_only=True):
                _ = cx.execute("pragma foreign_keys = on")
                _ = cx.execute("begin immediate")
            with cx:
                require_quiescent_database(db_path)
                yield cx
                require_path_identity(db_path, identity)
        finally:
            cx.close()
