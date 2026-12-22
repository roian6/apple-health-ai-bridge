from __future__ import annotations

import sys
import time
from contextlib import closing, contextmanager
from http import HTTPStatus
from subprocess import run
from threading import Condition, Event
from typing import TYPE_CHECKING

import pytest
from typing_extensions import override

from health_bridge.receiver import diagnostics
from health_bridge.receiver.diagnostics import Observation, ReceiverDiagnostics, Route
from health_bridge.receiver.doctor import read_report
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.storage._database_descriptors import (
    background_diagnostic_headroom_available,
)
from health_bridge.storage.database import connect_database, initialize_database
from health_bridge.storage.sqlite_rows import fetch_one_int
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
    from pathlib import Path


def _observe_saves(monkeypatch: pytest.MonkeyPatch) -> Event:
    saved = Event()

    @contextmanager
    def observe_save(
        path: Path, *, nonblocking: bool
    ) -> Generator[sqlite3.Connection, None, None]:
        with connect_database(path, nonblocking=nonblocking) as connection:
            yield connection
        saved.set()

    monkeypatch.setattr(diagnostics, "connect_database", observe_save)
    return saved


@pytest.mark.parametrize(
    ("requests", "unauthorized"), [(30, False), (200, False), (35, True), (250, True)]
)
def test_pinned_wal_reader_preserves_full_upload_capacity(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    requests: int,
    *,
    unauthorized: bool,
) -> None:
    _check_wal_uploads(tmp_path, monkeypatch, requests, unauthorized=unauthorized)


def test_pinned_wal_reader_under_low_descriptor_limit(tmp_path: Path) -> None:
    # Give the server a fresh descriptor table independent of pytest capture.
    script = """
import resource, sys, pytest
from pathlib import Path
from tests.receiver.test_concurrent_wal import _check_wal_uploads
_, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (260, hard))
with pytest.MonkeyPatch.context() as patch:
    _check_wal_uploads(Path(sys.argv[1]), patch, 250, unauthorized=False)
"""
    _ = run([sys.executable, "-c", script, str(tmp_path)], check=True, timeout=30)


