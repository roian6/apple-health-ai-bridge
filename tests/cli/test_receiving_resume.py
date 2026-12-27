import multiprocessing
import os
import subprocess
import sys
import time
from pathlib import Path
from threading import Thread
from typing import cast
from unittest.mock import Mock

import pytest

from health_bridge import cli_lifecycle, cli_service
from health_bridge import cli_setup_runtime as runtime
from health_bridge.cli_installation import (
    PENDING,
    RECORD,
    Installation,
    State,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_service import Job
from health_bridge.cli_setup_network import (
    Interface,
    RouteChecks,
    check_installation_listener,
    check_local_receiver,
)
from health_bridge.cli_tailscale import discover
from health_bridge.cli_ui_protocol import PlanInput, PrepareInput
from health_bridge.receiver.doctor import Report, read_report
from health_bridge.receiver.server import (
    ReceiverHTTPServer,
    build_receiver_server,
    server_port,
)
from health_bridge.storage import initialize_database
from tests.cli.service_support import URL, FakeJob, local
from tests.cli.test_private_route_setup import LAN
from tests.cli.test_setup_preflight import HOST, LISTENER, Fake, rpc
from tests.receiver.test_legacy_http_contract import running_receiver

PROXY = PlanInput(route="https", value=URL)
RESUME = PlanInput(route="resume")


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    local(tmp_path, monkeypatch)
    monkeypatch.setattr(runtime, "_support", Mock(return_value=(True, "", "")))
    return tmp_path


def confirm(selection: PlanInput, *, background: bool = False) -> PrepareInput:
    view = runtime.receiving(selection)
    assert view.state in {"plan", "resume"}, view
    return PrepareInput(
        route=selection.route,
        value=selection.value,
        background=background,
        confirmed=True,
        serve_confirmed=bool(view.serve)
        and (background or selection.route == "resume"),
        grant_confirmed=True,
        snapshot=view.snapshot,
    )


def ready(patch: pytest.MonkeyPatch) -> None:
    patch.setattr(runtime, "check_installation_listener", Mock(return_value=True))
    patch.setattr(
        "health_bridge.cli_routes.check_installation_listener", Mock(return_value=True)
    )
    patch.setattr(
        runtime, "read_report", Mock(return_value=Report(service="recent_heartbeat"))
    )
    patch.setattr(
        runtime,
        "probe_route",
        Mock(
            return_value=RouteChecks(
                local_health=True, route_health=True, capabilities=True
            )
        ),
    )


@pytest.mark.parametrize(
    "url",
    [
        "invalid",
        "https://receiver.internal/v1/batches#fragment",
        "https://receiver.internal/health",
        "https://receiver.internal/v1/batches?secret=x",
    ],
)
def test_correct_one_field(home: Path, url: str) -> None:
    code, payload = rpc("receiving_plan", route="https", value=url)
    assert code == 0
    assert b'"state":"invalid"' in payload
    assert b"password" not in payload
    assert runtime.receiving(PROXY).state == "plan"
    assert not list(home.iterdir())


def test_confirm_exact_route_and_installation(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    request = confirm(PROXY)
    for update in (
        {"confirmed": False},
        {"snapshot": "0" * 64},
        {"value": URL.replace("team", "other")},
    ):
        assert runtime.receiving(request.model_copy(update=update)).state == "declined"
    monkeypatch.setattr(cli_service, "free_port", Mock(return_value=False))
    assert runtime.receiving(request).state == "conflict"
    assert not list(home.iterdir())


def test_foreign_file_wins_after_plan(home: Path) -> None:
    request = confirm(PROXY)
    db = inspect_installation().db
    initialize_database(db)
    before = db.stat().st_ctime_ns
    assert runtime.receiving(request).state == "conflict"
    assert inspect_installation().state == State.UNOWNED
    assert db.stat().st_ctime_ns == before
    assert not (home / ".config").exists()


def test_manual_then_resume_and_repeat(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    first = runtime.receiving(confirm(PROXY))
    assert first.state == "manual"
    assert "receiver start" in first.command
    snapshot = inspect_installation()
    assert snapshot.state == State.INTERRUPTED
    assert snapshot.installation
    identity = snapshot.installation.db_identity
    ready(monkeypatch)
    result = runtime.receiving(confirm(RESUME))
    assert result.state == "ready"
    assert result.health == "https://receiver.internal/team/health"
    assert result.command.endswith(" doctor")
    assert "create-pairing" not in result.command
    record = config_directory() / RECORD
    before = record.stat().st_mtime_ns
    assert runtime.receiving(confirm(RESUME)).state == "ready"
    assert record.stat().st_mtime_ns == before
    saved = inspect_installation().installation
    assert saved
    assert saved.db_identity == identity
    assert saved.phase == "saved"
    assert not list(home.rglob("*.html"))


def test_background_resume_and_preserve_stop(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    service = FakeJob(home / "managed")
    monkeypatch.setattr(cli_lifecycle, "manager", Mock(return_value=service))
    ready(monkeypatch)
    service.fail = 1
    assert runtime.receiving(confirm(PROXY, background=True)).state == "paused"
    assert inspect_installation().state == State.INTERRUPTED
    assert runtime.receiving(confirm(RESUME, background=True)).state == "ready"
    actions = service.actions.copy()
    assert runtime.receiving(confirm(RESUME, background=True)).state == "ready"
    assert service.actions == actions
    assert cli_lifecycle.control("stop").ok
    assert runtime.receiving(RESUME).state == "stopped"
    assert service.actions[-1] == "stop"


def test_unavailable_manager_never_installs(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(
        runtime, "_support", Mock(return_value=(False, "", "Manual only"))
    )
    assert runtime.receiving(confirm(PROXY, background=True)).state == "declined"
    assert not list(home.iterdir())


def test_network_change_before_commit(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    device = Interface("en0", LAN)
    monkeypatch.setattr(runtime, "lan_interfaces", Mock(return_value=(device,)))
    request = confirm(PlanInput(route="lan", value=device.address))
    monkeypatch.setattr(runtime, "lan_interfaces", Mock(return_value=()))
    assert runtime.receiving(request).state != "ready"
    assert not list(home.iterdir())


@pytest.mark.parametrize("borrowed", [True, False])
def test_scoped_serve_activation_and_reuse(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, borrowed: bool
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    local(fake.home, monkeypatch)
    if borrowed:
        fake.set("serve", LISTENER)
    selection = PlanInput(route="tailscale", value=discover(8765).snapshot)
    request = confirm(selection)
    if not borrowed:
        assert (
            runtime.receiving(
                request.model_copy(update={"serve_confirmed": True})
            ).state
            == "declined"
        )
        assert not fake.writes()
        assert runtime.receiving(request).state == "manual"
        assert not fake.writes()
        request = confirm(RESUME)
    assert (
        runtime.receiving(request.model_copy(update={"grant_confirmed": False})).state
        == "declined"
    )
    assert not fake.writes()
    if borrowed:
        assert not list(fake.home.iterdir())
        assert runtime.receiving(request).state == "manual"
    assert not fake.writes()
    ready(monkeypatch)
    monkeypatch.setattr(runtime, "check_installation_listener", Mock(return_value=True))
    assert runtime.receiving(confirm(RESUME)).state == "ready"
    saved = inspect_installation().installation
    assert saved
    assert bool(saved.route_receipt) != borrowed
    assert len(fake.writes()) == int(not borrowed)
    assert runtime.receiving(confirm(RESUME)).state == "ready"
    assert len(fake.writes()) == int(not borrowed)


def test_no_serve_until_local_health_is_verified(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    local(fake.home, monkeypatch)
    selection = PlanInput(route="tailscale", value=discover(8765).snapshot)
    assert runtime.receiving(confirm(selection)).state == "manual"
    ready(monkeypatch)
    monkeypatch.setattr(
        runtime, "check_installation_listener", Mock(return_value=False)
    )
    assert runtime.receiving(confirm(RESUME)).state == "paused"
    assert not fake.writes()
    assert inspect_installation().state == State.INTERRUPTED


def test_background_keeps_service_proof_after_serve(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    local(fake.home, monkeypatch)
    service = FakeJob(fake.home / "managed")
    monkeypatch.setattr(cli_lifecycle, "manager", Mock(return_value=service))
    monkeypatch.setattr(runtime, "_support", Mock(return_value=(True, "", "")))
    monkeypatch.setattr(runtime, "check_installation_listener", Mock(return_value=True))
    ready(monkeypatch)
    selection = PlanInput(route="tailscale", value=discover(8765).snapshot)
    assert runtime.receiving(confirm(selection, background=True)).state == "ready"
    saved = inspect_installation().installation
    assert saved
    assert saved.route_receipt
    assert saved.receiving
    assert saved.receiving.service_file
    assert cli_lifecycle.control("stop").ok
    assert len(fake.writes()) == 1


def _manual(fake: Fake, port: int, patch: pytest.MonkeyPatch) -> Path:
    local(fake.home, patch)
    patch.setattr(runtime, "PORT", port)
    _ = fake.exe.write_text(fake.exe.read_text().replace("8765", str(port)))
    fake.set(
        "listener",
        {
            "TCP": LISTENER["TCP"],
            "Web": {
                HOST + ":8443": {
                    "Handlers": {"/": {"Proxy": f"http://127.0.0.1:{port}"}}
                }
            },
        },
    )
    choice = PlanInput(route="tailscale", value=discover(port).snapshot)
    assert runtime.receiving(confirm(choice)).state == "manual"
    return inspect_installation().db


def _pulse(db: Path) -> None:
    deadline = time.monotonic() + 5
    while read_report(db, existing_only=True).service != "recent_heartbeat":
        assert time.monotonic() < deadline
        time.sleep(0.03)


def _wrong_listener(db: Path, port: int, fake: Fake, patch: pytest.MonkeyPatch) -> None:
    _pulse(db)
    assert check_local_receiver("127.0.0.1", port)
    route = Mock(
        return_value=RouteChecks(
            local_health=True, route_health=True, capabilities=True
        )
    )
    patch.setattr(runtime, "probe_route", route)
    result = runtime.receiving(confirm(RESUME))
    assert result.state == "paused"
    assert not result.command
    assert not fake.writes()
    route.assert_not_called()


def test_two_receivers_never_publish_another_database(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    other = tmp_path / "other.sqlite"
    initialize_database(other)
    with running_receiver(other) as port:
        db = _manual(fake, port, monkeypatch)
        with running_receiver(db) as selected:
            _pulse(db)
            assert check_installation_listener(
                inspect_installation().installation, selected
            )
            _wrong_listener(db, port, fake, monkeypatch)


def test_port_reused_after_abrupt_exit_never_published(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    program = """
from health_bridge.receiver.server import ReceiverHTTPServer, server_port
import sys
from pathlib import Path
with ReceiverHTTPServer("127.0.0.1",0,Path(sys.argv[1])) as server:
    print(server_port(server),flush=True)
    input()
    server.serve_forever()
"""
    target = fake.home / ".local/share/health-bridge/health.sqlite"
    with subprocess.Popen(
        [sys.executable, "-I", "-B", "-c", program, str(target)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
    ) as child:
        try:
            assert child.stdout
            assert child.stdin
            port = int(cast("bytes", child.stdout.readline()))
            db = _manual(fake, port, monkeypatch)
            _ = child.stdin.write(b"start\n")
            child.stdin.flush()
            _pulse(db)
            assert check_installation_listener(
                inspect_installation().installation, port
            )
        finally:
            child.kill()
            _ = child.wait(timeout=5)
    other = tmp_path / "unrelated.sqlite"
    initialize_database(other)
    with build_receiver_server(other, host="127.0.0.1", port=port) as server:
        worker = Thread(
            target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True
        )
        worker.start()
        try:
            _wrong_listener(db, port, fake, monkeypatch)
        finally:
            server.shutdown()
            worker.join(timeout=5)


@pytest.mark.parametrize("failure", ["checkpoint", "crash", "foreign", "modified"])
def test_reconcile_publication(
    home: Path, monkeypatch: pytest.MonkeyPatch, failure: str
) -> None:
    service = FakeJob(home / "managed")
    monkeypatch.setattr(cli_lifecycle, "manager", Mock(return_value=service))
    ready(monkeypatch)
    real_replace = os.replace

    def interrupt(
        src: str,
        dst: str,
        *,
        src_dir_fd: int | None = None,
        dst_dir_fd: int | None = None,
    ) -> None:
        if service.path.exists():
            if failure == "crash":
                raise SystemExit(42)
            raise OSError
        real_replace(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)

    with monkeypatch.context() as patch:
        patch.setattr(os, "replace", interrupt)
        inputs = confirm(PROXY, background=True)
        if failure == "crash":
            with pytest.raises(SystemExit):
                _ = runtime.receiving(inputs)
        else:
            assert runtime.receiving(inputs).state == "paused"
    initial = inspect_installation().installation
    assert initial
    assert initial.receiving
    assert initial.receiving.pending_service
    assert initial.receiving.service_file
    assert initial.receiving.service_file.inode == service.path.stat().st_ino
    assert not cli_lifecycle.control("start").ok
    assert not service.actions
    if failure == "foreign":
        _ = service.path.rename(service.path.with_suffix(".old"))
        _ = service.path.write_bytes(service.content())
        service.path.chmod(0o600)
    if failure == "modified":
        _ = service.path.write_bytes(b"foreign unit")
    inode = service.path.stat().st_ino
    outcome = runtime.receiving(confirm(RESUME, background=True))
    if failure in {"foreign", "modified"}:
        assert outcome.state == "paused"
        assert not service.actions
    else:
        assert outcome.state == "ready"
        assert service.actions == ["enable", "start"]
    assert service.path.stat().st_ino == inode


def test_local_proof_at_serve_and_pairing_boundaries(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    target = fake.home / ".local/share/health-bridge/health.sqlite"
    with ReceiverHTTPServer("127.0.0.1", 0, target) as server:
        port = server_port(server)
        db = _manual(fake, port, monkeypatch)
        worker = Thread(
            target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True
        )
        worker.start()
        try:
            _pulse(db)
            requested = confirm(RESUME)
            with monkeypatch.context() as patch:
                patch.setattr(
                    "health_bridge.cli_routes.check_installation_listener",
                    Mock(return_value=False),
                )
                assert runtime.receiving(requested).state == "paused"
                assert not fake.writes()
            monkeypatch.setattr(
                runtime,
                "probe_route",
                Mock(
                    return_value=RouteChecks(
                        local_health=True, route_health=True, capabilities=True
                    )
                ),
            )
            assert runtime.receiving(requested).state == "ready"
            assert len(fake.writes()) == 1
            monkeypatch.setattr(
                runtime, "check_installation_listener", Mock(side_effect=[True, False])
            )
            result = runtime.receiving(confirm(RESUME))
            assert result.state == "paused"
            assert not result.command
        finally:
            server.shutdown()
            worker.join(timeout=5)


def _staging_process(home: Path, step: str) -> None:
    service = FakeJob(home / "managed")
    starts = home / "starts"
    if starts.exists():
        service.job = Job(loaded=True, scheduled=True, pid=4200)
    replace = os.replace

    def interrupt(
        src: str,
        dst: str,
        *,
        src_dir_fd: int | None = None,
        dst_dir_fd: int | None = None,
    ) -> None:
        if dst == RECORD:
            incoming = Installation.model_validate_json(
                (config_directory() / src).read_bytes()
            )
            if incoming.receiving and incoming.receiving.pending_service:
                assert not service.path.exists()
                assert not service.actions
                assert inspect_installation().installation is not None
                if step == "abort":
                    os._exit(42)
                raise OSError
        replace(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)

    with pytest.MonkeyPatch.context() as patch:
        local(home, patch)
        ready(patch)
        patch.setattr(runtime, "_support", Mock(return_value=(True, "", "")))
        patch.setattr(cli_lifecycle, "manager", Mock(return_value=service))
        fault = step in {"abort", "error"}
        if fault:
            patch.setattr(os, "replace", interrupt)
        result = runtime.receiving(confirm(PROXY if fault else RESUME, background=True))
        if step in {"error", "foreign"}:
            assert result.state == "paused"
            assert not service.actions
        else:
            assert result.state == "ready"
            with starts.open("a") as stream:
                _ = stream.writelines(action + "\n" for action in service.actions)


def _run_staging(home: Path, step: str) -> None:
    child = multiprocessing.get_context("spawn").Process(
        target=_staging_process, args=(home, step)
    )
    child.start()
    child.join(timeout=20)
    if child.is_alive():
        child.kill()
        child.join(timeout=5)
        pytest.fail("setup subprocess timed out")
    assert child.exitcode == (42 if step == "abort" else 0)


@pytest.mark.parametrize("fault", ["error", "abort"])
def test_staging_checkpoint_can_resume_in_new_processes(home: Path, fault: str) -> None:
    _run_staging(home, fault)
    previous = inspect_installation().installation
    assert previous
    assert previous.receiving
    assert previous.receiving.pending_service is None
    marker = config_directory() / PENDING
    assert not marker.exists()
    _ = marker.write_bytes(b"unknown transaction")
    assert runtime.receiving(RESUME).state == "conflict"
    assert marker.read_bytes() == b"unknown transaction"
    marker.unlink()
    service = FakeJob(home / "managed")
    assert not service.path.exists()
    remnants = [
        *home.glob(".direct-*.pending"),
        *config_directory().glob(".setup-commit-*"),
    ]
    assert len(remnants) == (2 if fault == "abort" else 0)

    # Matching bytes alone do not prove a service belongs to this installation.
    _ = service.path.write_bytes(service.content())
    service.path.chmod(0o600)
    before = service.path.stat()
    _run_staging(home, "foreign")
    assert service.path.stat().st_ctime_ns == before.st_ctime_ns
    assert inspect_installation().installation == previous
    _ = service.path.rename(home / "foreign")

    _run_staging(home, "resume")
    _run_staging(home, "repeat")
    saved = inspect_installation().installation
    assert saved
    assert saved.phase == "saved"
    assert saved.installation_id == previous.installation_id
    assert saved.db_identity == previous.db_identity
    assert (home / "starts").read_text().splitlines() == ["enable", "start"]
    assert all(path.exists() for path in remnants)


def test_encoded_qr_capacity_checked_before_saving(home: Path) -> None:
    url = "https://receiver.internal" + "/abcde" * 120 + "/v1/batches"
    assert len(url) == 756
    plan = runtime.receiving(PlanInput(route="https", value=url))
    assert plan.state == "invalid"
    assert "shorter private path" in plan.message
    assert (
        b'"invalid"'
        in rpc(
            "receiving_prepare",
            route="https",
            value=url,
            snapshot="a" * 64,
            background=False,
            confirmed=True,
            serve_confirmed=False,
            grant_confirmed=False,
        )[1]
    )
    assert inspect_installation().state == State.FRESH
    assert not list(home.iterdir())
