import errno
import os
import sys
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import cast
from unittest.mock import Mock

import pytest

from health_bridge import (
    cli_installation,
    cli_launchd,
    cli_lifecycle,
    cli_mailbox_maintenance,
    cli_service,
    cli_service_maintenance,
    cli_setup_lock,
    cli_setup_systemd,
    cli_upgrade,
)
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    inspect_installation,
)
from health_bridge.cli_maintenance import maintain
from health_bridge.cli_service import Job
from health_bridge.cli_service_maintenance import ServicePlan, inspect_service
from health_bridge.cli_setup_launchd import LaunchAgent
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_setup_systemd import Systemd
from health_bridge.launchd import (
    LaunchdServiceRequest,
    artifacts,
    load_owned_launch_agent_request,
    remove_launch_agent_artifacts,
    write_launch_agent_artifacts,
)
from health_bridge.launchd.adapters import LaunchctlResult
from health_bridge.launchd.artifacts import artifact_generation
from health_bridge.launchd.models import service_paths
from health_bridge.launchd.private_artifacts import (
    CreatedArtifact,
    PrivateDirectory,
    move_exact,
)
from health_bridge.private_files import ensure_private_directory
from tests.cli import test_cli_installation_state as state
from tests.cli.service_support import FakeJob, fixture, owned
from tests.cli.test_setup_systemd import mock_manager, properties
from tests.launchd.support import service_request


def _record() -> Installation:
    record = inspect_installation(allow_upgrade=True).installation
    assert record
    return record


def _plan(*, upgrade: bool = False) -> ServicePlan:
    plan = inspect_service(_record(), upgrade=upgrade)
    assert plan
    return plan


