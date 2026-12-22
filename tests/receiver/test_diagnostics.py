from __future__ import annotations

import logging
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http import HTTPStatus
from http.client import HTTPConnection
from subprocess import run
from threading import Event
from types import SimpleNamespace
from typing import TYPE_CHECKING

import pytest
from pydantic import BaseModel, TypeAdapter

from health_bridge.receiver import diagnostic_log
from health_bridge.receiver.batch_acceptance import BatchAcceptanceCore
from health_bridge.receiver.diagnostic_log import DiagnosticLog
from health_bridge.receiver.diagnostics import (
    Observation,
    ReceiverDiagnostics,
    Route,
    client_version,
)
from health_bridge.receiver.doctor import read_report, render_report
from health_bridge.receiver.server import build_receiver_server
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.storage import database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.receiver.test_legacy_http_contract import (
    FIXTURE_PATH,
    SUCCESS_BODY,
    post_raw_batch,
    running_receiver,
)

if TYPE_CHECKING:
    from pathlib import Path

TOKEN = "hb_synthetic_DIAGNOSTIC_SECRET"
CANARIES = (
    TOKEN,
    "Bearer",
    "INJECTED",
    "PRIVATE_DEVICE",
    "PAIRING_CODE",
    "92746138",
    "192.0.2.43",
    "127.0.0.1",
    "Traceback",
    "synthetic.phone.alpha",
    "synthetic-sample-steps-20260601",
)
EVENT = TypeAdapter(dict[str, int | str | None])


class Outcome(BaseModel):
    status: int
    route: str
    reason: str
    count: int
    replays: int


class Report(BaseModel):
    database: str
    service: str
    uptime_seconds: int | None
    direct_runs_24h: int
    unattributed_runs_24h: int
    mailbox_runs_24h: int
    last_accepted_age_seconds: dict[str, int | None]
    http_24h: list[Outcome]
    last_client_version: str | None
    guidance: list[str]


