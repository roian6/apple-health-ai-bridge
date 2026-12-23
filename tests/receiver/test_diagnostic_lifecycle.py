from __future__ import annotations

import logging
import multiprocessing
import os
import sqlite3
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, nullcontext, redirect_stderr
from http import HTTPStatus
from subprocess import run
from threading import Event, Thread
from traceback import format_exception
from typing import TYPE_CHECKING

import pytest

from health_bridge.launchd.models import service_paths
from health_bridge.launchd.service_log import bounded_service_stderr
from health_bridge.private_files import ensure_private_directory
from health_bridge.receiver import server as receiver
from health_bridge.receiver.diagnostic_log import DiagnosticLog
from health_bridge.receiver.diagnostics import Observation, ReceiverDiagnostics, Route
from health_bridge.receiver.direct_http_acceptance import DirectHTTPAcceptance
from health_bridge.receiver.doctor import read_report
from health_bridge.receiver.service_generation import (
    receiver_generation,
    register_receiver_start,
)
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.storage import _database_lock_files as lock_files
from health_bridge.storage import database
from health_bridge.storage._database_descriptors import StorageError
from health_bridge.storage.database import connect_database, initialize_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.receiver.test_diagnostic_safety import diagnostic_request
from tests.receiver.test_diagnostics import TOKEN
from tests.receiver.test_legacy_http_contract import (
    FIXTURE_PATH,
    post_raw_batch,
    running_receiver,
)

if TYPE_CHECKING:
    from pathlib import Path
    from typing import Literal

    from health_bridge.receiver.batch_acceptance import BatchAcceptanceInput
    from health_bridge.receiver.direct_http_acceptance import DirectHTTPAcceptanceResult

REJECTED = Observation(Route.OTHER, HTTPStatus.NOT_FOUND, 1)


def observe_flush(
    monkeypatch: pytest.MonkeyPatch, *, ready: Event | None = None
) -> Event:
    # Wait for the worker to finish a flush containing the submitted event.
    seen: set[DiagnosticLog] = set()
    flushed = Event()
    admit = DiagnosticLog.admit
    summarize = DiagnosticLog.summarize

    def track(log: DiagnosticLog, outcome: str, status: int = 0) -> bool:
        if status == HTTPStatus.NOT_FOUND:
            seen.add(log)
        return admit(log, outcome, status)

    def finish(log: DiagnosticLog, lost: int, *, stopped: bool) -> None:
        summarize(log, lost, stopped=stopped)
        if ready is not None:
            ready.set()
        if log in seen:
            seen.remove(log)
            flushed.set()

    monkeypatch.setattr(DiagnosticLog, "admit", track)
    monkeypatch.setattr(DiagnosticLog, "summarize", finish)
    return flushed


def test_writer_survives_cyclic_database_path(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
    capsys: pytest.CaptureFixture[str],
) -> None:
    db = tmp_path / "PRIVATE_PATH.sqlite"
    initialize_database(db)
    flushed = observe_flush(monkeypatch)
    errors: list[str] = []

    def capture(args: threading.ExceptHookArgs) -> None:
        errors.append(str(args.exc_value))
        flushed.set()

    monkeypatch.setattr(threading, "excepthook", capture)
    with closing(ReceiverDiagnostics(db)) as writer:
        moved = db.rename(tmp_path / "backup")
        db.symlink_to(db)
        try:
            # Non-strict resolve stopped raising on loops in Python 3.13.
            if sys.version_info < (3, 13):
                with pytest.raises(StorageError) as caught, connect_database(db):
                    pytest.fail("cyclic database path opened")
                assert "PRIVATE_PATH" not in "".join(format_exception(caught.value))
            writer.record(REJECTED)
            assert flushed.wait(3)
        finally:
            _ = moved.replace(db)
        assert not errors
        output = caplog.text + capsys.readouterr().err
        assert "PRIVATE_PATH" not in output
        assert "Traceback" not in output
        assert "counters_unavailable" in caplog.text
        flushed.clear()
        writer.record(REJECTED)
        assert flushed.wait(3)
        assert read_report(db).service == "recent_heartbeat"
    report = read_report(db)
    assert report.http_24h[0].count == report.dropped_events == 1


