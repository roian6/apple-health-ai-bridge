from dataclasses import dataclass, field, replace
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import cli_lifecycle, cli_service
from health_bridge.cli_installation import Installation, Receiving
from health_bridge.cli_service import Job
from health_bridge.cli_setup_lock import setup_transaction
from tests.cli.test_cli_installation_state import save

URL = "https://receiver.internal/team/v1/batches"


def local(home: Path, patch: pytest.MonkeyPatch) -> None:
    home.chmod(0o700)
    patch.setenv("HOME", str(home))
    patch.delenv("XDG_CONFIG_HOME", raising=False)
    patch.setattr(cli_service, "free_port", Mock(return_value=True))
    patch.setattr(cli_lifecycle, "check_local_receiver", Mock(return_value=True))


@dataclass
class FakeJob:
    path: Path
    job: Job = field(default_factory=lambda: Job(loaded=False, scheduled=False))
    actions: list[str] = field(default_factory=list)
    fail: int = 0
    owns_port: bool = True

    def content(self) -> bytes:
        return b"synthetic unit"

    def inspect(self) -> Job:
        return self.job

    def schedule(self, *, enabled: bool) -> None:
        self.actions.append("enable" if enabled else "disable")
        self.job = replace(self.job, scheduled=enabled)

    def run(self, job: Job, *, start: bool) -> None:
        assert job == self.job
        self.actions.append("start" if start else "stop")
        if start and self.fail:
            self.fail -= 1
            raise ValueError
        self.job = replace(job, loaded=start, pid=4200 if start else 0)

    def listening(self, pid: int) -> bool:
        return self.owns_port and self.job.pid == pid


def fixture(home: Path, patch: pytest.MonkeyPatch) -> Installation:
    local(home, patch)
    record = save(home)
    settings = Receiving(host="127.0.0.1", upload=URL, route="https", background=True)
    updated = record.model_copy(update={"receiving": settings})
    with setup_transaction(Path(record.db_identity.path)) as tx:
        tx.checkpoint(updated)
    return updated


def owned(home: Path, patch: pytest.MonkeyPatch) -> FakeJob:
    record = fixture(home, patch)
    assert record.receiving
    service = FakeJob(home / "owned.service")
    patch.setattr(cli_lifecycle, "manager", Mock(return_value=service))
    with setup_transaction(Path(record.db_identity.path)) as tx:
        _ = cli_service.install(tx, record, service)
    return service