def _check_wal_uploads(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    requests: int,
    *,
    unauthorized: bool,
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with connect_database(db) as setup:
        assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)

    ready = Event()
    flushed = observe_flush(monkeypatch, ready=ready)
    saved = _observe_saves(monkeypatch)
    with running_receiver(db) as port:
        # Wait for the worker's first idle interval, after startup WAL cleanup.
        assert ready.wait(3)
        assert saved.is_set()
        saved.clear()
        with connect_database(db) as reader:
            _ = reader.execute("begin")
            assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
            assert background_diagnostic_headroom_available(min_free_slots=253)
            for _ in range(5):
                flushed.clear()
                for _ in range(requests // 5):
                    assert diagnostic_request(port, b"", path="/unknown") == 404
                assert flushed.wait(3)
                assert background_diagnostic_headroom_available(min_free_slots=240)

            body = FIXTURE_PATH.read_bytes()
            if unauthorized:
                assert post_raw_batch(port, "invalid", body).status == 401
            replies = [post_raw_batch(port, TOKEN, body) for _ in range(6)]
            assert [reply.status for reply in replies] == [202] * 6
            assert all(reply.body == SUCCESS_BODY for reply in replies)
            assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
            assert not saved.is_set()

    _check_commits(db, requests, unauthorized=unauthorized)


def _check_commits(db: Path, requests: int, *, unauthorized: bool) -> None:
    with connect_database(db) as check:
        assert fetch_one_int(check, "select count(*) from sync_runs") == 6
        assert fetch_one_int(
            check, "select count(*) from receiver_http where status=401"
        ) == int(unauthorized)
        assert (
            fetch_one_int(
                check, "select sum(count) from receiver_http where status=404"
            )
            == requests
        )
        assert (
            fetch_one_int(
                check, "select sum(count) from receiver_http where status=202"
            )
            == 6
        )
        assert fetch_one_int(check, "select dropped_events from receiver_service") == 0
        assert check.execute("pragma integrity_check").fetchone() == ("ok",)


@pytest.mark.parametrize("startup", [True, False], ids=["startup", "flush"])
def test_reader_enters_before_diagnostic_open(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, startup: bool
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with connect_database(db) as setup:
        assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)

    ready, paused, resume, finished, opened = (Event() for _ in range(5))
    _ = observe_flush(monkeypatch, ready=ready)

    @contextmanager
    def pause_open(
        path: Path, *, nonblocking: bool
    ) -> Generator[sqlite3.Connection, None, None]:
        # Stop after the worker's headroom check, before storage admission.
        if startup or ready.is_set():
            paused.set()
            assert resume.wait(5)
        try:
            with connect_database(path, nonblocking=nonblocking) as connection:
                if paused.is_set():
                    opened.set()
                yield connection
        finally:
            if paused.is_set():
                finished.set()

    monkeypatch.setattr(diagnostics, "connect_database", pause_open)
    with running_receiver(db) as port:
        if not startup:
            assert ready.wait(3)
            assert diagnostic_request(port, b"", path="/unknown") == 404
        assert paused.wait(3)
        with connect_database(db) as reader:
            _ = reader.execute("begin")
            assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
            resume.set()
            assert finished.wait(3)
            for _ in range(35 if startup else 34):
                assert diagnostic_request(port, b"", path="/unknown") == 404
            body = FIXTURE_PATH.read_bytes()
            assert post_raw_batch(port, "invalid", body).status == 401
            replies = [post_raw_batch(port, TOKEN, body) for _ in range(6)]
            assert [reply.status for reply in replies] == [202] * 6
            assert all(reply.body == SUCCESS_BODY for reply in replies)
            assert not opened.is_set()
            assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
    _check_commits(db, 35, unauthorized=True)


def test_reader_waits_for_admitted_save_to_retire(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    opened, waiting = Event(), Event()

    class Admission(Condition):
        @override
        def wait(self, timeout: float | None = None) -> bool:
            waiting.set()
            return super().wait(timeout)

    @contextmanager
    def pause_save(
        path: Path, *, nonblocking: bool
    ) -> Generator[sqlite3.Connection, None, None]:
        with connect_database(path, nonblocking=nonblocking) as connection:
            opened.set()
            assert waiting.wait(3)
            yield connection

    monkeypatch.setattr(
        "health_bridge.storage._database_descriptors._MUTEX", Admission()
    )
    monkeypatch.setattr(diagnostics, "connect_database", pause_save)
    with closing(ReceiverDiagnostics(db)):
        assert opened.wait(3)
        with connect_database(db) as reader:
            assert waiting.is_set()
            assert background_diagnostic_headroom_available(min_free_slots=253)
            assert fetch_one_int(reader, "select count(*) from receiver_service") == 1


@pytest.mark.parametrize("drain_on_close", [False, True])
def test_deferred_counts_are_bounded_and_resume_without_new_requests(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, drain_on_close: bool
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    flushed = observe_flush(monkeypatch)
    allowed, saved = Event(), _observe_saves(monkeypatch)
    now = time.time()

    def available(**_kwargs: int) -> bool:
        return allowed.is_set()

    monkeypatch.setattr(time, "time", lambda: now)
    monkeypatch.setattr(diagnostics, "_CAPACITY", 2)
    monkeypatch.setattr(
        diagnostics, "background_diagnostic_headroom_available", available
    )
    with closing(ReceiverDiagnostics(db)) as writer:
        for route in (Route.OTHER, Route.BATCHES, Route.PAIRING, Route.OTHER):
            flushed.clear()
            writer.record(Observation(route, HTTPStatus.NOT_FOUND, 1))
            if route != Route.PAIRING:
                assert flushed.wait(3)
        assert not saved.is_set()
        allowed.set()
        if not drain_on_close:
            assert saved.wait(3)
    report = read_report(db)
    assert report.service == "stopped"
    assert {row.route: row.count for row in report.http_24h} == {
        "other": 2,
        "batches": 1,
    }
    assert report.dropped_events == 1
