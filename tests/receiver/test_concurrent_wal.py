from __future__ import annotations

import os
import sys
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from queue import Queue
from threading import Barrier, Event, current_thread
from typing import TYPE_CHECKING

import pytest

from health_bridge import ingest
from health_bridge.private_files import apply_private_file_mode
from health_bridge.receiver.diagnostics import ReceiverDiagnostics
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.storage import _database_lock_files as lock_files
from health_bridge.storage import database
from health_bridge.storage._database_descriptors import current_descriptor_lifetime
from health_bridge.storage._database_locks import (
    receiver_generation,
    register_receiver_start,
)
from health_bridge.storage._migration_backup_files import read_regular_file
from health_bridge.storage.database import connect_database, database_access_lock
from health_bridge.storage.sqlite_rows import fetch_one_int
from health_bridge.storage.sync_runs import insert_sync_run
from tests.mcp.committed_read_support import line_process, receive, send
from tests.receiver.test_diagnostic_lifecycle import observe_flush
from tests.receiver.test_diagnostic_safety import diagnostic_request
from tests.receiver.test_diagnostics import TOKEN
from tests.receiver.test_legacy_http_contract import (
    FIXTURE_PATH,
    SUCCESS_BODY,
    post_raw_batch,
    running_receiver,
)

if TYPE_CHECKING:
    import sqlite3
    from collections.abc import Generator
    from concurrent.futures import Future
    from subprocess import Popen
    from typing import Literal

    from health_bridge.contract import HealthBridgeBatchV1
    from health_bridge.storage.models import IngestResult
    from health_bridge.storage.sync_runs import RunOrigin


def _wal_store(tmp_path: Path) -> Path:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with connect_database(db) as connection:
        assert connection.execute("pragma journal_mode=wal").fetchone() == ("wal",)
    return db


def _disable_diagnostic_saves(monkeypatch: pytest.MonkeyPatch) -> None:
    def skip(*_args: object, **_kwargs: object) -> None:
        pass

    monkeypatch.setattr(ReceiverDiagnostics, "_save", skip)


def _committed(db: Path) -> int:
    with connect_database(db) as connection:
        assert connection.execute("pragma integrity_check").fetchone() == ("ok",)
        return fetch_one_int(
            connection, "select count(*) from sync_runs where status='succeeded'"
        )


