import os
import sqlite3
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Final

from health_bridge.private_files import (
    apply_private_file_mode,
)
from health_bridge.storage._database_descriptors import (
    resolve_database_path,
    retire_database_descriptor,
)
from health_bridge.storage._database_lock_files import (
    SQLITE_PRIVATE_SIDECAR_SUFFIXES,
    open_database_lock_fd,
    require_path_identity,
    require_quiescent_database,
)
from health_bridge.storage._database_locks import (
    database_access_lock,
    database_lifecycle_lock,
)
from health_bridge.storage._database_migrations import (
    apply_initial_migration as _apply_initial_migration,
)
from health_bridge.storage._database_migrations import (
    apply_migration as _apply_migration,
)
from health_bridge.storage._database_migrations import (
    delivery_receipt_migration_is_complete as _delivery_receipt_migration_is_complete,
)
from health_bridge.storage._database_migrations import (
    migration_was_applied as _migration_was_applied,
)
from health_bridge.storage._migration_backup_files import DELIVERY_RECEIPT_MIGRATION_ID
from health_bridge.storage._query_database import (
    DatabaseReadError,
    connect_query_database,
)

__all__ = [
    "connect_database",
    "connect_readonly_database",
    "database_access_lock",
    "database_lifecycle_lock",
    "exclusive_database_maintenance",
    "initialize_database",
]

MIGRATION_IDS: Final = (
    "001_initial",
    "002_sync_window",
    "003_receiver_tokens",
    "004_pairing_invitations",
    "005_pairing_devices",
    "006_sleep_session_revisions",
    "007_sleep_baseline_namespaces",
    DELIVERY_RECEIPT_MIGRATION_ID,
    "009_pairing_transport",
    "010_daily_projection_state",
    "011_daily_projection_fence_order",
    "012_catalogue_coverage_index",
    "013_mailbox_enrollment",
    "014_uv_raw_aggregation",
    "015_receiver_diagnostics",
    "016_receiver_run_origin",
    "017_receiver_service_generation",
)


def _protect_database_files(db_path: Path, *, create: bool) -> tuple[int, int]:
    identity = _protect_database_file(db_path, create=create)
    for suffix in SQLITE_PRIVATE_SIDECAR_SUFFIXES:
        sidecar = Path(f"{db_path}{suffix}")
        if not sidecar.exists() and not sidecar.is_symlink():
            continue
        try:
            _ = _protect_database_file(sidecar, create=False, optional_sidecar=True)
        except FileNotFoundError:
            continue
    return identity


def _protect_database_file(
    path: Path, *, create: bool, optional_sidecar: bool = False
) -> tuple[int, int]:
    fd = open_database_lock_fd(path, create=create, optional_sidecar=optional_sidecar)
    try:
        entry = os.fstat(fd)
        require_path_identity(path, entry)
        apply_private_file_mode(fd, path)
        return entry.st_dev, entry.st_ino
    finally:
        retire_database_descriptor(fd)


@contextmanager
def connect_database(
    db_path: Path, *, nonblocking: bool = False
) -> Generator[sqlite3.Connection, None, None]:
    with (
        database_lifecycle_lock(
            db_path, exclusive=False, create=not nonblocking, nonblocking=nonblocking
        ),
        _connect_database_under_lifecycle(
            db_path, nonblocking=nonblocking
        ) as connection,
    ):
        yield connection


