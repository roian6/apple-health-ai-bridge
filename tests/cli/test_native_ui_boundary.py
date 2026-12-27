from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from health_bridge import (
    cli_helper_setup as helper,
)
from health_bridge import (
    cli_native_setup as native,
)
from health_bridge import (
    cli_setup_pairing as pairing,
)
from health_bridge import cli_setup_runtime as runtime
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_ui_protocol import CloudPlan, CloudPrepare
from health_bridge.launchd import (
    artifacts,
    install_launch_agent,
    load_owned_launch_agent_request,
)
from health_bridge.launchd.models import service_paths
from tests.cli.service_support import local
from tests.cli.test_cli_installation_state import save
from tests.cli.test_setup_preflight import rpc


@pytest.mark.parametrize(
    "operation",
    ["helper_check", "helper_install", "cloud_plan", "cloud_prepare", "remove_device"],
)
def test_no_tty_no_actions(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, operation: str
) -> None:
    local(tmp_path, monkeypatch)
    monkeypatch.setattr(pairing, "trusted_terminal", lambda: False)
    opts: dict[str, object] = (
        {}
        if operation in {"helper_check", "cloud_plan"}
        else {"snapshot": "b" * 64, "confirmed": True}
    )
    if operation == "remove_device":
        opts["device_id"] = "c" * 12
    assert rpc(operation, **opts)[0] == 1
    assert not list(tmp_path.iterdir())


def test_denial_before_db(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    local(tmp_path, monkeypatch)
    monkeypatch.setattr(helper, "supported", lambda: True)
    monkeypatch.setattr(native, "gui_available", lambda: True)
    verify = Mock(side_effect=PermissionError)
    monkeypatch.setattr(helper, "verified_helper", verify)
    assert (
        native.cloud(CloudPrepare(confirmed=False, snapshot="a" * 64)).state
        == "declined"
    )
    verify.assert_not_called()
    assert native.cloud(CloudPlan()).state == "unavailable"
    assert not list(tmp_path.iterdir())


def test_mac_consent_and_snapshot(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    local(tmp_path, monkeypatch)
    monkeypatch.setattr(helper, "supported", lambda: True)
    monkeypatch.setattr(native, "gui_available", lambda: True)
    packet = Mock(
        bundle=Mock(icloud_container_identifier="synthetic"),
        artifact=Mock(sha256="a" * 64),
    )
    monkeypatch.setattr(helper, "verified_helper", Mock(return_value=packet))
    manager = Mock(
        bootstrap=Mock(return_value=Mock(returncode=0)),
        inspect=Mock(
            return_value=Mock(returncode=113, stderr="Could not find service")
        ),
    )
    monkeypatch.setattr(native, "_manager", Mock(return_value=manager))
    monkeypatch.setattr(native, "free_port", Mock(return_value=True))
    monkeypatch.setattr(native, "select_receiver_transport", Mock())
    # The test interpreter and synthetic mailbox are not production paths.
    # Publish the real files in the isolated HOME and exercise the receipt.
    monkeypatch.setattr(artifacts, "validate_launch_agent", Mock())
    install = Mock(wraps=install_launch_agent)
    monkeypatch.setattr(native, "install_launch_agent", install)
    monkeypatch.setattr(native, "_running", Mock(return_value=True))
    monkeypatch.delenv("XDG_DATA_HOME", raising=False)
    plan = native.cloud(CloudPlan())
    assert plan.state == "consent"
    request = CloudPrepare(confirmed=True, snapshot=plan.snapshot)
    packet.configure_mock(artifact=Mock(sha256="b" * 64))
    assert native.cloud(request).state == "declined"
    assert not list(tmp_path.iterdir())
    install.assert_not_called()
    packet.configure_mock(artifact=Mock(sha256="a" * 64))
    assert native.cloud(request).state == "ready"
    install.assert_called_once()
    saved = inspect_installation().installation
    assert saved
    assert saved.transport == "icloud-mailbox"
    agent = load_owned_launch_agent_request(service_paths(tmp_path).config)
    assert saved.mailbox_binding == artifacts.artifact_generation(agent)
    assert native.cloud(CloudPlan()).state == "consent"
    replacement = agent.paths.ownership.with_suffix(".replacement")
    _ = replacement.write_bytes(agent.paths.ownership.read_bytes())
    replacement.chmod(0o600)
    _ = replacement.replace(agent.paths.ownership)
    assert native.cloud(CloudPlan()).state == "unavailable"
    install.assert_called_once()
    assert not saved.receiving
    assert not saved.pairing_page


def test_interrupted_native_setup_requires_original_host(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    local(tmp_path, monkeypatch)
    record = save(tmp_path, phase="interrupted")
    with setup_transaction(Path(record.db_identity.path)) as tx:
        tx.checkpoint(record.model_copy(update={"transport": "icloud-mailbox"}))
    before = inspect_installation()
    monkeypatch.setattr(runtime, "sys", SimpleNamespace(platform="linux"))
    code, result = rpc("receiving_plan", route="resume")
    assert code == 0
    assert b'"state":"conflict"' in result
    assert b"original computer" in result
    assert b"Cloud" not in result
    assert b"Mac" not in result
    monkeypatch.setattr(runtime, "sys", SimpleNamespace(platform="darwin"))
    assert b'"state":"cloud"' in rpc("receiving_plan", route="resume")[1]
    assert inspect_installation() == before
