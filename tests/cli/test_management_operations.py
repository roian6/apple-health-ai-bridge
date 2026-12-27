import os
import subprocess
import sysconfig
import time
from http import HTTPStatus
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import cli_events
from health_bridge.receiver.diagnostics import Reason, Route
from health_bridge.receiver.doctor import Outcome, Report
from health_bridge.storage import initialize_database
from tests.cli.pairing_support import manual
from tests.cli.service_support import local, owned
from tests.cli.test_cli_commands import invoke
from tests.cli.test_setup_preflight import rpc


@pytest.mark.parametrize("action", ["start", "stop", "restart", "logs"])
def test_unowned_read_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, action: str
) -> None:
    local(tmp_path, monkeypatch)
    db = tmp_path / ".local/share/health-bridge/health.sqlite"
    initialize_database(db)
    before = db.stat().st_ctime_ns
    result = invoke(action)
    assert result.exit_code == 1
    assert "Traceback" not in result.stderr
    assert db.stat().st_ctime_ns == before
    assert not (tmp_path / ".config").exists()


def test_confirmed_rpc(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    service = owned(tmp_path, monkeypatch)
    assert rpc("service_control", action="start")[0] == 2
    assert rpc("service_control", action="pause", confirmed=True)[0] == 2
    assert b"declined" in rpc("service_control", action="start", confirmed=False)[1]
    assert not service.actions
    assert b'"ok":true' in rpc("service_control", action="start", confirmed=True)[1]
    assert invoke("stop").exit_code == 0


def test_redacted_logs_and_gap(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _ = owned(tmp_path, monkeypatch)
    event = Outcome(
        Route.CAPABILITIES,
        HTTPStatus.UNAUTHORIZED,
        Reason.UNAUTHORIZED,
        1,
        0,
        0,
        0,
        "2026-01-01T00:00:00Z",
    )
    report = Report(
        http_24h=[event], last_client_version="private marker", dropped_events=3
    )
    monkeypatch.setattr(cli_events, "read_report", Mock(return_value=report))
    result = invoke("logs", "--limit", "200", check=True)
    assert "private marker" not in result.stdout
    assert "HTTP 401" in result.stdout
    assert "Gap" in result.stdout
    assert b"private marker" not in rpc("service_logs", limit=200)[1]
    for invalid in (0, 201):
        assert invoke("logs", "--limit", str(invalid)).exit_code == 2
        assert rpc("service_logs", limit=invalid)[0] == 2


def test_follow_no_duplicates_and_interrupt(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = owned(tmp_path, monkeypatch)
    monkeypatch.setattr(cli_events, "_events", Mock(return_value=["safe event"]))
    delays: list[int] = []

    def pause(seconds: int) -> None:
        delays.append(seconds)
        if len(delays) == 3:
            raise KeyboardInterrupt

    monkeypatch.setattr(time, "sleep", pause)
    result = invoke("logs", "--follow")
    assert result.exit_code == 130
    assert result.stdout.count("safe event") == 1


@pytest.mark.parametrize("follow", [False, True])
@pytest.mark.parametrize("closed", [False, True])
def test_logs_closed_output(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, follow: bool, closed: bool
) -> None:
    _ = owned(tmp_path, monkeypatch)
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    argv = [str(cli), "logs", *(["--follow"] if follow else [])]
    if closed:
        result = subprocess.run(
            ["/bin/sh", "-c", 'exec "$@" 1>&-', "sh", *argv],
            capture_output=True,
            timeout=8,
            check=False,
        )
    else:
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(
                argv, stdout=writer, stderr=subprocess.PIPE, check=False, timeout=8
            )
        finally:
            os.close(writer)
    assert result.returncode == 1
    assert result.stderr == b""


@pytest.mark.parametrize("action", ["start", "stop", "restart"])
def test_fresh_and_manual_controls_give_the_recovery_command(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, action: str
) -> None:

    local(tmp_path, monkeypatch)
    fresh = invoke(action)
    assert fresh.exit_code == 1
    assert "No guided setup found" in fresh.stderr
    assert "health-bridge setup" in fresh.stderr
    assert not list(tmp_path.iterdir())
    _ = manual(tmp_path, monkeypatch)
    message = invoke(action)
    assert message.exit_code == 1
    assert "guided background receivers" in message.stderr
    assert "health-bridge setup" in message.stderr
    assert "usual service manager" not in message.stderr
