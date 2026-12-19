from __future__ import annotations

import os
import socket
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http import HTTPStatus
from http.client import HTTPConnection
from pathlib import Path
from subprocess import run
from threading import Event
from typing import TYPE_CHECKING

import pytest

from health_bridge.ingest import ingest_fixture
from health_bridge.launchd.models import service_paths
from health_bridge.private_files import ensure_private_directory
from health_bridge.receiver.diagnostics import Observation, Route
from health_bridge.receiver.doctor import read_report, render_report
from health_bridge.receiver.server import build_receiver_server
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.storage import database
from tests.receiver.test_diagnostics import TOKEN
from tests.receiver.test_legacy_http_contract import FIXTURE_PATH, running_receiver

if TYPE_CHECKING:
    from collections.abc import Callable

UNKNOWN = "iOS/1.2.4-b92746"


def diagnostic_request(
    port: int,
    body: bytes,
    *,
    path: str = "/v1/batches",
    agent: str = "synthetic",
) -> int:
    with closing(HTTPConnection("127.0.0.1", port, timeout=3)) as client:
        client.request(
            "POST",
            path,
            body,
            {
                "Authorization": f"Bearer {TOKEN}",
                "User-Agent": agent,
            },
        )
        response = client.getresponse()
        _ = response.read()
        return response.status


