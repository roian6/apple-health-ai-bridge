"""Maintain only the saved receiver's verified Mailbox LaunchAgent."""

import os
import re
import sys
import time
from collections.abc import Callable
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Final

from health_bridge import __version__
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    executable_identity,
)
from health_bridge.cli_service import PORT, Job
from health_bridge.cli_setup_launchd import gui_available
from health_bridge.cli_setup_lock import SetupTransaction, checkpoint_phase
from health_bridge.cli_setup_network import check_installation_listener
from health_bridge.cli_tailscale import fingerprint
from health_bridge.launchd import (
    LaunchctlAdapter,
    LaunchdServiceError,
    LaunchdServiceRequest,
    active_launch_agent_artifacts_exist,
    load_owned_launch_agent_request,
    remove_launch_agent_artifacts,
)
from health_bridge.launchd.artifacts import (
    artifact_generation,
    remaining_launch_agent_artifacts,
    replace_launch_agent_artifacts,
)
from health_bridge.launchd.models import LAUNCH_AGENT_LABEL, service_paths

_NOT_FOUND: Final = 113


def _manager() -> LaunchctlAdapter:
    if sys.platform != "darwin" or not gui_available():
        raise ValueError
    return LaunchctlAdapter(
        launchctl=Path("/bin/launchctl"), uid=os.getuid(), timeout_seconds=20
    )


def _observe(manager: LaunchctlAdapter, request: LaunchdServiceRequest | None) -> Job:
    status = manager.inspect()
    if status.returncode == _NOT_FOUND and "Could not find service" in status.stderr:
        return Job(loaded=False, scheduled=False)
    if status.returncode or request is None:
        raise ValueError
    text = status.stdout
    args = [
        str(request.executable),
        "receiver",
        "start",
        "--service-config",
        str(request.paths.config),
    ]
    if (
        not text.startswith(f"gui/{request.uid}/{LAUNCH_AGENT_LABEL} = {{")
        or re.findall(r"^\s*path = (.+)$", text, re.MULTILINE)
        != [str(request.paths.manifest)]
        or re.findall(r"^\s*program = (.+)$", text, re.MULTILINE) != [args[0]]
        or "\n\targuments = {\n\t\t" + "\n\t\t".join(args) + "\n\t}" not in text
    ):
        raise ValueError
    states = re.findall(r"^\tstate = (.+)$", text, re.MULTILINE)
    pids = [m[1] for m in re.finditer(r"^\tpid = (\d+)$", text, re.MULTILINE)]
    if states == ["running"] and len(pids) == 1 and int(pids[0]) > 1:
        return Job(loaded=True, scheduled=True, pid=int(pids[0]))
    if not pids and states in (["waiting"], ["not running"], ["exited"]):
        return Job(loaded=True, scheduled=True)
    raise ValueError


def _request(record: Installation) -> LaunchdServiceRequest | None:
    paths = service_paths(Path(record.canonical_home))
    if not active_launch_agent_artifacts_exist(paths):
        return None
    request = load_owned_launch_agent_request(paths.config)
    if (
        not record.native_identity
        or request.executable != Path(record.executable.path)
        or request.db_path != Path(record.db_identity.path)
        or request.uid != record.uid
        or request.port != PORT
        or record.mailbox_binding != artifact_generation(request)
    ):
        raise ValueError
    return request


def inspect_mailbox(record: Installation, *, upgrade: bool) -> tuple[str, str, bool]:
    manager = _manager()
    if record.mailbox_removal:
        if (
            upgrade
            or not record.removing
            or not record.mailbox_binding
            or _observe(manager, None).loaded
        ):
            raise ValueError
        paths = service_paths(Path(record.canonical_home))
        remaining = remaining_launch_agent_artifacts(
            paths, record.mailbox_binding, record.mailbox_removal
        )
        scope = fingerprint(record.model_dump(), remaining)
        return str(paths.manifest), scope, True
    request = _request(record)
    job = _observe(manager, request)
    # Bootstrap of an idle RunAtLoad agent would start a stopped receiver.
    if upgrade and (not request or (job.loaded and not job.pid)):
        raise ValueError
    paths = service_paths(Path(record.canonical_home))
    files = (
        [
            FileIdentity.capture(path).model_dump()
            for path in (paths.manifest, paths.config, paths.ownership)
        ]
        if request
        else []
    )
    scope = fingerprint(
        record.installation_id,
        record.service_receipt,
        record.native_identity,
        record.mailbox_binding,
        files,
        asdict(job),
        str(request),
        executable_identity().model_dump() if upgrade else None,
    )
    return str(paths.manifest), scope, not job.loaded


def _current(record: Installation) -> Installation:
    return record.model_copy(
        update={"executable": executable_identity(), "package_version": __version__}
    )


