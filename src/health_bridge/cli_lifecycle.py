"""Observe, change and verify only the recorded Direct receiver job."""

import sys
import time
from dataclasses import dataclass
from typing import Final

from health_bridge import cli_service
from health_bridge.cli_installation import Installation, State, inspect_installation
from health_bridge.cli_service import PORT, Action, Job, Manager, verify
from health_bridge.cli_setup_launchd import LaunchAgent
from health_bridge.cli_setup_lock import (
    SetupTransaction,
    checkpoint_phase,
    setup_transaction,
)
from health_bridge.cli_setup_network import check_local_receiver
from health_bridge.launchd.models import LaunchdServiceError

ERRORS: Final = (ValueError, OSError, KeyError, RuntimeError, LaunchdServiceError)
UNMANAGED: Final = (
    "No verified background receiver here. Use your usual service manager."
)
FAILED: Final = "Cannot verify the background receiver. Run health-bridge doctor."


@dataclass(frozen=True, slots=True)
class Result:
    ok: bool
    message: str


def manager(record: Installation) -> Manager:
    from health_bridge.cli_setup_systemd import Systemd  # noqa: PLC0415

    if sys.platform not in {"darwin", "linux"}:
        raise ValueError
    _ = cli_service.account()
    return LaunchAgent(record) if sys.platform == "darwin" else Systemd(record)


def observed(record: Installation, service: Manager) -> Job:
    verify(record, service)
    state = service.inspect()
    verify(record, service)
    if state.pending:
        raise ValueError
    return state


def healthy(service: Manager, job: Job, host: str) -> bool:
    return bool(
        job.pid
        and service.listening(job.pid)
        and check_local_receiver(host, PORT)
        and service.inspect() == job
        and service.listening(job.pid)
    )


def _schedule(
    record: Installation, service: Manager, before: Job, *, enabled: bool
) -> Job:
    if before.scheduled == enabled:
        return before
    if observed(record, service) != before:
        raise ValueError
    service.schedule(enabled=enabled)
    after = observed(record, service)
    if after.scheduled != enabled or after.pid != before.pid:
        raise ValueError
    return after


def _launch(record: Installation, service: Manager, before: Job) -> None:
    settings = record.receiving
    if not settings or not cli_service.free_port(settings.host):
        raise ValueError
    service.run(before, start=True)
    deadline = time.monotonic() + 6
    while True:
        job = service.inspect()
        if not job.pending and healthy(service, job, settings.host):
            verify(record, service)
            return
        if time.monotonic() >= deadline:
            raise ValueError
        time.sleep(0.2)


def _stop(record: Installation, service: Manager, job: Job) -> None:
    if job.loaded:
        service.run(job, start=False)
    after = observed(record, service)
    if after.pid or after.scheduled != job.scheduled:
        raise ValueError


def _intent(
    tx: SetupTransaction, record: Installation, *, stopped: bool
) -> Installation:
    if not record.receiving:
        raise ValueError
    if record.receiving.stopped == stopped:
        return record
    updated = record.model_copy(
        update={"receiving": record.receiving.model_copy(update={"stopped": stopped})}
    )
    tx.checkpoint(updated)
    return updated


def _settle(record: Installation, service: Manager, before: Job) -> Job:
    deadline = time.monotonic() + 1
    while True:
        verify(record, service)
        current = service.inspect()
        verify(record, service)
        if not current.pending:
            return current
        if time.monotonic() >= deadline:
            # Do not issue another process action for an unresolved job.
            if (
                not before.scheduled
                and current.scheduled
                and service.inspect() == current
            ):
                service.schedule(enabled=False)
            raise ValueError
        time.sleep(0.1)


def _restore(record: Installation, service: Manager, before: Job) -> None:
    settings = record.receiving
    if not settings:
        raise ValueError
    current = _settle(record, service, before)
    if current.pid and (not before.pid or not healthy(service, current, settings.host)):
        _stop(record, service, current)
        current = observed(record, service)
    current = _schedule(record, service, current, enabled=before.scheduled)
    if before.pid and not current.pid:
        _launch(record, service, current)
    final = observed(record, service)
    if final.scheduled != before.scheduled or bool(final.pid) != bool(before.pid):
        raise ValueError
    if before.pid and not healthy(service, final, settings.host):
        raise ValueError