def test_wal_turnover_drains_descriptors_with_overlapping_access(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = _wal_store(tmp_path)
    _disable_diagnostic_saves(monkeypatch)
    # Keep one access scope alive across successive last-close boundaries.
    # Each round creates and unlinks both WAL sidecars on a new inode.
    with (
        running_receiver(db) as port,
        database_access_lock(db, exclusive=False, create=False),
    ):
        for _ in range(135):
            with connect_database(db) as reader:
                assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
                with connect_database(db) as other:
                    assert fetch_one_int(other, "select count(*) from sync_runs") == 0
        reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
        assert (reply.status, reply.body) == (202, SUCCESS_BODY)
    assert _committed(db) == 1


@pytest.mark.parametrize("rounds", [7, 127])
def test_wal_handoffs_reclaim_sidecars_before_unlock(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, rounds: int
) -> None:
    db = _wal_store(tmp_path)
    _disable_diagnostic_saves(monkeypatch)
    # Darwin holds a stable lock instead of flocking the database itself.
    target = Path(f"{db}.access.lock") if sys.platform == "darwin" else db
    identity = target.stat()
    unlock = lock_files.flock_unlock
    paused = Queue[tuple[Event, int]]()

    def pause_before_unlock(fd: int) -> None:
        if current_thread().name.startswith("handoff") and os.path.samestat(
            os.fstat(fd), identity
        ):
            retired = current_descriptor_lifetime().retired
            resume = Event()
            paused.put((resume, sum(os.fstat(item).st_nlink == 0 for item in retired)))
            assert resume.wait(10)
        unlock(fd)

    def read(previous: Future[None] | None, resume: Event) -> None:
        with connect_database(db) as connection:
            # Admit the next scope after SQLite closes, then let its predecessor
            # fully exit so each SQLite close sees exactly one user.
            resume.set()
            if previous is not None:
                previous.result(timeout=5)
            assert fetch_one_int(connection, "select count(*) from sync_runs") == 0

    monkeypatch.setattr(lock_files, "flock_unlock", pause_before_unlock)
    with (
        running_receiver(db) as port,
        ThreadPoolExecutor(max_workers=2, thread_name_prefix="handoff") as pool,
    ):
        reader = None
        resume = Event()
        peak_deleted = 0
        try:
            for _ in range(rounds):
                reader = pool.submit(read, reader, resume)
                resume, deleted = paused.get(timeout=5)
                peak_deleted = max(peak_deleted, deleted)
            if rounds == 7:
                with connect_database(db, nonblocking=True) as background:
                    assert (
                        fetch_one_int(background, "select count(*) from sync_runs") == 0
                    )
            reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
            assert (reply.status, reply.body) == (202, SUCCESS_BODY)
            assert peak_deleted == 0
        finally:
            resume.set()
        assert reader is not None
        reader.result(timeout=5)
    assert _committed(db) == 1


def test_idle_rollback_connection_does_not_pin_later_wal_sidecars(
    tmp_path: Path,
) -> None:
    db = tmp_path / "receiver.sqlite"
    database.initialize_database(db)
    with connect_database(db) as idle:
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)
        for _ in range(135):
            with connect_database(db) as other:
                assert fetch_one_int(other, "select count(*) from sync_runs") == 0
        assert idle.execute("pragma integrity_check").fetchone() == ("ok",)


def test_detached_wal_connection_preserves_upload_capacity(tmp_path: Path) -> None:
    db = _wal_store(tmp_path)
    with connect_database(db) as idle:
        assert idle.execute("pragma journal_mode=delete").fetchone() == ("delete",)
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)
        with running_receiver(db) as port:
            body = FIXTURE_PATH.read_bytes()
            for _ in range(40):
                reply = post_raw_batch(port, TOKEN, body)
                assert (reply.status, reply.body) == (202, SUCCESS_BODY)
        assert _committed(db) == 40


@contextmanager
def _competing_writer(db: Path) -> Generator[Popen[str], None, None]:
    contender = """
import sqlite3, sys
connection = sqlite3.connect(sys.argv[1], timeout=0)
connection.execute("pragma schema_version").fetchone()
print("attached")
for line in sys.stdin:
    try:
        connection.execute("begin immediate")
    except sqlite3.OperationalError as error:
        print(error.sqlite_errorname)
    else:
        connection.execute("delete from sync_runs")
        connection.rollback()
        print("wrote")
"""
    with connect_database(db) as writer:
        assert writer.execute("pragma journal_mode=wal").fetchone() == ("wal",)
        _ = writer.execute("begin immediate")
        _ = writer.execute("delete from sync_runs")
        with line_process([sys.executable, "-u", "-c", contender, str(db)]) as other:
            assert receive(other) == "attached"
            assert send(other, "try") == "SQLITE_BUSY"
            yield other
            assert send(other, "try") == "SQLITE_BUSY"
            writer.rollback()
            assert send(other, "try") == "wrote"


@pytest.mark.parametrize("mode", [0o600, 0o644])
def test_unlinked_shm_preserves_active_writer_exclusion(
    tmp_path: Path, mode: int
) -> None:
    db = _wal_store(tmp_path)
    shm = Path(f"{db}-shm")
    with _competing_writer(db) as other:
        shm.chmod(mode)
        with connect_database(db):
            assert send(other, "try") == "SQLITE_BUSY"
            shm.unlink()