def test_managed_start_sanitizes_cyclic_home(tmp_path: Path) -> None:
    home = tmp_path / "PRIVATE_HOME"
    home.symlink_to(home)
    result = run(
        [
            "health-bridge",
            "receiver",
            "start",
            "--service-config",
            str(home / "config"),
        ],
        env={**os.environ, "HOME": str(home)},
        check=False,
        capture_output=True,
        timeout=15,
        text=True,
    )
    assert result.returncode == 1
    assert "PRIVATE_HOME" not in result.stdout + result.stderr
    assert "Traceback" not in result.stderr


def test_wal_reader_and_diagnostic_flushes_leave_upload_capacity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    flushed = observe_flush(monkeypatch)
    with connect_database(db) as setup:
        assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)
    with running_receiver(db) as port:
        # Keep a SQLite snapshot for all 20 uploads. The separate tracked
        # reader test covers the storage admission limit in test_concurrent_wal.
        with closing(sqlite3.connect(db)) as reader:
            _ = reader.execute("begin")
            assert reader.execute("select count(*) from receiver_http").fetchone() == (
                0,
            )
            for _ in range(30):
                flushed.clear()
                assert diagnostic_request(port, b"", path="/other") == 404
                assert flushed.wait(3)
            for _ in range(20):
                reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
                assert reply.status == 202
            assert reader.execute("select count(*) from sync_runs").fetchone() == (0,)
        assert post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes()).status == 202
    with connect_database(db) as connection:
        assert connection.execute("select count(*) from sync_runs").fetchone() == (21,)
        assert connection.execute("pragma integrity_check").fetchone() == ("ok",)


def test_late_committed_request_cannot_restart_writer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    committed, resume = Event(), Event()
    accept = DirectHTTPAcceptance.accept
    writers: list[ReceiverDiagnostics] = []

    def pause(
        acceptance: DirectHTTPAcceptance, value: BatchAcceptanceInput
    ) -> DirectHTTPAcceptanceResult:
        result = accept(acceptance, value)
        committed.set()
        assert resume.wait(5)
        return result

    def start(path: Path) -> ReceiverDiagnostics:
        writer = ReceiverDiagnostics(path)
        writers.append(writer)
        return writer

    monkeypatch.setattr(DirectHTTPAcceptance, "accept", pause)
    monkeypatch.setattr(receiver, "ReceiverDiagnostics", start)
    try:
        with ThreadPoolExecutor(max_workers=1) as pool:
            try:
                with running_receiver(db) as port:
                    reply = pool.submit(
                        post_raw_batch, port, TOKEN, FIXTURE_PATH.read_bytes()
                    )
                    assert committed.wait(3)
            finally:
                resume.set()
            assert reply.result(timeout=3).status == 202
            assert len(writers) == 1
            assert read_report(db).service == "stopped"
    finally:
        for writer in writers:
            writer.close()


def test_concurrent_first_access_shares_writer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    entered, other, release = Event(), Event(), Event()

    def start(path: Path) -> ReceiverDiagnostics:
        if entered.is_set():
            other.set()
        entered.set()
        assert release.wait(3)
        return ReceiverDiagnostics(path)

    monkeypatch.setattr(receiver, "ReceiverDiagnostics", start)
    with (
        receiver.build_receiver_server(tmp_path / "db", "127.0.0.1", 0) as server,
        ThreadPoolExecutor(max_workers=2) as pool,
    ):
        first = pool.submit(lambda: server.diagnostics)
        assert entered.wait(3)
        second = pool.submit(lambda: server.diagnostics)
        _ = other.wait(0.2)
        release.set()
        with closing(first.result(timeout=3)), closing(second.result(timeout=3)):
            assert first.result() is second.result()


