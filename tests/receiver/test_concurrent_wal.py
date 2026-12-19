from __future__ import annotations

import time
from contextlib import closing, contextmanager
from http import HTTPStatus
from threading import Event
from typing import TYPE_CHECKING

import pytest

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


@pytest.mark.parametrize("requests", [30, 200])
def test_pinned_wal_reader_preserves_full_upload_capacity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, requests: int
) -> None:
    db = tmp_path / "db"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with connect_database(db) as setup:
        assert setup.execute("pragma journal_mode=wal").fetchone() == ("wal",)

    flushed = observe_flush(monkeypatch)
    with running_receiver(db) as port, connect_database(db) as reader:
        _ = reader.execute("begin")
        assert fetch_one_int(reader, "select count(*) from sync_runs") == 0
        # Span multiple flush intervals, including deferred writes.
        for _ in range(5):
            flushed.clear()
            for _ in range(requests // 5):
                assert diagnostic_request(port, b"", path="/unknown") == 404
            assert flushed.wait(3)
            assert background_diagnostic_headroom_available(min_free_slots=240)

        # Each legacy upload uses four connections. Six fit under the
        # 256-slot limit with diagnostics disabled and must still fit here.
        for _ in range(6):
            reply = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
            assert (reply.status, reply.body) == (202, SUCCESS_BODY)
        assert fetch_one_int(reader, "select count(*) from sync_runs") == 0

    with connect_database(db) as check:
        assert fetch_one_int(check, "select count(*) from sync_runs") == 6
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


def test_deferred_counts_are_bounded_and_resume_without_new_requests(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "db"
    initialize_database(db)
    flushed = observe_flush(monkeypatch)
    allowed, saved = Event(), Event()
    now = time.time()

    def available(**_kwargs: int) -> bool:
        return allowed.is_set()

    @contextmanager
    def observe_save(
        path: Path, *, nonblocking: bool
    ) -> Generator[sqlite3.Connection, None, None]:
        with connect_database(path, nonblocking=nonblocking) as connection:
            yield connection
        saved.set()

    monkeypatch.setattr(time, "time", lambda: now)
    monkeypatch.setattr(diagnostics, "_CAPACITY", 2)
    monkeypatch.setattr(
        diagnostics, "background_diagnostic_headroom_available", available
    )
    monkeypatch.setattr(diagnostics, "connect_database", observe_save)
    with closing(ReceiverDiagnostics(db)) as writer:
        for route in (Route.OTHER, Route.BATCHES, Route.PAIRING, Route.OTHER):
            flushed.clear()
            writer.record(Observation(route, HTTPStatus.NOT_FOUND, 1))
            if route != Route.PAIRING:
                assert flushed.wait(3)
        assert not saved.is_set()
        allowed.set()
        assert saved.wait(3)
    report = read_report(db)
    assert {row.route: row.count for row in report.http_24h} == {
        "other": 2,
        "batches": 1,
    }
    assert report.dropped_events == 1