def _doctor(db: Path) -> Report:
    result = run(
        ["health-bridge", "receiver", "doctor", "--db", str(db), "--json"],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert not result.stderr
    _redacted(result.stdout)
    return Report.model_validate_json(result.stdout)


def _redacted(text: str) -> None:
    for canary in CANARIES:
        assert canary not in text


def _request(
    port: int,
    body: bytes,
    *,
    path: str = "/v1/batches?INJECTED",
    agent: str = "iOS/1.2.4-b60 PRIVATE_DEVICE",
    length: str | None = None,
) -> int:
    headers = {
        "Authorization": f"Bearer {TOKEN}",
        "User-Agent": agent,
        "X-Forwarded-For": "192.0.2.43",
    }
    if length is not None:
        headers["Content-Length"] = length
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as client:
        client.request("POST", path, body, headers)
        response = client.getresponse()
        _ = response.read()
        return response.status


def _events(caplog: pytest.LogCaptureFixture) -> list[dict[str, str | int | None]]:
    _redacted(caplog.text)
    records = [
        r for r in caplog.records if r.name == "health_bridge.receiver.diagnostics"
    ]
    events = [EVENT.validate_json(r.getMessage()) for r in records]
    for record, event in zip(records, events, strict=True):
        assert record.levelno == (
            logging.INFO if event["status"] == 202 else logging.WARNING
        )
        assert isinstance(event["duration_ms"], int)
        assert str(event["timestamp"]).endswith("Z")
    return events


def _check_storage(db: Path) -> None:
    with database.connect_readonly_database(db) as connection:
        for row in connection.iterdump():
            if "receiver_http" in row or "receiver_service" in row:
                _redacted(row)


def test_legacy_batch_replay_and_private_metadata(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    db = tmp_path / "PRIVATE_DEVICE.sqlite"
    _ = create_receiver_token(db, label="PRIVATE_DEVICE", token=TOKEN)
    body = (
        FIXTURE_PATH.read_bytes()
        .replace(b"4321", b"92746138")
        .replace(b"Synthetic Phone Alpha", b"PRIVATE_DEVICE")
    )
    with running_receiver(db) as port:
        first = post_raw_batch(port, TOKEN, body)
        assert (first.status, first.body) == (202, SUCCESS_BODY)
        assert _request(port, body) == 202
        assert _request(port, body, agent="iOS/1.2.4-b60") == 202
        report = _doctor(db)
    events = _events(caplog)
    assert [e["status"] for e in events] == [202, 202, 202]
    assert [e.get("client_version") for e in events] == [None, None, "iOS/1.2.4-b60"]
    assert [e["replay_count"] for e in events] == [0, 1, 1]
    assert events[0]["sample_count"] == 3
    assert events[0]["deleted_record_count"] == 1
    assert events[0]["sleep_session_count"] == events[0]["workout_count"] == 1
    assert report.database == "ready"
    assert report.service == "recent_heartbeat"
    assert report.uptime_seconds is not None
    assert report.direct_runs_24h == 3
    assert report.mailbox_runs_24h == 0
    assert report.last_accepted_age_seconds["sleep"] is not None
    assert report.last_client_version == "iOS/1.2.4-b60"
    assert report.http_24h == [
        Outcome(route="batches", status=202, reason="accepted", count=3, replays=2)
    ]
    _check_storage(db)


def test_pre_ingest_rejections_and_storage_error(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    db = tmp_path / "PRIVATE_DEVICE.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    body = FIXTURE_PATH.read_bytes()
    invalid = b'{"invitation_code":"PAIRING_CODE","PRIVATE_DEVICE":92746138}'
    with running_receiver(db) as port:
        assert _request(port, b"", length="-1") == 400
        assert post_raw_batch(port, "INJECTED", invalid).status == 401
        assert (
            _request(
                port, body.replace(b"synthetic.phone.alpha", b"apple_health.phone")
            )
            == 403
        )
        assert _request(port, b"", length="5000001") == 413
        assert _request(port, invalid) == 422
        for expected in [400] * 5 + [429]:
            assert _request(port, invalid, path="/v1/pairing/redeem") == expected
        assert _request(port, invalid, path="/INJECTED") == 404

        def fail_commit(*_args: object) -> None:
            message = "INJECTED"
            raise sqlite3.OperationalError(message)

        monkeypatch.setattr(BatchAcceptanceCore, "commit", fail_commit)
        assert _request(port, body) == 500

    events = _events(caplog)
    assert [event["status"] for event in events] == [
        400,
        401,
        403,
        413,
        422,
        400,
        400,
        400,
        400,
        400,
        429,
        404,
        500,
    ]
    report = _doctor(db)
    assert report.service == "stopped"
    assert report.direct_runs_24h == 0
    assert {o.reason: o.count for o in report.http_24h} == {
        "invalid_length": 1,
        "unauthorized": 1,
        "principal_mismatch": 1,
        "too_large": 1,
        "invalid_payload": 1,
        "pairing_invalid": 5,
        "rate_limited": 1,
        "not_found": 1,
        "storage_unavailable": 1,
    }
    assert report.guidance
    _check_storage(db)
    _redacted(db.read_bytes().decode("latin1"))


def test_doctor_is_read_only_on_legacy_store_and_upgrade_preserves_runs(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    db = tmp_path / "receiver.sqlite"
    with monkeypatch.context() as legacy:
        legacy.setattr(database, "MIGRATION_IDS", database.MIGRATION_IDS[:14])
        _ = create_receiver_token(db, label="synthetic", token=TOKEN)
        with running_receiver(db) as port:
            assert post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes()).status == 202
    before = db.read_bytes()
    report = _doctor(db)
    assert db.read_bytes() == before
    assert report.service == "unknown"
    assert report.direct_runs_24h == 0
    assert report.unattributed_runs_24h == 1
    assert report.http_24h == []
    with running_receiver(db) as port:
        assert (
            post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes()).body == SUCCESS_BODY
        )
    upgraded = _doctor(db)
    assert upgraded.direct_runs_24h == 1
    assert upgraded.unattributed_runs_24h == 1
    assert upgraded.http_24h[0].count == 1


def test_doctor_does_not_create_missing_database(tmp_path: Path) -> None:
    db = tmp_path / "PRIVATE_DEVICE.sqlite"
    result = run(
        ["health-bridge", "receiver", "doctor", "--db", str(db), "--json"],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 1
    _redacted(result.stdout + result.stderr)
    assert "unavailable" in result.stdout
    assert not db.exists()


@pytest.mark.parametrize(
    "agent",
    [
        None,
        "",
        "iOS/1.2.4-b60\n",
        "iOS/1.2.4-b60\r\nINJECTED",
        "iOS/\u0661.\u0662.\u0663-b45",
        "iOS/1.2.4-b123456",
        "iOS/1.2.4-b60 (PRIVATE_DEVICE)",
        "iOS/1.2.4-b60, iOS/1.2.4-b60",
        "Bearer INJECTED",
        "iOS/1.2.4-b" + "9" * 10000,
    ],
)
def test_reject_untrusted_version_strings(agent: str | None) -> None:
    assert client_version(agent) is None


def test_readout_filters_stale_and_untrusted_metadata(tmp_path: Path) -> None:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with running_receiver(db) as port:
        assert _request(port, FIXTURE_PATH.read_bytes()) == 202
        assert _request(port, b"{}") == 422
    with database.connect_database(db) as connection:
        _ = connection.execute(
            "update receiver_http set client_version = 'INJECTED' where status = 202"
        )
        _ = connection.execute(
            "update receiver_http set minute = minute - 1440 where status = 422"
        )
        _ = connection.execute(
            """update receiver_service set started_at = started_at - 200,
                heartbeat = heartbeat - 100, stopped = 0"""
        )
        _ = connection.execute(
            """update sync_runs set finished_at = '2000-01-01T00:00:00Z',
                error_summary = 'INJECTED'"""
        )
        _ = connection.execute(
            """insert into sync_runs
               (started_at, finished_at, status, fixture_name, origin)
               values ('INJECTED', datetime('now'), 'succeeded', 'delivery','mailbox'),
                      ('INJECTED', datetime('now'), 'failed', 'receiver','direct'),
                      ('INJECTED', datetime('now'), 'succeeded', 'INJECTED','fixture')
            """
        )
    report = read_report(db)
    assert report.service == "stale_heartbeat"
    assert report.uptime_seconds is None
    assert (
        report.failed_runs_24h == report.mailbox_runs_24h == report.empty_runs_24h == 1
    )
    assert report.direct_runs_24h == 0
    assert (report.last_accepted_age_seconds["sleep"] or 0) > 86400
    assert report.last_client_version is None
    assert [o.status for o in report.http_24h] == [202]
    text = render_report(report)
    _redacted(text)
    assert "Sync Now" in text
    assert "202 accepted" in text
    assert _doctor(db).last_client_version is None
    ReceiverDiagnostics(db).close()
    with database.connect_readonly_database(db) as connection:
        assert fetch_one_int(connection, "select count(*) from receiver_http") == 1


def test_concurrent_counts_and_latency_buckets(tmp_path: Path) -> None:
    db = tmp_path / "receiver.sqlite"
    database.initialize_database(db)
    diagnostics = ReceiverDiagnostics(db)
    events = [
        Observation(Route.CAPABILITIES, HTTPStatus.UNAUTHORIZED, ms)
        for ms in [1, 100, 1000, 1001] * 3
    ]
    with closing(diagnostics), ThreadPoolExecutor(max_workers=3) as pool:
        _ = list(pool.map(diagnostics.record, events))
    (outcome,) = read_report(db).http_24h
    assert outcome.count == len(events)
    assert outcome.under_100_ms == outcome.over_1s == 3
    assert outcome.route == "capabilities"


def test_counters_follow_active_store(tmp_path: Path) -> None:
    first, second = tmp_path / "first.sqlite", tmp_path / "second.sqlite"
    database.initialize_database(second)
    with build_receiver_server(first, host="127.0.0.1", port=0) as server:
        original = server.diagnostics
        server.db_path = second
        assert server.diagnostics is not original
        server.diagnostics.record(
            Observation(Route.CAPABILITIES, HTTPStatus.UNAUTHORIZED, 1)
        )
    assert not read_report(first).http_24h
    assert read_report(second).http_24h[0].count == 1


def test_diagnostic_storage_failure_does_not_change_http_or_leak(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with database.connect_database(db) as connection:
        _ = connection.execute(
            """create trigger fail_diagnostics before insert on receiver_http
            begin select raise(abort, 'INJECTED'); end"""
        )
    with running_receiver(db) as port:
        response = post_raw_batch(port, TOKEN, FIXTURE_PATH.read_bytes())
        assert (response.status, response.body) == (202, SUCCESS_BODY)
        assert post_raw_batch(port, "INJECTED", b"{}").status == 401
    _redacted(caplog.text)
    assert "counters_unavailable" in caplog.text
    assert read_report(db).direct_runs_24h == 1


def test_protocol_failure_and_health_check_do_not_log_request(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    db = tmp_path / "receiver.sqlite"
    with running_receiver(db) as port:
        with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as client:
            client.request("GET", "/health?INJECTED")
            response = client.getresponse()
            assert response.status == 200
            assert EVENT.validate_json(response.read()) == {
                "status": "ok",
                "service": "health-bridge-receiver",
                "local_first_default": 1,
            }
        with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as client:
            client.request("INJECTED", "/PRIVATE_DEVICE")
            response = client.getresponse()
            assert response.status == 501
            _ = response.read()
    (event,) = _events(caplog)
    assert event["route"] == "other"
    assert event["reason"] == "protocol_error"


def test_blocked_sink_drops_excess_without_waiting_and_accounts_for_loss(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    db = tmp_path / "db"
    database.initialize_database(db)
    blocked, resume = Event(), Event()

    def stall(*_args: object, **_kwargs: object) -> None:
        blocked.set()
        _ = resume.wait(5)

    monkeypatch.setattr(DiagnosticLog, "event", stall)
    event = Observation(Route.OTHER, HTTPStatus.NOT_FOUND, 1)
    with closing(ReceiverDiagnostics(db)) as recorder:
        recorder.record(event)
        assert blocked.wait(3)

        def flood() -> None:
            for _ in range(1000):
                recorder.record(event)
            recorder.heartbeat()

        with ThreadPoolExecutor(max_workers=1) as pool:
            try:
                pool.submit(flood).result(timeout=0.5)
            finally:
                resume.set()
    report = read_report(db)
    assert report.dropped_events == 744
    assert report.http_24h[0].count == 257
    assert "incomplete" in render_report(report)


def test_warning_budget_and_periodic_summary(
    caplog: pytest.LogCaptureFixture,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    now = 0.0
    monkeypatch.setattr(diagnostic_log, "time", SimpleNamespace(monotonic=lambda: now))
    sink = DiagnosticLog()
    for _ in range(500):
        sink.warning("counters_unavailable")
    assert len(caplog.records) == 5
    now = 60.0
    sink.summarize(7, stopped=False)
    summary = EVENT.validate_json(caplog.records[-1].getMessage())
    assert summary["warnings"] == 500
    assert summary["suppressed"] == 495
    assert summary["dropped_events"] == 7
    sink.warning("counters_unavailable")
    assert len(caplog.records) == 7
