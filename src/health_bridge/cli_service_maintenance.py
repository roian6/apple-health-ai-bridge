"""Preview and reconcile one receipt-scoped receiver in the user's session."""

import re
import sys
import time
from collections.abc import Callable
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Literal

from health_bridge import __version__, cli_lifecycle, cli_service
from health_bridge import connect_config as files
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    executable_identity,
    inspect_installation,
    present,
)
from health_bridge.cli_mailbox_maintenance import apply_mailbox, inspect_mailbox
from health_bridge.cli_service import Job, Manager
from health_bridge.cli_setup_launchd import LaunchAgent
from health_bridge.cli_setup_lock import SetupTransaction, checkpoint_phase
from health_bridge.cli_setup_systemd import Systemd
from health_bridge.cli_tailscale import fingerprint
from health_bridge.launchd import LaunchdServiceError


@dataclass(frozen=True, slots=True)
class ServicePlan:
    label: str
    state: Literal["change", "unchanged", "conflict"]
    snapshot: str
    stopped: bool
    upgrade: bool

    @checkpoint_phase()
    def apply(self, tx: SetupTransaction) -> Callable[[], None]:
        record = tx.saved
        if (
            not record
            or not tx.active
            or self.state != "change"
            or (self.upgrade and not tx.allow_upgrade)
            or inspect_service(record, upgrade=self.upgrade) != self
        ):
            raise ValueError
        try:
            if record.transport == "icloud-mailbox":
                return apply_mailbox(tx, record, self.snapshot, upgrade=self.upgrade)
            before = _observe(record, upgrade=self.upgrade)
            if before.plan != self:
                raise ValueError
            if self.upgrade:
                return _Refresh(tx, before).apply()
            _remove(tx, before)
        except LaunchdServiceError as exc:
            raise ValueError from exc
        return _done


def _done() -> None:
    pass


def inspect_service(record: Installation, *, upgrade: bool) -> ServicePlan | None:
    if not record.service_receipt:
        return None
    if record.transport == "direct" and not record.receiving:
        return None
    try:
        if (
            inspect_installation(allow_upgrade=upgrade or record.removing).installation
            != record
        ):
            raise ValueError
        if record.transport == "icloud-mailbox":
            label, scope, stopped = inspect_mailbox(record, upgrade=upgrade)
            return ServicePlan(
                label,
                "change" if not upgrade or record != _current(record) else "unchanged",
                scope,
                stopped,
                upgrade,
            )
        return _observe(record, upgrade=upgrade).plan
    except cli_lifecycle.ERRORS:
        return ServicePlan(
            "Unverified background receiver",
            "conflict",
            fingerprint(record.installation_id, record.service_receipt),
            stopped=False,
            upgrade=upgrade,
        )


@dataclass(frozen=True, slots=True)
class _Observed:
    plan: ServicePlan
    record: Installation
    service: Manager
    job: Job
    file: files.Snapshot | None


def _manager(record: Installation) -> Manager:
    manager = cli_lifecycle.manager(record)
    if isinstance(manager, (Systemd, LaunchAgent)):
        return replace(manager, upgrading=True)
    return manager


def _current(record: Installation) -> Installation:
    return record.model_copy(
        update={
            "executable": executable_identity(),
            "package_version": __version__,
        }
    )


def _inspect(record: Installation, service: Manager) -> Job:
    cli_service.verify(record, service, allow_upgrade=True)
    job = service.inspect()
    cli_service.verify(record, service, allow_upgrade=True)
    if job.pending:
        raise ValueError
    return job


def _previous_template(service: Manager, record: Installation, data: bytes) -> Manager:
    if not isinstance(service, (Systemd, LaunchAgent)) or data == service.content():
        return service
    if record != _current(record):
        # The old launcher may already be gone. Take only a Python basename
        # before -I. _inspect still requires the complete reconstructed file,
        # its recorded inode and the manager's loaded command to agree.
        pattern = (
            rb"/(python(?:3(?:\.[0-9]{1,2}t?)?)?)"
            rb'(?:" "-I"|</string>\s*<string>-I</string>)'
        )
        match = re.search(pattern, data)
        if match:
            service = replace(service, interpreter=match[1].decode("ascii"))
    if (
        isinstance(service, LaunchAgent)
        and not record.package_version
        and data != service.content()
    ):
        service = replace(service, legacy_template=True)
    return service


def _observe(record: Installation, *, upgrade: bool) -> _Observed:
    settings = record.receiving
    if not settings or not settings.background or settings.pending_service:
        raise ValueError
    service = _manager(record)
    current = files.read(service.path, private=True)
    if current:
        service = _previous_template(service, record, current.data)
        job = _inspect(record, service)
        if current.data != service.content():
            raise ValueError
    else:
        # Retry a removal interrupted after unlink but before its checkpoint.
        if (
            record.removing
            and not upgrade
            and isinstance(service, Systemd)
            and service.removed_failed()
        ):
            job = Job(loaded=False, scheduled=False)
        else:
            job = service.inspect()
        if (
            upgrade
            or job != Job(loaded=False, scheduled=False)
            or present(service.path)
        ):
            raise ValueError
    if upgrade and settings.stopped and (job.pid or job.scheduled):
        raise ValueError
    legacy = isinstance(service, LaunchAgent) and service.legacy_template
    drift = upgrade and (legacy or record != _current(record))
    scope = fingerprint(
        record.installation_id,
        record.executable.model_dump(),
        record.package_version,
        record.service_receipt,
        settings.model_dump(),
        asdict(job),
        current.identity if current else None,
        current.digest if current else None,
        executable_identity().model_dump() if upgrade else None,
    )
    plan = ServicePlan(
        str(service.path),
        "change" if drift or not upgrade else "unchanged",
        scope,
        settings.stopped,
        upgrade,
    )
    return _Observed(plan, record, service, job, current)