def _unload(
    manager: LaunchctlAdapter,
    record: Installation,
    request: LaunchdServiceRequest,
    job: Job,
) -> None:
    if _observe(manager, request) != job or _request(record) != request:
        raise ValueError
    if job.loaded and manager.bootout().returncode:
        raise ValueError


def _load(
    manager: LaunchctlAdapter, record: Installation, request: LaunchdServiceRequest
) -> None:
    if (
        FileIdentity.capture(request.executable) != record.executable
        or _observe(manager, request).loaded
        or _request(record) != request
        or manager.bootstrap(request.paths.manifest).returncode
    ):
        raise ValueError
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        try:
            if _observe(manager, request).pid and check_installation_listener(
                record, request.port
            ):
                return
        except ValueError:
            pass
        time.sleep(0.25)
    raise TimeoutError


@dataclass(slots=True)
class _Refresh:
    tx: SetupTransaction
    manager: LaunchctlAdapter
    previous: Installation
    request: LaunchdServiceRequest
    job: Job
    updated: Installation | None = None

    def apply(self) -> Callable[[], None]:
        updated = _current(self.previous)
        new = replace(self.request, executable=Path(updated.executable.path))
        if self.job.loaded and not self.job.pid:
            raise ValueError
        stopped = False
        try:
            _unload(self.manager, self.previous, self.request, self.job)
            stopped = bool(self.job.pid)
            self._verify(self.previous, self.request)
            with replace_launch_agent_artifacts(
                self.request,
                new,
                expected_generation=self.previous.mailbox_binding,
                on_rollback=self._rebind,
            ) as generation:
                self.updated = updated.model_copy(
                    update={"mailbox_binding": generation}
                )
            self._verify(self.updated, new)
            self.tx.checkpoint(self.updated)
            if self.job.pid:
                _load(self.manager, self.updated, new)
        except BaseException:
            if stopped or self.updated:
                self.undo()
            raise
        return self.undo

    def _rebind(self, generation: str) -> None:
        # Publication can fail before the context manager yields. Keep the
        # restored identity even if the receiver was already unloaded.
        restored = self.previous.model_copy(update={"mailbox_binding": generation})
        if _request(restored) != self.request:
            raise ValueError
        self.tx.checkpoint(restored)
        self.previous = restored
        self.updated = None

    def _verify(self, record: Installation, expected: LaunchdServiceRequest) -> None:
        if _observe(self.manager, expected).loaded or _request(record) != expected:
            raise ValueError

    @checkpoint_phase()
    def undo(self) -> None:
        try:
            restored = self.previous
            if self.updated:
                new = replace(
                    self.request, executable=Path(self.updated.executable.path)
                )
                _unload(self.manager, self.updated, new, _observe(self.manager, new))
                self._verify(self.updated, new)
                with replace_launch_agent_artifacts(
                    new, self.request, expected_generation=self.updated.mailbox_binding
                ) as generation:
                    # Restored bytes have a new generation after exclusive publication.
                    restored = restored.model_copy(
                        update={"mailbox_binding": generation}
                    )
            self._verify(restored, self.request)
            if self.tx.saved != restored:
                self.tx.checkpoint(restored)
            if self.job.pid:
                _load(self.manager, restored, self.request)
        except (LaunchdServiceError, OSError, RuntimeError, ValueError) as exc:
            msg = "Could not verify recovery of the Mailbox receiver."
            raise RuntimeError(msg) from exc


def apply_mailbox(
    tx: SetupTransaction, record: Installation, snapshot: str, *, upgrade: bool
) -> Callable[[], None]:
    manager = _manager()
    request = None if record.mailbox_removal else _request(record)
    job = _observe(manager, request)
    if snapshot != inspect_mailbox(record, upgrade=upgrade)[1]:
        raise ValueError
    if upgrade:
        if not request:
            raise ValueError
        return _Refresh(tx, manager, record, request, job).apply()
    if record.mailbox_removal and record.mailbox_binding:
        _ = remaining_launch_agent_artifacts(
            service_paths(Path(record.canonical_home)),
            record.mailbox_binding,
            record.mailbox_removal,
            retire=True,
        )
    elif request:
        _unload(manager, record, request, job)
        if _observe(manager, request).loaded or _request(record) != request:
            raise ValueError

        def checkpoint(proofs: tuple[str, ...]) -> None:
            tx.checkpoint(record.model_copy(update={"mailbox_removal": proofs}))
            if _observe(manager, None).loaded:
                raise ValueError

        _ = remove_launch_agent_artifacts(
            request,
            deactivate=False,
            expected_generation=record.mailbox_binding,
            before_retirement=checkpoint if record.removing else None,
        )
    if _request(record) or _observe(manager, None).loaded:
        raise ValueError
    tx.checkpoint(
        record.model_copy(
            update={
                "service_receipt": None,
                "mailbox_binding": None,
                "mailbox_removal": (),
            }
        )
    )
    return lambda: None