@pytest.fixture
def service(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> FakeJob:
    return owned(tmp_path, monkeypatch)


def test_remove_requires_unchanged_service_and_manager(service: FakeJob) -> None:
    plan = _plan()
    assert plan.state == "change"
    assert plan.label == str(service.path)
    assert not service.actions
    record = _record()
    service.job = Job(loaded=True, scheduled=True, pid=41)
    with setup_transaction(Path(record.db_identity.path), maintenance=True) as tx:
        with pytest.raises(ValueError, match=r"^$"):
            _ = plan.apply(tx)
        assert not service.actions
        _ = _plan().apply(tx)
    assert service.actions == ["disable", "stop"]
    assert not service.path.exists()
    assert _record().service_receipt is None
    assert _record().db_identity == record.db_identity
    assert _record().route_receipt == record.route_receipt
    assert inspect_service(_record(), upgrade=False) is None


@pytest.mark.parametrize(
    "change", ["edit", "replace", "permission", "pending", "still-scheduled"]
)
def test_cannot_remove_foreign_or_scheduled_service(
    service: FakeJob, change: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = service.path
    if change == "edit":
        _ = path.write_bytes(b"foreign")
    elif change == "replace":
        _ = path.rename(path.with_suffix(".old"))
        _ = path.write_bytes(service.content())
        path.chmod(0o600)
    elif change == "permission":
        path.chmod(0o644)
    elif change == "pending":
        service.job = replace(service.job, pending=True)
    else:
        service.job = replace(service.job, scheduled=True)
        monkeypatch.setattr(service, "schedule", Mock())
    before = path.read_bytes()
    with (
        setup_transaction(Path(_record().db_identity.path), maintenance=True) as tx,
        pytest.raises(ValueError, match=r"^$"),
    ):
        _ = _plan().apply(tx)
    assert path.read_bytes() == before
    assert not service.actions
    assert _record().service_receipt


def test_retry_after_stop_failure(
    service: FakeJob, monkeypatch: pytest.MonkeyPatch
) -> None:
    service.job = Job(loaded=True, scheduled=True, pid=41)
    db = Path(_record().db_identity.path)
    with setup_transaction(db, maintenance=True) as tx, monkeypatch.context() as patch:
        patch.setattr(service, "run", Mock(side_effect=OSError))
        with pytest.raises(OSError, match=r"^$"):
            _ = _plan().apply(tx)
    assert service.path.exists()
    assert _record().service_receipt
    with setup_transaction(db, maintenance=True) as tx:
        _ = _plan().apply(tx)
    assert service.actions == ["disable", "stop"]
    assert not service.path.exists()


def test_missing_file_without_registration_retires_receipt(service: FakeJob) -> None:
    service.path.unlink()
    with setup_transaction(Path(_record().db_identity.path), maintenance=True) as tx:
        _ = _plan().apply(tx)
    assert not service.actions
    assert _record().service_receipt is None


def _stale(
    home: Path, patch: pytest.MonkeyPatch, *, stopped: bool
) -> tuple[Installation, FakeJob]:
    launcher = home / "old/bin/health-bridge"
    launcher.parent.mkdir(parents=True, mode=0o700)
    launcher.touch(mode=0o700)
    service = FakeJob(home / "owned.service")

    def manager(record: Installation) -> Mock:
        return Mock(
            path=service.path,
            content=Mock(return_value=record.executable.path.encode()),
            inspect=service.inspect,
            schedule=service.schedule,
            run=service.run,
            listening=service.listening,
        )

    patch.setattr(cli_lifecycle, "manager", manager)
    with patch.context() as active:
        active.setattr(
            cli_installation,
            "executable_identity",
            Mock(return_value=FileIdentity.capture(launcher)),
        )
        active.setattr(
            state, "executable_identity", cli_installation.executable_identity
        )
        initial = fixture(home, patch)
        assert initial.receiving
        changed = initial.model_copy(
            update={
                "receiving": initial.receiving.model_copy(update={"stopped": stopped}),
                "package_version": "0.9.0",
            }
        )
        with setup_transaction(Path(initial.db_identity.path)) as tx:
            tx.checkpoint(changed)
            saved = cli_service.install(tx, changed, manager(changed))
    if not stopped:
        service.job = Job(loaded=True, scheduled=True, pid=41)
    return saved, service


@pytest.mark.parametrize("stopped", [True, False])
def test_update_preserves_intent_and_restores_exact_bytes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, stopped: bool
) -> None:
    old, service = _stale(tmp_path, monkeypatch, stopped=stopped)
    before = service.path.read_bytes()
    plan = _plan(upgrade=True)
    assert plan.stopped == stopped
    assert plan.state == "change"
    assert not service.actions
    with setup_transaction(Path(old.db_identity.path), allow_upgrade=True) as tx:
        undo = plan.apply(tx)
        current = _record()
        assert current.executable == cli_installation.executable_identity()
        assert service.path.read_bytes() == current.executable.path.encode()
        assert current.receiving
        assert current.receiving.stopped == stopped
        assert bool(service.job.pid) != stopped
        assert _plan(upgrade=True).state == "unchanged"
        undo()
        restored = _record()
        assert restored.executable == old.executable
        assert restored.receiving
        assert restored.receiving.service_file == FileIdentity.capture(service.path)
        assert service.path.read_bytes() == before
        assert bool(service.job.pid) != stopped
    assert service.actions == (
        [] if stopped else ["disable", "stop", "enable", "start"] * 2
    )


def test_stale_service_launch_failure_recovers(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    old, service = _stale(tmp_path, monkeypatch, stopped=False)
    service.fail = 1
    with (
        setup_transaction(Path(old.db_identity.path), allow_upgrade=True) as tx,
        pytest.raises(ValueError, match=r"^$"),
    ):
        _ = _plan(upgrade=True).apply(tx)
    assert _record().executable == old.executable
    assert service.job.pid
    assert service.job.scheduled
    assert service.path.read_bytes() == old.executable.path.encode()


def test_undo_keeps_competing_service_edit(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    old, service = _stale(tmp_path, monkeypatch, stopped=True)
    with setup_transaction(Path(old.db_identity.path), allow_upgrade=True) as tx:
        undo = _plan(upgrade=True).apply(tx)
        _ = service.path.write_bytes(b"foreign")
        with pytest.raises(RuntimeError, match="recovery"):
            undo()
    assert service.path.read_bytes() == b"foreign"
    assert not service.actions


_UNLOADED = LaunchctlResult(113, "", "Could not find service")


@dataclass
class MailboxManager:
    state: LaunchctlResult = _UNLOADED
    actions: list[str] = field(default_factory=list)
    transient_after_stop: bool = False

    def register(self, request: LaunchdServiceRequest, *, running: bool = True) -> None:
        status = "state = running\n\tpid = 42" if running else "state = not running"
        self.state = LaunchctlResult(
            0,
            "\n".join(
                [
                    f"gui/{request.uid}/dev.healthbridge.companion = {{",
                    f"\tpath = {request.paths.manifest}",
                    f"\tprogram = {request.executable}",
                    "\targuments = {",
                    f"\t\t{request.executable}",
                    "\t\treceiver",
                    "\t\tstart",
                    "\t\t--service-config",
                    f"\t\t{request.paths.config}",
                    "\t}",
                    f"\t{status}",
                    "}",
                ]
            ),
            "",
        )

    def inspect(self) -> LaunchctlResult:
        if self.transient_after_stop and self.actions == ["stop"]:
            self.transient_after_stop = False
            return LaunchctlResult(1, "", "transient inspection failure")
        return self.state

    def bootout(self) -> LaunchctlResult:
        self.actions.append("stop")
        self.state = _UNLOADED
        return LaunchctlResult(0, "", "")

    def kickstart(self) -> LaunchctlResult:
        return LaunchctlResult(self.state.returncode, "", "")

    def bootstrap(self, path: Path) -> LaunchctlResult:
        self.actions.append("start")
        self.register(
            load_owned_launch_agent_request(service_paths(Path.home()).config)
        )
        assert path == service_paths(Path.home()).manifest
        return LaunchctlResult(0, "", "")


@pytest.fixture
def mailbox(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> tuple[LaunchdServiceRequest, MailboxManager]:
    request = service_request(tmp_path)
    monkeypatch.setenv("HOME", str(request.home))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    previous = FileIdentity.capture(request.executable)
    for module in (
        state,
        cli_installation,
        cli_mailbox_maintenance,
        cli_service_maintenance,
        cli_setup_lock,
    ):
        monkeypatch.setattr(module, "executable_identity", Mock(return_value=previous))
    record = state.save(request.home)
    request = replace(request, db_path=Path(record.db_identity.path))
    _ = write_launch_agent_artifacts(request, activate=False)
    with setup_transaction(request.db_path) as tx:
        tx.checkpoint(
            record.model_copy(
                update={
                    "transport": "icloud-mailbox",
                    "native_identity": "b" * 64,
                    "mailbox_binding": artifact_generation(request),
                    "route_receipt": None,
                }
            )
        )
    manager = MailboxManager()
    monkeypatch.setattr(cli_mailbox_maintenance, "_manager", Mock(return_value=manager))
    return request, manager


@pytest.mark.parametrize("foreign", ["plist", "registration"])
def test_mailbox_foreign_left_untouched(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager], foreign: str
) -> None:
    request, manager = mailbox
    if foreign == "plist":
        _ = request.paths.manifest.write_bytes(b"changed")
    else:
        manager.state = LaunchctlResult(0, "state = running\n", "")
    assert _plan().state == "conflict"
    assert _plan(upgrade=True).state == "conflict"
    assert request.paths.manifest.exists()


def test_mailbox_removal_preserves_store_and_helper(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
) -> None:
    request, _manager = mailbox
    helper = request.home / "Applications/ReceiverHelper.app"
    helper.mkdir(parents=True, mode=0o700)
    with setup_transaction(request.db_path, maintenance=True) as tx:
        _ = _plan().apply(tx)
    assert request.db_path.exists()
    assert helper.exists()
    assert request.mailbox_root.exists()
    assert not request.paths.manifest.exists()
    assert _record().service_receipt is None


def _install_new_wheel(
    request: LaunchdServiceRequest, monkeypatch: pytest.MonkeyPatch
) -> Path:
    launcher = request.home / "next/health-bridge"
    launcher.parent.mkdir(mode=0o700)
    launcher.touch(mode=0o700)
    for module in (
        cli_installation,
        cli_mailbox_maintenance,
        cli_service_maintenance,
        cli_setup_lock,
    ):
        monkeypatch.setattr(
            module,
            "executable_identity",
            Mock(return_value=FileIdentity.capture(launcher)),
        )
    monkeypatch.setattr(
        cli_upgrade, "stable_entry", Mock(return_value=FileIdentity.capture(launcher))
    )
    monkeypatch.setattr(cli_upgrade, "_helper_ready", Mock(return_value=True))
    monkeypatch.setattr(
        cli_mailbox_maintenance, "check_installation_listener", Mock(return_value=True)
    )
    return launcher


def test_mailbox_upgrade_does_not_load_stopped_receiver(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, _manager = mailbox
    launcher = _install_new_wheel(request, monkeypatch)
    planned = _plan(upgrade=True)
    assert planned.state == "change"
    assert planned.stopped
    with setup_transaction(request.db_path, allow_upgrade=True) as tx:
        undo = planned.apply(tx)
        assert (
            load_owned_launch_agent_request(request.paths.config).executable == launcher
        )
        assert _plan(upgrade=True).state == "unchanged"
        undo()
        assert load_owned_launch_agent_request(request.paths.config) == request
        assert artifact_generation(request) == _record().mailbox_binding
    assert not _manager.actions


def test_uninstall_refuses_rescheduled_after_stop(
    service: FakeJob, monkeypatch: pytest.MonkeyPatch
) -> None:
    service.job = Job(loaded=True, scheduled=True, pid=41)

    def observe() -> Job:
        return (
            service.job if service.path.exists() else Job(loaded=False, scheduled=True)
        )

    monkeypatch.setattr(service, "inspect", observe)
    record = _record()
    with (
        setup_transaction(Path(record.db_identity.path), maintenance=True) as tx,
        pytest.raises(ValueError, match=r"^$"),
    ):
        _ = _plan().apply(tx)
    assert _record().service_receipt == record.service_receipt
    assert _plan().state == "conflict"


def test_update_accepts_only_exact_previous_launchagent_template(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    previous = fixture(tmp_path, monkeypatch)
    db = Path(previous.db_identity.path)
    monkeypatch.setattr(cli_lifecycle, "manager", LaunchAgent)
    monkeypatch.setattr(
        LaunchAgent, "inspect", Mock(return_value=Job(loaded=False, scheduled=False))
    )
    previous = previous.model_copy(update={"package_version": ""})
    old = LaunchAgent(previous, legacy_template=True)
    with setup_transaction(db) as tx:
        tx.checkpoint(previous)
        _ = cli_service.install(tx, previous, old)
    assert b"Disabled" not in old.path.read_bytes()
    with setup_transaction(db, allow_upgrade=True) as tx:
        planned = _plan(upgrade=True)
        assert planned.state == "change"
        undo = planned.apply(tx)
        assert b"Disabled" in old.path.read_bytes()
        assert _plan(upgrade=True).state == "unchanged"
        undo()
        assert old.path.read_bytes() == old.content()
    _ = old.path.write_bytes(old.content() + b" ")
    assert _plan(upgrade=True).state == "conflict"


def _record_unit(service: Systemd) -> None:
    initial = service.record
    ensure_private_directory(service.path.parent)
    service.path.touch(mode=0o600)
    _ = service.path.write_bytes(service.content())
    assert initial.receiving
    settings = initial.receiving.model_copy(
        update={"service_file": FileIdentity.capture(service.path)}
    )
    with setup_transaction(Path(initial.db_identity.path)) as tx:
        tx.checkpoint(
            initial.model_copy(update={"receiving": settings, "route_receipt": None})
        )


def test_unrecorded_systemd_schedule_blocks_removal(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    initial = fixture(tmp_path, monkeypatch)
    service = Systemd(initial)
    monkeypatch.setattr(cli_lifecycle, "manager", Systemd)
    monkeypatch.setattr("health_bridge.cli_setup_systemd.account", lambda: "synthetic")
    fields = properties(service)
    fields["UnitFileState"] = "enabled"
    mock_manager(monkeypatch, fields)
    _record_unit(service)
    assert _plan().state == "conflict"
    assert _plan(upgrade=True).state == "conflict"
    fields["UnitFileState"] = "disabled"
    assert _plan().state == "change"
    assert _plan(upgrade=True).state == "unchanged"


@pytest.mark.parametrize("published", [True, False])
def test_checkpoint_failure_never_enables_a_stopped_service(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, published: bool
) -> None:
    old, service = _stale(tmp_path, monkeypatch, stopped=True)
    db = Path(old.db_identity.path)
    with setup_transaction(db, allow_upgrade=True) as tx:
        checkpoint = tx.checkpoint
        fsync = os.fsync
        failed = False

        def interrupted(record: Installation) -> None:
            if record.executable != old.executable:
                raise OSError
            checkpoint(record)

        def directory_sync(fd: int) -> None:
            nonlocal failed
            if fd == tx.folder_fd and not failed:
                failed = True
                raise OSError
            fsync(fd)

        if published:
            monkeypatch.setattr(os, "fsync", directory_sync)
        else:
            monkeypatch.setattr(tx, "checkpoint", interrupted)
        with pytest.raises(OSError, match=r"^$"):
            _ = _plan(upgrade=True).apply(tx)
    restored = _record()
    assert restored.executable == old.executable
    assert restored.receiving
    assert restored.receiving.stopped
    assert restored.receiving.service_file == FileIdentity.capture(service.path)
    assert service.path.read_bytes() == old.executable.path.encode()
    assert service.job == Job(loaded=False, scheduled=False)
    assert not service.actions
    assert _plan(upgrade=True).state == "change"


@pytest.mark.parametrize("other_container", [True, False])
def test_manual_generation_refused_even_with_same_launcher_and_database(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager], *, other_container: bool
) -> None:
    request, manager = mailbox
    before = _record()
    _ = remove_launch_agent_artifacts(request, deactivate=False)
    if other_container:
        container = "iCloud.dev.example.Other"
        root = (
            request.home
            / "Library/Mobile Documents/iCloud~dev~example~Other"
            / "Documents/HealthBridgeMailbox/v1"
        )
        root.mkdir(parents=True, mode=0o700)
        for ancestor in (root.parent, root.parents[1], root.parents[2]):
            ancestor.chmod(0o700)
        request = replace(
            request, mailbox_root=root, icloud_container_identifier=container
        )
    _ = write_launch_agent_artifacts(request, activate=False)
    manager.register(request)
    generation = artifact_generation(request)
    assert generation != before.mailbox_binding
    assert maintain("uninstall", apply=True).state == "conflict"
    assert _plan(upgrade=True).state == "conflict"
    assert not manager.actions
    assert _record() == before
    assert artifact_generation(request) == generation


def test_pre_binding_receipt_never_authorizes_manual_agent(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
) -> None:
    request, manager = mailbox
    with setup_transaction(request.db_path) as tx:
        tx.checkpoint(_record().model_copy(update={"mailbox_binding": None}))
    manager.register(request)
    assert maintain("uninstall", apply=True).state == "conflict"
    assert not manager.actions


def test_registered_idle_mailbox_is_not_started_by_update(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, manager = mailbox
    manager.register(request, running=False)
    old = _record()
    _ = _install_new_wheel(request, monkeypatch)
    assert maintain("update", apply=True).state == "unavailable"
    assert not manager.actions
    assert "state = not running" in manager.state.stdout
    assert _record() == old
    assert artifact_generation(request) == old.mailbox_binding


def test_running_mailbox_recovers_after_post_bootout_inspection_failure(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, manager = mailbox
    manager.register(request)
    manager.transient_after_stop = True
    old = _record()
    _ = _install_new_wheel(request, monkeypatch)
    assert maintain("update", apply=True).state == "partial"
    assert manager.actions == ["stop", "start"]
    assert "state = running" in manager.state.stdout
    assert _record() == old
    assert artifact_generation(request) == old.mailbox_binding


def test_guided_mailbox_documented_upgrade_preserves_generation_until_update(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, manager = mailbox
    manager.register(request)
    old = _record()
    monkeypatch.setattr(cli_launchd, "_require_macos", Mock())
    monkeypatch.setattr(cli_launchd, "_helper_service_result", Mock(return_value=None))
    monkeypatch.setattr(cli_launchd, "_launchctl", Mock(return_value=manager))
    probe = Mock(probe=Mock(return_value=Mock(value="ok")))
    monkeypatch.setattr(cli_launchd, "LocalHealthProbe", Mock(return_value=probe))
    monkeypatch.setattr(cli_upgrade, "stable_entry", Mock(return_value=old.executable))
    monkeypatch.setattr(cli_upgrade, "_helper_ready", Mock(return_value=True))
    # The old CLI may have only service status, without top-level update.
    cli_launchd.service_status(json_output=True)

    # Unregister only. Keep the A service files across the verified wheel and
    # helper change. No call to service uninstall, service install or upgrade.
    assert manager.bootout().returncode == 0
    current = _install_new_wheel(request, monkeypatch)
    request.executable.unlink()
    assert artifact_generation(request) == old.mailbox_binding
    preview = maintain("update")
    assert preview.state == "preview"
    assert maintain("update", apply=True, snapshot=preview.snapshot).state == "updated"
    assert manager.actions == ["stop"]
    updated = load_owned_launch_agent_request(request.paths.config)
    assert updated == replace(request, executable=current)
    assert _record().mailbox_binding == artifact_generation(updated)
    assert maintain("update").state == "up_to_date"

    # Explicit restart is the sole action that launches the replacement.
    cli_launchd.restart_service(json_output=True)
    cli_launchd.service_status(json_output=True)
    assert manager.actions == ["stop", "start"]
    assert "state = running" in manager.state.stdout
    assert f"program = {current}" in manager.state.stdout
    assert maintain("update").state == "up_to_date"


def _fail_retire_open(
    patch: pytest.MonkeyPatch, target: Path, at_failure: Callable[[], None]
) -> None:
    real_open = os.open
    fired = False

    def fail_once(
        name: str | Path,
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        nonlocal fired
        if (
            not fired
            and name == target.name
            and flags & os.O_ACCMODE == os.O_RDWR
            and dir_fd is not None
            and os.path.samestat(os.fstat(dir_fd), target.parent.stat())
        ):
            fired = True
            at_failure()
            raise OSError(errno.EIO, "synthetic retirement failure")
        return real_open(name, flags, mode, dir_fd=dir_fd)

    patch.setattr(os, "open", fail_once)


@pytest.mark.parametrize(
    "published", [1, 2, 3], ids=["ownership-open", "plist-open", "config-read"]
)
@pytest.mark.parametrize("running", [True, False])
@pytest.mark.parametrize("retry", ["update", "uninstall"])
def test_mailbox_pre_yield_read_failure_rebinds_only_restored_files(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
    *,
    running: bool,
    retry: str,
    published: int,
) -> None:
    request, manager = mailbox
    if running:
        manager.register(request)
    old = _record()
    files = (request.paths.config, request.paths.ownership, request.paths.manifest)
    originals = {path: (path.stat(), path.read_bytes()) for path in files}
    read = os.read
    injected = False

    def at_failure() -> None:
        nonlocal injected
        for index, path in enumerate(files):
            assert os.path.samestat(path.stat(), originals[path][0]) == (
                index >= published
            )
        injected = True

    def fail_new_config(fd: int, count: int) -> bytes:
        if (
            not injected
            and request.paths.config.exists()
            and os.path.samestat(os.fstat(fd), request.paths.config.stat())
            and all(
                not os.path.samestat(path.stat(), info)
                for path, (info, _) in originals.items()
            )
        ):
            at_failure()
            raise OSError(errno.EIO, "synthetic read failure")
        return read(fd, count)

    with monkeypatch.context() as replacement:
        current = _install_new_wheel(request, replacement)
        with replacement.context() as fault:
            if published == len(files):
                fault.setattr(os, "read", fail_new_config)
            else:
                _fail_retire_open(fault, files[published], at_failure)
            assert maintain("update", apply=True).state == "partial"
        assert injected
        for index, path in enumerate(files):
            info, data = originals[path]
            assert path.read_bytes() == data
            assert os.path.samestat(path.stat(), info) == (index >= published)
            assert not list(path.parent.glob(f".{path.name}.*.backup"))
            assert not list(path.parent.glob(f".{path.name}.*.staged"))
        generation = artifact_generation(request)
        assert generation != old.mailbox_binding
        assert _record() == old.model_copy(update={"mailbox_binding": generation})
        assert manager.actions == (["stop", "start"] if running else [])
        assert ("state = running" in manager.state.stdout) is running
        assert maintain("update").state == "preview"
        if retry == "update":
            assert maintain("update", apply=True).state == "updated"
            assert _record().executable.path == str(current)
            assert manager.actions == (["stop", "start"] * 2 if running else [])
            return

    # The original installed CLI must also be able to remove the restored job.
    assert maintain("uninstall", apply=True).state == "removed"
    assert manager.actions == (["stop", "start", "stop"] if running else [])
    assert not any(path.exists() for path in files)


@pytest.mark.parametrize("change", ["missing", "modified", "identical-replacement"])
def test_partial_rollback_refuses_drift_in_untouched_plist(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
    change: str,
) -> None:
    request, manager = mailbox
    manager.register(request)
    original = _record()
    manifest = request.paths.manifest
    _ = _install_new_wheel(request, monkeypatch)

    def change_plist() -> None:
        if change == "missing":
            manifest.unlink()
        elif change == "modified":
            _ = manifest.write_bytes(b"changed")
        else:
            foreign = manifest.with_suffix(".foreign")
            _ = foreign.write_bytes(manifest.read_bytes())
            foreign.chmod(0o600)
            _ = foreign.replace(manifest)

    swap = Mock(side_effect=change_plist)
    _fail_retire_open(monkeypatch, request.paths.ownership, swap)
    assert maintain("update", apply=True).state == "partial"
    swap.assert_called_once()
    assert _record() == original
    assert manager.actions == ["stop"]
    assert maintain("update").state == "unavailable"


def test_mailbox_rollback_rejects_identical_unverified_publication(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, manager = mailbox
    manager.register(request)
    original = _record()
    config = request.paths.config
    before = config.read_bytes()
    _ = _install_new_wheel(request, monkeypatch)
    foreign = config.with_suffix(".foreign")
    _ = foreign.write_bytes(before)
    foreign.chmod(0o600)
    identity = foreign.stat()

    def swap(
        directory: PrivateDirectory, source: CreatedArtifact, name: str
    ) -> CreatedArtifact:
        result = move_exact(directory, source, name)
        if name == config.name and source.name.endswith(".backup"):
            _ = foreign.replace(config)
        return result

    monkeypatch.setattr(artifacts, "move_exact", swap)
    monkeypatch.setattr(artifacts, "artifact_generation", Mock(side_effect=OSError))
    assert maintain("update", apply=True).state == "partial"
    assert os.path.samestat(identity, config.stat())
    assert config.read_bytes() == before
    assert _record() == original
    assert manager.actions == ["stop"]
    assert maintain("update").state == "unavailable"


@pytest.mark.parametrize("foreign", [False, True])
def test_replacement_rechecks_pending_direct_service(
    service: FakeJob, monkeypatch: pytest.MonkeyPatch, *, foreign: bool
) -> None:
    record = _record()
    db = Path(record.db_identity.path)
    with setup_transaction(db) as tx:
        tx.checkpoint(record.model_copy(update={"route_receipt": None}))
    service.job = Job(loaded=True, scheduled=True, pid=42)
    with monkeypatch.context() as failure:
        failure.setattr(service, "run", Mock(side_effect=OSError))
        assert maintain("uninstall", apply=True).state == "partial"
    assert service.actions == ["disable"]
    pending = _record()
    assert pending.removing
    # Retain the service receipt but model an unavailable old launcher.
    old = pending.executable.model_copy(
        update={"path": str(db.parent / "gone/health-bridge")}
    )
    manifest = cli_installation.config_directory() / cli_installation.RECORD
    _ = manifest.write_text(
        pending.model_copy(update={"executable": old}).model_dump_json()
    )
    if foreign:
        replacement = service.path.with_suffix(".replacement")
        _ = replacement.write_bytes(service.path.read_bytes())
        replacement.chmod(0o600)
        _ = replacement.replace(service.path)
        assert maintain("uninstall", apply=True).state == "conflict"
        assert service.actions == ["disable"]
        assert service.path.exists()
        assert _record().removing
    else:
        assert maintain("uninstall", apply=True).state == "removed"
        assert service.actions == ["disable", "stop"]
        assert not service.path.exists()
        assert _record().retained


@pytest.mark.parametrize("name", ["ownership", "config", "stdout_log", "stderr_log"])
def test_retry_interrupted_mailbox_removal(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
    name: str,
) -> None:
    request, manager = mailbox
    manager.register(request)
    target = cast("Path", getattr(request.paths, name))

    def failed() -> None:
        assert not request.paths.manifest.exists()
        assert target.exists()

    _fail_retire_open(monkeypatch, target, failed)
    assert maintain("uninstall", apply=True).state == "partial"
    assert _record().removing
    assert not request.paths.manifest.exists()
    assert target.exists()
    assert manager.actions == ["stop"]
    preview = maintain("uninstall")
    assert preview.state == "preview"
    assert target.exists()
    assert (
        maintain("uninstall", apply=True, snapshot=preview.snapshot).state == "removed"
    )
    assert not artifacts.active_launch_agent_artifacts_exist(request.paths)
    assert _record().retained
    assert manager.actions == ["stop"]
    assert request.db_path.exists()


@pytest.mark.parametrize("name", ["manifest", "ownership", "config", "stdout_log"])
def test_partial_mailbox_removal_refuses_replacement(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
    name: str,
) -> None:
    request, manager = mailbox
    paths = request.paths
    target = cast("Path", getattr(paths, name))
    original = target.read_bytes()
    _fail_retire_open(monkeypatch, paths.ownership, lambda: None)
    assert maintain("uninstall", apply=True).state == "partial"
    replacement = target.with_suffix(".foreign")
    replacement.touch(mode=0o600)
    _ = replacement.write_bytes(original)
    _ = replacement.replace(target)
    before = (target.stat().st_ino, paths.ownership.read_bytes())
    assert maintain("uninstall", apply=True).state == "conflict"
    assert before == (target.stat().st_ino, paths.ownership.read_bytes())
    assert target.read_bytes() == original
    assert not manager.actions


@pytest.mark.parametrize("kind", [Systemd, LaunchAgent])
@pytest.mark.parametrize(
    ("old", "new"), [("python3.11", "python3.12"), ("python3.12", "python3.13")]
)
def test_upgrade_uses_previous_python_for_owned_service(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    kind: type[Systemd] | type[LaunchAgent],
    old: str,
    new: str,
) -> None:
    monkeypatch.setattr(cli_lifecycle, "manager", kind)
    monkeypatch.setattr(
        kind, "inspect", Mock(return_value=Job(loaded=False, scheduled=False))
    )
    monkeypatch.setattr(Systemd, "reload", Mock())
    monkeypatch.setattr(
        cli_service, "installed_command", Mock(return_value="health-bridge")
    )
    launcher = tmp_path / "old" / "bin" / "health-bridge"
    launcher.parent.mkdir(parents=True, mode=0o700)
    launcher.touch(mode=0o700)
    with monkeypatch.context() as previous:
        for module in (state, cli_installation):
            previous.setattr(
                module,
                "executable_identity",
                Mock(return_value=FileIdentity.capture(launcher)),
            )
        previous.setattr(sys, "executable", str(launcher.with_name(old)))
        initial = fixture(tmp_path, monkeypatch)
        service = kind(initial)
        db = Path(initial.db_identity.path)
        with setup_transaction(db) as tx:
            _ = cli_service.install(tx, initial, service)
        original = service.path.read_bytes()
    replacement = tmp_path / "new" / "bin" / "health-bridge"
    replacement.parent.mkdir(parents=True, mode=0o700)
    replacement.touch(mode=0o700)
    for module in (cli_installation, cli_service_maintenance, cli_setup_lock):
        monkeypatch.setattr(
            module,
            "executable_identity",
            Mock(return_value=FileIdentity.capture(replacement)),
        )
    monkeypatch.setattr(sys, "executable", str(replacement.with_name(new)))
    assert str(launcher.with_name(old)).encode() in original
    plan = _plan(upgrade=True)
    assert plan.state == "change"
    with setup_transaction(db, allow_upgrade=True) as tx:
        undo = plan.apply(tx)
        assert str(replacement.with_name(new)).encode() in service.path.read_bytes()
        assert _plan(upgrade=True).state == "unchanged"
        undo()
        assert service.path.read_bytes() == original
    _ = service.path.write_bytes(original.replace(old.encode(), b"python-malicious"))
    assert _plan(upgrade=True).state == "conflict"


@pytest.mark.parametrize(
    "residual",
    [
        "failed",
        "inactive",
        "active",
        "busy",
        "wrong-id",
        "drop-in",
        "other-pid",
        "wrong-user",
        "missing-pid",
        "still-failed",
        "reset-failure",
    ],
)
def test_systemd_removal_clears_only_failed_missing_unit(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, residual: str
) -> None:
    initial = fixture(tmp_path, monkeypatch)
    service = Systemd(initial)
    monkeypatch.setattr(cli_lifecycle, "manager", Systemd)
    monkeypatch.setattr(cli_setup_systemd, "account", lambda: "synthetic")
    fields = properties(service)
    fields.update(ActiveState="failed", SubState="failed")
    mutations: list[str] = []

    def command(*args: str) -> str:
        if args[0] == "show":
            assert args[-1] == service.path.name
            return "\n".join(f"{k}={v}" for k, v in fields.items())
        assert not service.path.exists()
        mutations.append(args[0])
        if args == ("daemon-reload",):
            fields.update(
                LoadState="not-found", FragmentPath="", ExecStart="", UnitFileState=""
            )
            fields.update(
                {
                    "active": {"ActiveState": "active"},
                    "inactive": {"ActiveState": "inactive"},
                    "busy": {"Job": "42"},
                    "wrong-id": {"Id": "unrelated.service"},
                    "drop-in": {"DropInPaths": "external.conf"},
                    "other-pid": {"MainPID": "99"},
                    "wrong-user": {"User": "other"},
                }.get(residual, {})
            )
            if residual == "missing-pid":
                del fields["MainPID"]
        else:
            assert args == ("reset-failed", service.path.name)
            if residual == "reset-failure" and mutations.count("reset-failed") == 1:
                raise ValueError
            if residual != "still-failed":
                fields.update(ActiveState="inactive", SubState="dead")
        return ""

    monkeypatch.setattr(cli_setup_systemd, "_systemctl", command)
    _record_unit(service)
    assert maintain("uninstall").state == "preview"
    assert not mutations
    result = maintain("uninstall", apply=True)
    if residual == "reset-failure":
        assert result.state == "partial"
        assert mutations == ["daemon-reload", "reset-failed"]
        assert maintain("uninstall").state == "preview"
        assert mutations == ["daemon-reload", "reset-failed"]
        result = maintain("uninstall", apply=True)
    if residual in {"failed", "reset-failure", "inactive"}:
        assert result.state == "removed"
        assert _record().service_receipt is None
        assert mutations[-1] == (
            "daemon-reload" if residual == "inactive" else "reset-failed"
        )
    else:
        assert result.state == "partial"
        assert mutations == (
            ["daemon-reload", "reset-failed"]
            if residual == "still-failed"
            else ["daemon-reload"]
        )
        assert _record().removing


def test_mailbox_refuses_removal_without_durable_proofs(
    mailbox: tuple[LaunchdServiceRequest, MailboxManager],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    request, manager = mailbox
    previous = artifact_generation(request)
    checkpoint = cli_setup_lock.SetupTransaction.checkpoint

    def fail(tx: cli_setup_lock.SetupTransaction, record: Installation) -> None:
        if record.mailbox_removal:
            raise OSError(errno.EIO, "synthetic checkpoint error")
        checkpoint(tx, record)

    with monkeypatch.context() as fault:
        fault.setattr(cli_setup_lock.SetupTransaction, "checkpoint", fail)
        assert maintain("uninstall", apply=True).state == "partial"
    assert _record().removing
    assert artifact_generation(request) == previous
    assert not manager.actions
    assert maintain("uninstall", apply=True).state == "removed"