@pytest.mark.parametrize("switch_to_wal", [False, True])
def test_renamed_shm_preserves_active_writer_exclusion(
    tmp_path: Path, *, switch_to_wal: bool
) -> None:
    db = _wal_store(tmp_path)
    if switch_to_wal:
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=delete").fetchone() == ("delete",)
    shm = Path(f"{db}-shm")
    with _competing_writer(db) as other:
        moved = shm.rename(tmp_path / "other.sqlite")
        try:
            assert send(other, "try") == "SQLITE_BUSY"
            with (
                pytest.raises(OSError, match="active SQLite sidecar"),
                connect_database(moved),
            ):
                pytest.fail("accepted renamed shared memory as a database")
        finally:
            _ = moved.rename(shm)
            assert send(other, "try") == "SQLITE_BUSY"


def test_restored_shm_and_retired_alias_are_reclaimed_together(tmp_path: Path) -> None:
    db = tmp_path / "receiver.sqlite"
    database.initialize_database(db)
    shm = Path(f"{db}-shm")
    with database_access_lock(db, exclusive=False, create=False):
        with _competing_writer(db):
            moved = shm.rename(tmp_path / "moved")
            try:
                _ = read_regular_file(moved)
            finally:
                # Closing validation now sees the same inode by its usual name.
                _ = moved.rename(shm)
        assert not shm.exists()
        assert all(
            os.fstat(fd).st_nlink for fd in current_descriptor_lifetime().retired
        )


def _write_sidecar_as_database(target: Path) -> None:
    with connect_database(target) as other:
        _ = other.execute("create table synthetic_lost (value integer)")
        _ = other.execute("insert into synthetic_lost values (1)")
    with connect_database(target) as other:
        assert fetch_one_int(other, "select value from synthetic_lost") == 1


@pytest.mark.parametrize("mode", ["wal", "switch", "rollback"])
@pytest.mark.parametrize("rename", [False, True])
def test_active_sidecar_cannot_accept_database_writes(
    tmp_path: Path, mode: str, *, rename: bool
) -> None:
    db = tmp_path / "receiver.sqlite"
    database.initialize_database(db)
    if mode == "wal":
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)
    suffix = "-journal" if mode == "rollback" else "-wal"
    sidecar = Path(f"{db}{suffix}")
    with connect_database(db) as writer:
        if mode == "switch":
            assert writer.execute("pragma journal_mode=wal").fetchone() == ("wal",)
        _ = writer.execute("begin immediate")
        _ = writer.execute("create table synthetic_writer (value integer)")
        if mode != "rollback":
            assert sidecar.stat().st_size == 0
        target = sidecar.rename(tmp_path / "other.sqlite") if rename else sidecar
        try:
            with pytest.raises(OSError, match="active SQLite sidecar"):
                _write_sidecar_as_database(target)
        finally:
            if rename:
                _ = target.rename(sidecar)
    assert not sidecar.exists()
    assert _committed(db) == 0


@pytest.mark.parametrize("suffix", ["-shm", "-wal", "-journal"])
def test_missing_sidecar_name_is_reserved_only_while_active(
    tmp_path: Path, suffix: str
) -> None:
    db = tmp_path / "receiver.sqlite"
    sidecar = Path(f"{db}{suffix}")
    with connect_database(db):
        assert not sidecar.exists()
        with pytest.raises(OSError, match="active SQLite sidecar"):
            _write_sidecar_as_database(sidecar)
        assert not sidecar.exists()
    _write_sidecar_as_database(sidecar)