def _reload(service: Manager) -> None:
    if isinstance(service, Systemd):
        service.reload()


def _disable(record: Installation, service: Manager, expected: Job) -> None:
    job = _inspect(record, service)
    if job != expected:
        raise ValueError
    if job.scheduled:
        service.schedule(enabled=False)
        job = _inspect(record, service)
        if job.scheduled or job.pid != expected.pid:
            raise ValueError
    if job.pid or (job.loaded and sys.platform == "darwin"):
        service.run(job, start=False)
    after = _inspect(record, service)
    if after.pid or after.scheduled or (after.loaded and sys.platform == "darwin"):
        raise ValueError


def _remove(tx: SetupTransaction, before: _Observed) -> None:
    service = before.service
    settings = before.record.receiving
    if not settings:
        raise ValueError
    if before.file:
        _disable(before.record, service, before.job)
        files.remove(service.path, before.file)
    if isinstance(service, Systemd) and (before.file or before.record.removing):
        service.reload()
        service.reset_removed_failure()
    if service.inspect() != Job(loaded=False, scheduled=False) or present(service.path):
        raise ValueError
    cleared = settings.model_copy(update={"service_file": None})
    tx.checkpoint(
        before.record.model_copy(update={"receiving": cleared, "service_receipt": None})
    )


def _bind(record: Installation, path: Path, expected: files.Snapshot) -> Installation:
    if not record.receiving:
        raise ValueError
    identity = FileIdentity.capture(path)
    if files.read(path, private=True) != expected:
        raise ValueError
    settings = record.receiving.model_copy(update={"service_file": identity})
    return record.model_copy(update={"receiving": settings})


def _resume(record: Installation, service: Manager, previous: Job) -> None:
    settings = record.receiving
    if not settings:
        raise ValueError
    initial = _inspect(record, service)
    if initial.pid or initial.scheduled:
        raise ValueError
    if settings.stopped or not (previous.pid or previous.scheduled):
        return
    # Never re-arm a previous installation if its launcher is gone or replaced.
    if FileIdentity.capture(Path(record.executable.path)) != record.executable:
        raise ValueError
    if previous.scheduled:
        service.schedule(enabled=True)
    current = _inspect(record, service)
    if current.scheduled != previous.scheduled or current.pid:
        raise ValueError
    if not previous.pid:
        return
    _launch(record, service, current, settings.host)


def _launch(record: Installation, service: Manager, current: Job, host: str) -> None:
    if not cli_service.free_port(host):
        raise ValueError
    service.run(current, start=True)
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        job = service.inspect()
        if not job.pending and cli_lifecycle.healthy(service, job, host):
            if _inspect(record, service) != job or job.scheduled != current.scheduled:
                raise ValueError
            return
        time.sleep(0.2)
    raise TimeoutError


@dataclass(slots=True)
class _Refresh:
    tx: SetupTransaction
    before: _Observed
    installed: files.Snapshot | None = None
    activated: Installation | None = None

    def apply(self) -> Callable[[], None]:
        previous = self.before
        if not previous.file:
            raise ValueError
        path = previous.service.path
        desired = _current(previous.record)
        service = _manager(desired)
        if service.path != path:
            raise ValueError
        data = service.content()
        try:
            _disable(previous.record, previous.service, previous.job)
            try:
                self.installed = files.replace(path, previous.file, data)
            except files.PublicationError as exc:
                self.installed = exc.saved
                raise
            desired = _bind(desired, path, self.installed)
            self.tx.checkpoint(desired)
            _reload(service)
            _ = _inspect(desired, _manager(desired))
            self.activated = desired
            _resume(desired, _manager(desired), previous.job)
        except BaseException:
            self.undo()
            raise
        return self.undo

    @checkpoint_phase()
    def undo(self) -> None:
        previous = self.before
        if not previous.file:
            raise ValueError
        path = previous.service.path
        record = previous.record
        try:
            if self.activated:
                service = _manager(self.activated)
                _disable(self.activated, service, _inspect(self.activated, service))
            if self.installed:
                restored = files.replace(path, self.installed, previous.file.data)
                record = _bind(record, path, restored)
                self.tx.checkpoint(record)
                _reload(previous.service)
            self._restore_manager(record)
        except cli_lifecycle.ERRORS as exc:
            msg = "Could not verify recovery of the previous background receiver."
            raise RuntimeError(msg) from exc

    def _restore_manager(self, record: Installation) -> None:
        previous = self.before
        manager = _manager(record)
        if isinstance(previous.service, (Systemd, LaunchAgent)):
            manager = replace(previous.service, record=record)
        current = _inspect(record, manager)
        if current == previous.job:
            return
        if current.pid and current.pid == previous.job.pid:
            if previous.job.scheduled and not current.scheduled:
                if (
                    FileIdentity.capture(Path(record.executable.path))
                    != record.executable
                ):
                    raise ValueError
                manager.schedule(enabled=True)
            if _inspect(record, manager) != previous.job:
                raise ValueError
            return
        _resume(record, manager, previous.job)
