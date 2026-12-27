from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import cli_lifecycle
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_lifecycle import control
from health_bridge.cli_service import Job
from tests.cli.service_support import FakeJob, owned


@pytest.fixture
def job(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> FakeJob:
    return owned(tmp_path, monkeypatch)


def test_start_stop_repeat_and_restart(job: FakeJob) -> None:
    assert control("start").ok
    assert control("start").ok
    assert job.actions == ["enable", "start"]
    assert control("restart").ok
    assert job.actions[-2:] == ["stop", "start"]
    assert control("stop").ok
    assert control("stop").ok
    assert job.actions == ["enable", "start", "stop", "start", "disable", "stop"]
    record = inspect_installation().installation
    assert record
    assert record.receiving
    assert record.receiving.stopped
    assert record.route_receipt == "3" * 32


def test_scheduled_but_not_running(job: FakeJob) -> None:
    job.job = Job(loaded=False, scheduled=True)
    assert control("stop").ok
    assert job.actions == ["disable"]


def test_failed_restart_restores_active_job(job: FakeJob) -> None:
    assert control("start").ok
    job.fail = 1
    assert not control("restart").ok
    assert job.actions[-3:] == ["stop", "start", "start"]
    assert job.job.pid
    assert job.job.scheduled


def test_failed_start_restores_stopped_intent(job: FakeJob) -> None:
    assert control("stop").ok
    job.fail = 1
    assert not control("start").ok
    record = inspect_installation().installation
    assert record
    assert record.receiving
    assert record.receiving.stopped
    assert not job.job.scheduled
    assert job.actions == ["enable", "start", "disable"]


def test_pending_job_is_not_mutated(job: FakeJob) -> None:
    job.job = replace(job.job, pending=True)
    assert not control("stop").ok
    assert not control("start").ok
    assert not job.actions


def test_reused_port_cannot_prove_health(job: FakeJob) -> None:
    job.job = Job(loaded=True, scheduled=True, pid=41)
    job.owns_port = False
    assert not control("start").ok
    assert not job.actions


@pytest.mark.parametrize("drift", ["content", "replacement", "link", "mode", "missing"])
def test_refuse_drift(job: FakeJob, drift: str) -> None:
    path = job.path
    match drift:
        case "content":
            _ = path.write_bytes(b"other")
        case "link":
            _ = path.with_suffix(".link").hardlink_to(path)
        case "mode":
            path.chmod(0o644)
        case "missing":
            path.unlink()
        case _:
            _ = path.rename(path.with_suffix(".old"))
            _ = path.write_bytes(job.content())
            path.chmod(0o600)
    assert not control("restart").ok
    assert not job.actions


@pytest.mark.parametrize("recovered", [True, False])
def test_unhealthy_live_replacement(
    job: FakeJob, monkeypatch: pytest.MonkeyPatch, *, recovered: bool
) -> None:
    assert control("start").ok

    def launch(_record: object, service: FakeJob, before: Job) -> None:
        service.run(before, start=True)
        service.job = replace(service.job, pid=before.pid + 5100 + len(service.actions))
        service.owns_port = recovered and service.actions.count("start") == 3
        if not service.owns_port:
            raise TimeoutError

    monkeypatch.setattr(cli_lifecycle, "_launch", launch)
    outcome = control("restart")
    assert not outcome.ok
    assert job.actions[-4:] == ["stop", "start", "stop", "start"]
    assert job.owns_port == recovered
    assert ("settings were restored" in outcome.message) == recovered
    assert ("incomplete" in outcome.message) != recovered


@pytest.mark.parametrize("cancelled", [True, False])
def test_pending_after_failed_start_preserves_stop(
    job: FakeJob, monkeypatch: pytest.MonkeyPatch, *, cancelled: bool
) -> None:
    assert control("stop").ok

    def hang(before: Job, *, start: bool) -> None:
        assert start
        job.job = replace(before, pending=True)
        if cancelled:
            raise KeyboardInterrupt
        raise TimeoutError

    monkeypatch.setattr(job, "run", hang)
    if cancelled:
        with pytest.raises(KeyboardInterrupt):
            _ = control("start")
    else:
        outcome = control("start")
        assert not outcome.ok
        assert "incomplete" in outcome.message
    saved = inspect_installation().installation
    assert saved
    assert saved.receiving
    assert saved.receiving.stopped
    assert not job.job.scheduled
    assert job.job.pending


def test_restoration_exception_does_not_clear_stop(
    job: FakeJob, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert control("stop").ok
    job.fail = 1
    monkeypatch.setattr(cli_lifecycle, "_restore", Mock(side_effect=OSError))
    result = control("start")
    assert not result.ok
    assert "incomplete" in result.message
    saved = inspect_installation().installation
    assert saved
    assert saved.receiving
    assert saved.receiving.stopped