def _substitute_shm_on_open(
    patch: pytest.MonkeyPatch,
    db: Path,
    alias: Path,
    *,
    unlink: Literal[
        "before_stat", "original_before_stat", "alias", "original", "both", "never"
    ],
) -> None:
    alias.touch(mode=0o600)
    real_open = os.open
    real_fstat = os.fstat
    alias_fd = None

    def substitute(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        nonlocal alias_fd
        if path == alias and not flags & os.O_EXCL:
            alias.unlink()
            alias.hardlink_to(Path(f"{db}-shm"))
            alias_fd = real_open(path, flags, mode, dir_fd=dir_fd)
            if unlink == "before_stat":
                alias.unlink()
            elif unlink == "original_before_stat":
                Path(f"{db}-shm").unlink()
            return alias_fd
        return real_open(path, flags, mode, dir_fd=dir_fd)

    def unlink_after_stat(fd: int) -> os.stat_result:
        entry = real_fstat(fd)
        if fd == alias_fd and entry.st_nlink == 2:
            # Validation sees both names. Either can disappear before retirement.
            if unlink in {"alias", "both"}:
                alias.unlink()
            if unlink in {"original", "both"}:
                Path(f"{db}-shm").unlink()
            assert real_fstat(fd).st_nlink == int(unlink != "both")
        return entry

    patch.setattr(os, "open", substitute)
    if unlink in {"alias", "original", "both"}:
        patch.setattr(os, "fstat", unlink_after_stat)


@pytest.mark.parametrize("target", ["shm", "alias", "substitution", "renamed"])
def test_rejected_database_alias_preserves_writer_exclusion(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, target: str
) -> None:
    db = tmp_path / "receiver.sqlite"
    database.initialize_database(db)
    alias = tmp_path / "other.sqlite"
    with _competing_writer(db), monkeypatch.context() as patch:
        # Neither scope admission nor descriptor registration may claim an
        # active writer's newly created shared memory for another database.
        if target == "substitution":
            _substitute_shm_on_open(patch, db, alias, unlink="before_stat")
        elif target == "renamed":
            _substitute_shm_on_open(patch, db, alias, unlink="original_before_stat")
        elif target == "alias":
            alias.hardlink_to(Path(f"{db}-shm"))
        path = Path(f"{db}-shm") if target == "shm" else alias
        error = (
            "changed before SQLite open"
            if target == "renamed"
            else r"invalid database file|identity changed"
        )
        try:
            with pytest.raises(OSError, match=error), connect_database(path):
                pytest.fail("accepted shared memory as a database")
        finally:
            alias.unlink(missing_ok=True)


@pytest.mark.parametrize(
    "suffix", [".receiver.lock", ".access.lock", ".lifecycle.lock"]
)
@pytest.mark.parametrize("create", [True, False])
def test_rejected_shm_alias_preserves_writer_exclusion(
    tmp_path: Path, suffix: str, *, create: bool
) -> None:
    db = _wal_store(tmp_path)
    lock = Path(f"{db}{suffix}")
    displaced = tmp_path / "displaced"

    def acquire() -> None:
        if suffix != ".receiver.lock":
            with connect_database(db, nonblocking=not create):
                pytest.fail("accepted a hard-linked lock")
        elif create:
            _ = register_receiver_start(db)
        else:
            _ = receiver_generation(db, bytes(16), advance=False)

    with _competing_writer(db) as other:
        with connect_database(db):
            pass
        if lock.exists():
            _ = lock.rename(displaced)
        lock.hardlink_to(Path(f"{db}-shm"))
        try:
            assert send(other, "try") == "SQLITE_BUSY"
            with pytest.raises(OSError, match="invalid database lock file"):
                acquire()
        finally:
            lock.unlink()
            if displaced.exists():
                _ = displaced.rename(lock)


@pytest.mark.parametrize(
    "suffix", [".receiver.lock", ".pre-008_delivery_receipts.sha256"]
)
@pytest.mark.parametrize("switch_to_wal", [False, True])
@pytest.mark.parametrize("unlink", ["never", "alias", "original", "both"])
def test_shm_alias_substituted_during_open_preserves_writer_exclusion(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    suffix: str,
    *,
    switch_to_wal: bool,
    unlink: Literal["never", "alias", "original", "both"],
) -> None:
    db = _wal_store(tmp_path)
    if switch_to_wal:
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=delete").fetchone() == ("delete",)
    lock = Path(f"{db}{suffix}")
    with _competing_writer(db), monkeypatch.context() as patch:
        _substitute_shm_on_open(patch, db, lock, unlink=unlink)
        try:
            if suffix == ".receiver.lock":
                with pytest.raises(OSError, match="invalid database lock file"):
                    _ = receiver_generation(db, bytes(16), advance=False)
            else:
                with pytest.raises(OSError, match="private regular file"):
                    _ = read_regular_file(lock)
            assert lock.exists() == (unlink in {"never", "original"})
        finally:
            lock.unlink(missing_ok=True)


@pytest.mark.parametrize("background", [False, True])
def test_repeated_shm_repairs_preserve_upload_capacity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, background: bool
) -> None:
    db = _wal_store(tmp_path)
    shm = Path(f"{db}-shm")
    flushed = observe_flush(monkeypatch)
    with connect_database(db) as idle:
        assert idle.execute("pragma journal_mode=delete").fetchone() == ("delete",)
        with connect_database(db) as setup:
            assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)
        with running_receiver(db) as port:
            assert diagnostic_request(port, b"", path="/other") == 404
            assert flushed.wait(3)
            repaired = 0
            for _ in range(300):
                try:
                    with connect_database(db, nonblocking=background):
                        shm.chmod(0o644)
                except BlockingIOError:
                    break
                assert not shm.exists()
                repaired += 1
            reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
            assert (repaired, reply.status, reply.body) == (300, 202, SUCCESS_BODY)
        assert _committed(db) == 1