@checkpoint_phase()
def _recover(tx: SetupTransaction, before: Job, *, stopped: bool) -> Result:
    try:
        if not tx.saved:
            raise ValueError
        # Persist the login guard before waiting on an uncertain manager.
        record = _intent(tx, tx.saved, stopped=stopped)
        _restore(record, manager(record), before)
    except ERRORS:
        return Result(
            ok=False,
            message="Recovery incomplete. Check the service manager.",
        )
    return Result(
        ok=False,
        message="Could not start the receiver. Previous settings were restored.",
    )


def change(
    tx: SetupTransaction,
    record: Installation,
    action: Action,
    *,
    first_install: bool = False,
) -> Result:
    settings = record.receiving
    if not settings or not settings.background or tx.saved != record:
        return Result(ok=False, message=FAILED)
    service = manager(record)
    before = observed(record, service)
    if action == "stop":
        job = _schedule(record, service, before, enabled=False)
        if job.pid or (job.loaded and sys.platform == "darwin"):
            _stop(record, service, job)
        _ = _intent(tx, record, stopped=True)
        return Result(ok=True, message="Receiver stopped. Automatic start is off.")
    # A newly published RunAtLoad plist did not exist before installation.
    previous = Job(loaded=False, scheduled=False) if first_install else before
    stopped = settings.stopped or (
        first_install and (before.scheduled or isinstance(service, LaunchAgent))
    )
    try:
        return _start(tx, record, action, before)
    except ERRORS:
        return _recover(tx, previous, stopped=stopped)
    except BaseException:
        _ = _recover(tx, previous, stopped=stopped)
        raise


def _start(
    tx: SetupTransaction, record: Installation, action: Action, before: Job
) -> Result:
    settings = record.receiving
    if not settings:
        raise ValueError
    if (
        before.pid
        and action == "start"
        and not healthy(manager(record), before, settings.host)
    ):
        return Result(ok=False, message=FAILED)
    if not before.pid and not cli_service.free_port(settings.host):
        raise ValueError
    running = _intent(tx, record, stopped=False)
    service = manager(running)
    job = _schedule(running, service, before, enabled=True)
    if action == "restart" and job.pid:
        _stop(running, service, job)
        job = observed(running, service)
    if not job.pid:
        _launch(running, service, job)
    elif not healthy(service, job, settings.host):
        raise ValueError
    return Result(ok=True, message="Receiver is running. Local health check passed.")


def _guidance(state: State, record: Installation | None) -> str:
    messages = {
        State.UNOWNED: UNMANAGED,
        State.FRESH: (
            "No guided setup found on this computer. Run health-bridge setup first."
        ),
        State.RETAINED: "Receiving was removed. Run health-bridge setup to restore it.",
    }
    if state in messages:
        return messages[state]
    if record and record.removal_pending:
        return "Finish removal with health-bridge uninstall."
    if record and record.transport == "icloud-mailbox":
        return "Check Cloud receiving with health-bridge mailbox service status."
    if record and record.receiving and not record.receiving.background:
        return (
            "Background controls only manage guided background receivers. "
            "Run health-bridge setup to view your manual start command."
        )
    return FAILED


def control(action: Action) -> Result:
    snapshot = inspect_installation()
    record = snapshot.installation
    if (
        not record
        or (record.removal_pending and action != "stop")
        or not record.receiving
        or record.receiving.pending_service
        or not record.receiving.service_file
        or snapshot.state not in {State.SAVED, State.INTERRUPTED}
        or record.transport != "direct"
    ):
        return Result(ok=False, message=_guidance(snapshot.state, record))
    try:
        with setup_transaction(snapshot.db) as tx:
            return change(tx, record, action)
    except ERRORS:
        return Result(ok=False, message=FAILED)