def test_unknown_numeric_release_never_leaves_http_parser(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with running_receiver(db) as port:
        assert diagnostic_request(port, FIXTURE_PATH.read_bytes(), agent=UNKNOWN) == 202
    assert UNKNOWN not in caplog.text
    assert UNKNOWN.encode() not in db.read_bytes()
    assert read_report(db).last_client_version is None


def test_doctor_redacts_prior_unknown_build(tmp_path: Path) -> None:
    db = tmp_path / "receiver.sqlite"
    _ = create_receiver_token(db, label="synthetic", token=TOKEN)
    with running_receiver(db) as port:
        assert diagnostic_request(port, FIXTURE_PATH.read_bytes()) == 202
    with database.connect_database(db) as connection:
        _ = connection.execute("update receiver_http set client_version=?", (UNKNOWN,))
    report = read_report(db)
    assert UNKNOWN not in render_report(report)
    assert report.last_client_version is None
    result = run(
        ["health-bridge", "receiver", "doctor", "--db", str(db), "--json"],
        capture_output=True,
        text=True,
        check=True,
        timeout=15,
    )
    assert UNKNOWN not in result.stdout + result.stderr


@pytest.mark.parametrize(
    ("line", "status"),
    [
        (b"GET /PRIVATE_PATH?INJECTED EXTRA HTTP/1.1", b"400 Bad Request"),
        (b"INJECTED /PRIVATE_PATH HTTP/1.1", b"501 Not Implemented"),
    ],
)
def test_parser_errors_use_fixed_reason_and_body(
    tmp_path: Path,
    line: bytes,
    status: bytes,
) -> None:
    with (
        running_receiver(tmp_path / "db") as port,
        socket.create_connection(("127.0.0.1", port), timeout=3) as client,
    ):
        client.sendall(line + b"\r\nHost: synthetic\r\n\r\n")
        with client.makefile("rb") as stream:
            headers, body = stream.read().split(b"\r\n\r\n")
    for surface in (headers, body):
        assert b"INJECTED" not in surface
        assert b"PRIVATE_PATH" not in surface
    assert headers.splitlines()[0].endswith(status)
    assert body == b'{"error":"protocol_error"}'


@pytest.mark.parametrize("conflict", [False, True])
def test_receiver_start_sanitizes_path_and_migration_errors(
    tmp_path: Path,
    *,
    conflict: bool,
) -> None:
    db = tmp_path / "INJECTED.sqlite"
    if conflict:
        with closing(sqlite3.connect(db)) as connection:
            _ = connection.execute("create table receiver_http (INJECTED text)")
    else:
        db.mkdir()
    result = run(
        ["health-bridge", "receiver", "start", "--db", str(db)],
        check=False,
        capture_output=True,
        timeout=15,
        text=True,
    )
    assert result.returncode == 1
    assert "INJECTED" not in result.stdout + result.stderr
    assert "Traceback" not in result.stderr
    assert "receiver_http" not in result.stderr
    assert "receiver_start_failed" in result.stderr


def _assert_no_wait(db: Path, action: Callable[[], None]) -> None:
    entered = Event()
    finished = Event()

    def attempt() -> None:
        entered.set()
        action()
        finished.set()

    with ThreadPoolExecutor(max_workers=1) as executor:
        with database.database_access_lock(db, exclusive=True, create=False):
            task = executor.submit(attempt)
            assert entered.wait(3)
            assert finished.wait(0.2)
        task.result(timeout=3)


@pytest.mark.parametrize("heartbeat", [True, False])
def test_held_access_lock_never_blocks_observer(
    tmp_path: Path,
    *,
    heartbeat: bool,
) -> None:
    db = tmp_path / "db"
    with build_receiver_server(db, host="127.0.0.1", port=0) as server:
        recorder = server.diagnostics

        def attempt() -> None:
            if heartbeat:
                recorder.heartbeat()
            else:
                recorder.record(Observation(Route.OTHER, HTTPStatus.NOT_FOUND, 1))

        _assert_no_wait(db, attempt)


def test_held_access_lock_does_not_delay_rejection(tmp_path: Path) -> None:
    db = tmp_path / "db"
    with running_receiver(db) as port:

        def reject() -> None:
            assert diagnostic_request(port, b"", path="/unknown") == 404

        _assert_no_wait(db, reject)


def test_service_log_flood_is_bounded_and_rolls_up(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    db = tmp_path / "db"
    with running_receiver(db) as port:
        for _ in range(60):
            assert diagnostic_request(port, b"", path="/unknown") == 404
    assert len(caplog.records) <= 6
    assert "suppressed" in caplog.text
    assert read_report(db).http_24h[0].count == 60


def test_service_rotates_private_stderr_without_changing_inode(tmp_path: Path) -> None:
    paths = service_paths(tmp_path)
    ensure_private_directory(paths.state_dir)
    limit = 1024 * 1024
    _ = paths.stderr_log.write_bytes((b"old-line\n" * limit)[:limit])
    paths.stderr_log.chmod(0o600)
    before = paths.stderr_log.stat()
    with paths.stderr_log.open("ab") as stream:
        result = run(
            [
                "health-bridge",
                "receiver",
                "start",
                "--service-config",
                str(paths.config),
            ],
            env={**os.environ, "HOME": str(tmp_path)},
            stderr=stream,
            timeout=15,
            check=False,
        )
    after = paths.stderr_log.stat()
    assert result.returncode != 0
    assert 0 < after.st_size < limit
    assert after.st_ino == before.st_ino
    assert after.st_mode & 0o777 == 0o600
    assert b"old-line" in paths.stderr_log.read_bytes()
    assert not paths.stderr_log.read_bytes().endswith(b"old-line\n")


@pytest.mark.parametrize("name", ["receiver", "delivery"])
def test_fixture_filename_cannot_forge_transport(tmp_path: Path, name: str) -> None:
    db = tmp_path / "db"
    fixture = tmp_path / name
    _ = fixture.write_bytes(FIXTURE_PATH.read_bytes())
    _ = ingest_fixture(db, fixture)
    report = read_report(db)
    assert report.direct_runs_24h == report.mailbox_runs_24h == 0
    assert report.last_accepted_age_seconds["any"] is None
    with database.connect_readonly_database(db) as connection:
        assert connection.execute(
            "select fixture_name, origin from sync_runs"
        ).fetchone() == (f"fixture:{name}", "fixture")


def test_legacy_runs_are_explicitly_unattributed(tmp_path: Path) -> None:
    db = tmp_path / "db"
    database.initialize_database(db)
    with database.connect_database(db) as connection:
        _ = connection.execute(
            """insert into sync_runs (started_at, finished_at, status, fixture_name)
            values (datetime('now'), datetime('now'), 'succeeded', 'receiver')"""
        )
    report = read_report(db)
    assert report.direct_runs_24h == 0
    assert "Unattributed 1" in render_report(report)


def test_doctor_reference_covers_read_and_replay_limits() -> None:
    reference = Path("docs/reference/cli.md").read_text()
    section = reference.split("### Diagnosing unattended sync")[1].split("## Mailbox")[
        0
    ]
    words = " ".join(section.lower().split())
    for term in (
        "rollback",
        "lifecycle lock",
        "json only",
        "under_100_ms",
        "over_1s",
        "server",
        "store",
        "installation",
        "unbound",
        "never suppress",
    ):
        assert term in words