def test_replaced_journals_preserve_upload_capacity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    journal = Path(f"{db}-journal")
    real_open = os.open
    owner = current_thread()
    flushed = observe_flush(monkeypatch)
    with running_receiver(db) as port, connect_database(db) as writer:
        assert diagnostic_request(port, b"", path="/other") == 404
        assert flushed.wait(3)
        _ = writer.execute("create table synthetic_race (value integer)")
        insert = "insert into synthetic_race values (1)"
        _ = writer.execute(insert)

        def replace_after_open(
            path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
            flags: int,
            mode: int = 0o777,
            *,
            dir_fd: int | None = None,
        ) -> int:
            fd = real_open(path, flags, mode, dir_fd=dir_fd)
            if path == journal and current_thread() is owner:
                writer.commit()
                _ = writer.execute(insert)
                assert os.fstat(fd).st_nlink == 0
                assert journal.exists()
            return fd

        with monkeypatch.context() as patch:
            patch.setattr(os, "open", replace_after_open)
            for _ in range(300):
                with (
                    pytest.raises(
                        OSError,
                        match=r"invalid database file|descriptor lifetime is busy",
                    ) as error,
                    connect_database(db),
                ):
                    pytest.fail("A replacement journal was admitted")
                if isinstance(error.value, BlockingIOError):
                    break
        writer.commit()
        reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
        assert (reply.status, reply.body) == (202, SUCCESS_BODY)
        assert fetch_one_int(writer, "select count(*) from synthetic_race") == 301
        assert _committed(db) == 1


def test_paused_wal_opener_preserves_upload_capacity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = _wal_store(tmp_path)
    _disable_diagnostic_saves(monkeypatch)
    paused, resume = Event(), Event()

    def pause_before_join(connection: sqlite3.Connection, sql: str) -> int:
        if sql == "pragma schema_version" and current_thread().name.startswith(
            "opener"
        ):
            paused.set()
            assert resume.wait(15)
        return fetch_one_int(connection, sql)

    monkeypatch.setattr(database, "fetch_one_int", pause_before_join)
    with (
        running_receiver(db) as port,
        ThreadPoolExecutor(max_workers=1, thread_name_prefix="opener") as pool,
    ):
        reader = pool.submit(_committed, db)
        try:
            assert paused.wait(3)
            body = FIXTURE_PATH.read_bytes()
            for _ in range(40):
                reply = post_raw_batch(port, TOKEN, body)
                assert (reply.status, reply.body) == (202, SUCCESS_BODY)
        finally:
            resume.set()
        assert reader.result(timeout=5) == 40
    assert _committed(db) == 40