@contextmanager
def _connect_database_under_lifecycle(
    db_path: Path,
    *,
    nonblocking: bool = False,
) -> Generator[sqlite3.Connection, None, None]:
    with database_access_lock(
        db_path,
        exclusive=False,
        create=not nonblocking,
        nonblocking=nonblocking,
        background=nonblocking,
    ):
        protected_identity = _protect_database_files(db_path, create=not nonblocking)
        try:
            connection = (
                sqlite3.connect(
                    f"{resolve_database_path(db_path, strict=True).as_uri()}?mode=rw",
                    uri=True,
                    timeout=0.05,
                )
                if nonblocking
                else sqlite3.connect(db_path)
            )
            try:
                with connection:
                    opened_identity = _protect_database_files(
                        db_path, create=not nonblocking
                    )
                    if opened_identity != protected_identity:
                        message = f"database path changed before SQLite open: {db_path}"
                        raise OSError(message)
                    _ = connection.execute("pragma foreign_keys = on")
                    yield connection
            finally:
                connection.close()
        finally:
            _ = _protect_database_files(db_path, create=not nonblocking)


@contextmanager
def exclusive_database_maintenance(db_path: Path) -> Generator[None, None, None]:
    with (
        database_lifecycle_lock(db_path, exclusive=True, create=False),
        database_access_lock(db_path, exclusive=True, create=False),
    ):
        require_quiescent_database(db_path)
        yield


@contextmanager
def connect_readonly_database(
    db_path: Path,
) -> Generator[sqlite3.Connection, None, None]:
    with database_access_lock(
        db_path,
        exclusive=True,
        create=False,
        nonblocking=True,
    ):
        require_quiescent_database(db_path)
        resolved = resolve_database_path(db_path, strict=True)
        uri = f"{resolved.as_uri()}?mode=ro&immutable=1"
        connection = sqlite3.connect(uri, uri=True)
        try:
            with connection:
                _ = connection.execute("pragma query_only = on")
                _ = connection.execute("pragma foreign_keys = on")
                yield connection
        finally:
            connection.close()


def initialize_database(db_path: Path) -> None:
    pre_receipt_recheck_required = False
    with connect_database(db_path) as connection:
        try:
            _apply_pre_receipt_migrations(connection, db_path)
            if _delivery_receipt_migration_is_complete(connection, db_path):
                _apply_post_receipt_migrations(connection, db_path)
                return
        except sqlite3.Error:
            connection.rollback()
            pre_receipt_recheck_required = True
    with (
        database_lifecycle_lock(db_path, exclusive=True, create=True),
        _connect_database_under_lifecycle(db_path) as connection,
    ):
        if pre_receipt_recheck_required:
            _apply_pre_receipt_migrations(connection, db_path)
        _apply_migration(connection, DELIVERY_RECEIPT_MIGRATION_ID, db_path)
        _apply_post_receipt_migrations(connection, db_path)


def _apply_pre_receipt_migrations(
    connection: sqlite3.Connection,
    db_path: Path,
) -> None:
    _apply_initial_migration(connection, db_path, MIGRATION_IDS[0])
    for migration_id in MIGRATION_IDS[1:]:
        if migration_id == DELIVERY_RECEIPT_MIGRATION_ID:
            return
        if _migration_was_applied(connection, migration_id):
            continue
        _apply_migration(connection, migration_id, db_path)


def _apply_post_receipt_migrations(
    connection: sqlite3.Connection,
    db_path: Path,
) -> None:
    receipt_index = MIGRATION_IDS.index(DELIVERY_RECEIPT_MIGRATION_ID)
    for migration_id in MIGRATION_IDS[receipt_index + 1 :]:
        if _migration_was_applied(connection, migration_id):
            continue
        _apply_migration(connection, migration_id, db_path)


@contextmanager
def connect_live_readonly_database(
    db_path: Path,
) -> Generator[sqlite3.Connection, None, None]:
    """Use the current shared, read-only query owner for bootstrap reads."""
    try:
        with connect_query_database(db_path) as connection:
            yield connection
    except DatabaseReadError as exc:
        if isinstance(exc.__cause__, BlockingIOError):
            raise exc.__cause__ from exc
        if isinstance(exc.__cause__, sqlite3.OperationalError) and getattr(
            exc.__cause__, "sqlite_errorcode", None
        ) in {sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED}:
            raise exc.__cause__ from exc
        raise