@pytest.mark.parametrize("denied", [False, True])
@pytest.mark.parametrize("state", ["timed_out", "closing", "active"])
def test_stalled_writer_cannot_stop_replacement(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    *,
    state: Literal["timed_out", "closing", "active"],
    denied: bool,
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    blocked, resume = Event(), Event()
    workers: list[Thread] = []

    def stall(*_args: object, **_kwargs: object) -> None:
        workers.append(threading.current_thread())
        blocked.set()
        assert resume.wait(5)

    with ExitStack() as stack:
        access = (
            database.database_access_lock(db, exclusive=True, create=False)
            if denied
            else nullcontext()
        )
        with access, monkeypatch.context() as patch:
            now = time.time
            patch.setattr(time, "time", lambda: now() + 30)
            patch.setattr(DiagnosticLog, "event", stall)
            first = stack.enter_context(closing(ReceiverDiagnostics(db)))
            first.record(REJECTED)
            assert blocked.wait(3)
            if state == "timed_out":
                first.close()
        flushed = observe_flush(monkeypatch)
        with closing(ReceiverDiagnostics(db)) as successor:
            try:
                successor.record(REJECTED)
                assert flushed.wait(3)
                assert read_report(db).service == "recent_heartbeat"
            finally:
                resume.set()
                if state == "closing":
                    first.close()
                workers[0].join(timeout=3)
            assert not workers[0].is_alive()
            report = read_report(db)
            assert report.service == "recent_heartbeat"
            assert report.http_24h[0].count == 1
            flushed.clear()
            successor.record(REJECTED)
            assert flushed.wait(3)
            assert read_report(db).http_24h[0].count == 2


def _stop_writer_ahead_of_clock(db: Path) -> None:
    now, now_ns = time.time, time.time_ns
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(time, "time", lambda: now() + 30)
        patch.setattr(time, "time_ns", lambda: now_ns() + 30_000_000_000)
        flushed = observe_flush(patch)
        with closing(ReceiverDiagnostics(db)) as writer:
            writer.record(REJECTED)
            assert flushed.wait(5)
        assert read_report(db).service == "stopped"


def test_clock_rollback_between_processes_preserves_replacement_writer(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    previous = multiprocessing.get_context("spawn").Process(
        target=_stop_writer_ahead_of_clock, args=(db,)
    )
    previous.start()
    previous.join(timeout=15)
    assert previous.exitcode == 0
    flushed = observe_flush(monkeypatch)
    with closing(ReceiverDiagnostics(db)) as replacement:
        for count in (1, 2):
            flushed.clear()
            replacement.heartbeat()
            replacement.record(Observation(Route.PAIRING, HTTPStatus.NOT_FOUND, 1))
            assert flushed.wait(3)
            report = read_report(db)
            assert report.service == "recent_heartbeat"
            assert [o.count for o in report.http_24h if o.route == "pairing"] == [count]
    assert read_report(db).service == "stopped"


def test_overlapping_start_recovers_after_sequence_lock_contention(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    syncing, release, waiting, retried = (Event() for _ in range(4))
    fsync = os.fsync
    flock = lock_files.flock

    def delay_first_sync(fd: int) -> None:
        if not syncing.is_set():
            syncing.set()
            assert release.wait(5)
        fsync(fd)

    def observe_retry(fd: int, *, exclusive: bool, nonblocking: bool) -> None:
        try:
            flock(fd, exclusive=exclusive, nonblocking=nonblocking)
        except BlockingIOError:
            if waiting.is_set():
                retried.set()
            waiting.set()
            raise

    flushed = observe_flush(monkeypatch)
    monkeypatch.setattr(os, "fsync", delay_first_sync)
    monkeypatch.setattr(lock_files, "flock", observe_retry)
    with ThreadPoolExecutor(max_workers=1) as pool, ExitStack() as stack:
        first = pool.submit(ReceiverDiagnostics, db)
        try:
            assert syncing.wait(3)
            # The first sequence write is still locked when startup returns.
            replacement = stack.enter_context(closing(ReceiverDiagnostics(db)))
            assert retried.wait(3)
        finally:
            release.set()
        first.result(timeout=3).close()
        for count in (1, 2):
            flushed.clear()
            replacement.record(REJECTED)
            assert flushed.wait(3)
            report = read_report(db)
            assert report.service == "recent_heartbeat"
            assert report.http_24h[0].count == count
    assert read_report(db).service == "stopped"


@pytest.mark.parametrize("legacy", [False, True])
def test_short_ticket_write_recovers_on_restart(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, legacy: bool
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    lock = tmp_path / "db.receiver.lock"
    header = b"HB-receiver-v1:" + (501).to_bytes(8, "big") if legacy else b""
    if legacy:
        _ = lock.write_bytes(header)
        lock.chmod(0o600)
    # A 30-byte limit leaves room for only seven bytes after the sequence.
    fault = """
import resource, signal, sys
from pathlib import Path
from health_bridge.receiver.service_generation import register_receiver_start
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
limits = resource.getrlimit(resource.RLIMIT_FSIZE)
resource.setrlimit(resource.RLIMIT_FSIZE, (30, limits[1]))
try:
    register_receiver_start(Path(sys.argv[1]))
except OSError:
    pass
else:
    raise AssertionError("unexpected complete ticket")
finally:
    resource.setrlimit(resource.RLIMIT_FSIZE, limits)
"""
    _ = run([sys.executable, "-c", fault, str(db)], check=True, timeout=10)
    after_fault = lock.read_bytes()
    flushed = observe_flush(monkeypatch)
    generation = 501 if legacy else None
    for count in (1, 2):
        flushed.clear()
        with running_receiver(db) as port:
            assert diagnostic_request(port, b"", path="/other") == 404
            assert flushed.wait(3)
            assert post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes()).status == 202
        report = read_report(db)
        assert report.direct_runs_24h == count
        assert report.service == "stopped"
        assert sum(row.count for row in report.http_24h if row.status == 202) == count
        with connect_database(db) as connection:
            current = fetch_one_int(
                connection, "select generation from receiver_service"
            )
        if generation is not None:
            assert current == generation + 1
        generation = current
    assert after_fault == header


def test_interrupted_first_generation_recovers_across_restarts(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    # Limit the header write only after the complete ticket is in place.
    fault = """
import resource, signal, sys, pytest
from pathlib import Path
from health_bridge.receiver.service_generation import (
    register_receiver_start, receiver_generation,
)
db = Path(sys.argv[1])
ticket = register_receiver_start(db)
limits = resource.getrlimit(resource.RLIMIT_FSIZE)
handler = signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
try:
    resource.setrlimit(resource.RLIMIT_FSIZE, (7, limits[1]))
    with pytest.raises(OSError):
        receiver_generation(db, ticket, advance=True)
finally:
    # Subprocess coverage writes its data during interpreter shutdown.
    resource.setrlimit(resource.RLIMIT_FSIZE, limits)
    signal.signal(signal.SIGXFSZ, handler)
"""
    _ = run([sys.executable, "-c", fault, str(db)], check=True, timeout=10)
    lock = tmp_path / "db.receiver.lock"
    assert lock.read_bytes()[:23] == b"HB-rece" + bytes(16)
    flushed = observe_flush(monkeypatch)
    generations: list[int] = []
    for count in (1, 2):
        flushed.clear()
        with closing(ReceiverDiagnostics(db)) as writer:
            writer.record(REJECTED)
            assert flushed.wait(3)
            assert read_report(db).service == "recent_heartbeat"
        report = read_report(db)
        assert report.service == "stopped"
        assert report.http_24h[0].count == count
        with connect_database(db) as connection:
            generations.append(
                fetch_one_int(connection, "select generation from receiver_service")
            )
    assert generations[1] == generations[0] + 1


def test_first_generation_cannot_be_claimed_before_publication(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    ticket = register_receiver_start(db)
    fsync = os.fsync

    def interrupt_after_sync(fd: int) -> None:
        fsync(fd)
        message = "interrupted after staging"
        raise OSError(message)

    with monkeypatch.context() as patch:
        patch.setattr(os, "fsync", interrupt_after_sync)
        with pytest.raises(OSError, match="interrupted after staging"):
            _ = receiver_generation(db, ticket, advance=True)
    assert receiver_generation(db, ticket, advance=False) is None
    latest = register_receiver_start(db)
    assert receiver_generation(db, ticket, advance=True) is None
    published = receiver_generation(db, latest, advance=True)
    assert published is not None
    assert receiver_generation(db, latest, advance=False) == published


@pytest.mark.parametrize(
    "header", [bytes(23), b"HB-receiver-v1:" + (501).to_bytes(8, "big")]
)
def test_incomplete_ticket_cannot_claim_generation(
    tmp_path: Path, header: bytes
) -> None:
    db = tmp_path / "db"
    lock = tmp_path / "db.receiver.lock"
    partial = b"partial"
    _ = lock.write_bytes(header + partial)
    lock.chmod(0o600)
    assert receiver_generation(db, partial, advance=True) is None
    stale = register_receiver_start(db)
    latest = register_receiver_start(db)
    assert receiver_generation(db, stale, advance=True) is None
    generation = receiver_generation(db, latest, advance=True)
    assert generation is not None
    if header.startswith(b"HB-receiver-v1:"):
        assert generation == 502


def test_live_writer_cannot_replace_newer_generation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    flushed = observe_flush(monkeypatch)
    with closing(ReceiverDiagnostics(db)) as first:
        first.record(REJECTED)
        assert flushed.wait(3)
        flushed.clear()
        with closing(ReceiverDiagnostics(db)) as second:
            second.record(REJECTED)
            assert flushed.wait(3)
            first.record(REJECTED)
            first.close()
            report = read_report(db)
            assert report.service == "recent_heartbeat"
            assert report.http_24h[0].count == 2
    assert read_report(db).service == "stopped"


def test_service_generation_upgrade_preserves_legacy_row(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    with monkeypatch.context() as legacy:
        legacy.setattr(database, "MIGRATION_IDS", database.MIGRATION_IDS[:16])
        initialize_database(db)
        with connect_database(db) as connection:
            _ = connection.execute(
                "insert into receiver_service values (1, 1, 2, 1, 7)"
            )
    previous = read_report(db)
    initialize_database(db)
    initialize_database(db)
    assert previous.service == "stopped"
    assert previous.dropped_events == 7
    upgraded = read_report(db)
    assert upgraded.service == previous.service
    assert upgraded.dropped_events == previous.dropped_events


@pytest.mark.parametrize("configured", [True, False])
def test_managed_events_always_rotate(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, configured: bool
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    paths = service_paths(tmp_path)
    ensure_private_directory(paths.state_dir)
    limit = 1 << 20
    _ = paths.stderr_log.write_bytes(b"old\n" * (limit // 4))
    paths.stderr_log.chmod(0o600)
    before = paths.stderr_log.stat()
    logger = logging.getLogger("health_bridge.receiver.diagnostics")
    monkeypatch.setattr(logger, "propagate", False)
    with paths.stderr_log.open("a") as stream, redirect_stderr(stream):
        handler = logging.StreamHandler(stream)
        monkeypatch.setattr(logger, "handlers", [handler] if configured else [])
        with bounded_service_stderr(managed=True):
            DiagnosticLog().warning("counters_unavailable")
    after = paths.stderr_log.stat()
    assert after.st_ino == before.st_ino
    assert 0 < after.st_size <= limit
    assert paths.stderr_log.read_bytes().count(b"counters_unavailable") == 1