def test_last_close_cannot_unlink_sidecar_during_validation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = _wal_store(tmp_path)
    active, validating, release, closing, closed = (Event() for _ in range(5))

    def pause(path: Path, entry: os.stat_result) -> None:
        # A previously validated WAL descriptor can now be borrowed.
        if path == Path(f"{db}-wal") and current_thread().name.startswith("validation"):
            validating.set()
            assert release.wait(5)
        lock_files.require_path_identity(path, entry)

    def hold() -> None:
        with connect_database(db) as connection:
            assert fetch_one_int(connection, "select count(*) from sync_runs") == 0
            active.set()
            assert validating.wait(5)
            closing.set()
        closed.set()

    with (
        ThreadPoolExecutor(max_workers=1) as writers,
        ThreadPoolExecutor(max_workers=1, thread_name_prefix="validation") as readers,
    ):
        writer = writers.submit(hold)
        assert active.wait(3)
        monkeypatch.setattr(database, "require_path_identity", pause)
        reader = readers.submit(_committed, db)
        try:
            assert closing.wait(3)
            assert not closed.wait(0.2)
        finally:
            release.set()
        writer.result(timeout=5)
        assert reader.result(timeout=5) == 0


@pytest.mark.parametrize("cleanup", [True, False])
def test_upload_acknowledges_only_committed_transactions(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, cleanup: bool
) -> None:
    db = _wal_store(tmp_path)
    _disable_diagnostic_saves(monkeypatch)
    inserted, fault = Event(), Event()
    unlock = lock_files.flock_unlock

    def observe_insert(
        connection: sqlite3.Connection,
        fixture_name: str,
        result: IngestResult,
        batch: HealthBridgeBatchV1 | None,
        *,
        origin: RunOrigin,
    ) -> int:
        run = insert_sync_run(connection, fixture_name, result, batch, origin=origin)
        inserted.set()
        return run

    def fail_validation(fd: int, path: Path) -> None:
        if inserted.is_set() and not fault.is_set():
            fault.set()
            raise PermissionError
        apply_private_file_mode(fd, path)

    def fail_cleanup(fd: int) -> None:
        unlock(fd)
        if inserted.is_set() and not fault.is_set():
            fault.set()
            raise OSError

    with running_receiver(db) as port, monkeypatch.context() as patch:
        patch.setattr(ingest, "insert_sync_run", observe_insert)
        if cleanup:
            patch.setattr(lock_files, "flock_unlock", fail_cleanup)
        else:
            patch.setattr(database, "apply_private_file_mode", fail_validation)
        reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
    assert fault.is_set()
    assert reply.status == (202 if cleanup else 500)
    assert _committed(db) == int(cleanup)


@pytest.mark.parametrize("diagnostics", [False, True])
def test_concurrent_wal_uploads_match_acknowledgements(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, diagnostics: bool
) -> None:
    db = _wal_store(tmp_path)
    if not diagnostics:
        _disable_diagnostic_saves(monkeypatch)
    body = FIXTURE_PATH.read_bytes()
    start = Barrier(4)

    def client(port: int) -> int:
        _ = start.wait(timeout=5)
        replies = [post_raw_batch(port, TOKEN, body) for _ in range(50)]
        return sum(
            (reply.status, reply.body) == (202, SUCCESS_BODY) for reply in replies
        )

    with running_receiver(db) as port, ThreadPoolExecutor(max_workers=4) as pool:
        accepted = sum(pool.map(client, [port] * 4))
    assert _committed(db) == accepted == 200
