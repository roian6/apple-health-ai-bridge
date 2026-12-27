"""Consent to clear obsolete tracking must never authorize a profile edit."""

import errno
import subprocess
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

from health_bridge import cli_installation, connect_probe
from health_bridge import connect_config as files
from health_bridge.cli import app
from health_bridge.cli_client_maintenance import inspect_clients
from health_bridge.cli_connections import connection
from health_bridge.cli_installation import RECORD, FileIdentity, config_directory
from health_bridge.cli_maintenance import maintain
from health_bridge.cli_setup_runtime import receiving
from health_bridge.cli_ui_protocol import ClientInput, PlanInput
from tests.cli import test_cli_installation_state as state
from tests.cli.pairing_support import manual
from tests.cli.test_connect_transactions import apply, confirm
from tests.cli.test_uninstall_recovery import saved
from tests.storage.test_inspection_locks import tree

_CONNECT = ClientInput(client="claude-code", scope="user", host="local")
_DISCONNECT = _CONNECT.model_copy(update={"disconnect": True})


@pytest.fixture
def tracked(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[Path, Path]:
    _ = manual(tmp_path, monkeypatch)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=True))
    profile = Path(apply(_CONNECT).path)
    (receipt,) = config_directory().glob("connection-*.json")
    return profile, receipt


def _detach(path: Path, kind: str) -> None:
    if kind == "in_place":
        inode = path.stat().st_ino
        _ = path.write_bytes(b'{"mcpServers":{}}')
        assert path.stat().st_ino == inode
        return
    if kind == "deleted":
        path.unlink()
        return
    other = path.with_name("replacement")
    _ = other.write_bytes(path.read_bytes() if kind == "identical" else b"external")
    other.chmod(0o600)
    _ = other.replace(path)


def _profile(path: Path) -> tuple[bytes, int, int, int] | None:
    if not path.exists():
        return None
    stat = path.stat()
    return path.read_bytes(), stat.st_ino, stat.st_ctime_ns, stat.st_mtime_ns


@pytest.mark.parametrize("kind", ["deleted", "identical", "modified", "in_place"])
@pytest.mark.parametrize("action", ["disconnect", "uninstall"])
def test_only_clear_tracking_after_consent(
    tracked: tuple[Path, Path], kind: str, action: str
) -> None:
    profile, receipt = tracked
    _detach(profile, kind)
    before = _profile(profile)
    home = tree(profile.parent)
    update = maintain("update", apply=True)
    assert update.state == "unavailable"
    assert "disconnect" in update.hint
    preview = maintain("uninstall")
    assert preview.state == "preview"
    assert "Clear stale tracking only" in " ".join(preview.changes)
    disconnect = connection(_DISCONNECT)
    assert disconnect.state == "preview"
    assert not disconnect.entry
    assert "may still have access" in disconnect.notice
    assert (
        connection(confirm(_DISCONNECT).model_copy(update={"confirmed": False})).state
        == "declined"
    )
    assert tree(profile.parent) == home
    if action == "disconnect":
        result = apply(_DISCONNECT)
        assert result.state == "removed"
        assert "may still have access" in result.message
        assert not result.entry
        assert not result.backup
        assert maintain("update").state == "up_to_date"
        assert not inspect_clients(saved(), upgrade=False)
        if kind == "identical":
            assert connection(_CONNECT).state == "equivalent"
            assert connection(_DISCONNECT).state == "conflict"
        assert maintain("uninstall", apply=True).state == "removed"
    else:
        removal = maintain("uninstall", apply=True, snapshot=preview.snapshot)
        assert removal.state == "removed"
        assert "Cleared stale tracking only" in " ".join(removal.outcomes)
    assert not receipt.exists()
    assert saved().retained
    assert not saved().removal_pending
    assert maintain("uninstall", apply=True).state == "nothing_to_remove"
    assert maintain("restore", apply=True).state == "restored"
    assert receiving(PlanInput(route="resume")).state == "resume"
    assert maintain("update").state == "up_to_date"
    assert not list(receipt.parent.glob("profile-*.bak"))
    assert _profile(profile) == before


def test_reconnect_after_clearing_missing_entry(tracked: tuple[Path, Path]) -> None:
    profile, receipt = tracked
    _detach(profile, "in_place")
    before = _profile(profile)
    assert apply(_DISCONNECT).state == "removed"
    assert not receipt.exists()
    assert _profile(profile) == before
    assert connection(_DISCONNECT).state == "absent"
    assert apply(_CONNECT).state == "saved"


@pytest.mark.parametrize("kind", ["deleted", "identical", "in_place"])
@pytest.mark.parametrize("action", ["disconnect", "uninstall"])
def test_retry_already_pending_uninstall(
    tracked: tuple[Path, Path], kind: str, action: str
) -> None:
    profile, receipt = tracked
    original = profile.read_bytes()
    _ = profile.write_bytes(original.replace(b"--db", b"--other"))
    assert maintain("uninstall", apply=True).state == "partial"
    assert saved().removal_pending
    _ = profile.write_bytes(original)
    _detach(profile, kind)
    before = _profile(profile)
    if action == "disconnect":
        assert apply(_DISCONNECT).state == "removed"
        assert not receipt.exists()
    assert maintain("uninstall", apply=True).state == "removed"
    assert not receipt.exists()
    assert not saved().removal_pending
    assert maintain("restore", apply=True).state == "restored"
    assert receiving(PlanInput(route="resume")).state == "resume"
    assert maintain("update").state == "up_to_date"
    assert _profile(profile) == before


@pytest.mark.parametrize("swap", ["receipt", "profile"])
def test_retirement_rejects_concurrent_replacement(
    tracked: tuple[Path, Path], swap: str
) -> None:
    profile, receipt = tracked
    _detach(profile, "identical")
    consent = confirm(_DISCONNECT)
    remove = maintain("uninstall")
    (plan,) = inspect_clients(saved(), upgrade=False)
    assert plan.state == "retire"
    _detach(receipt if swap == "receipt" else profile, "identical")
    before = tree(profile.parent)
    assert connection(consent).state == "conflict"
    assert (
        maintain("uninstall", apply=True, snapshot=remove.snapshot).state == "invalid"
    )
    with pytest.raises(files.ChangedError):
        _ = plan.apply()
    assert tree(profile.parent) == before


def test_unverified_receipt_cannot_be_forgotten(tracked: tuple[Path, Path]) -> None:
    profile, receipt = tracked
    profile.unlink()
    _ = receipt.write_text(receipt.read_text().replace('"entry": "', '"entry": "x'))
    before = tree(profile.parent)
    assert connection(_DISCONNECT).state != "preview"
    assert inspect_clients(saved(), upgrade=False)[0].state == "conflict"
    assert tree(profile.parent) == before


@pytest.mark.parametrize("kind", ["identical", "in_place"])
def test_public_disconnect_discloses_remaining_access(
    tracked: tuple[Path, Path],
    kind: str,
) -> None:
    profile, receipt = tracked
    _detach(profile, kind)
    before = _profile(profile)
    command = ["disconnect", "claude-code", "--scope", "user", "--host", "local"]
    runner = CliRunner()
    preview = runner.invoke(app, command)
    assert preview.exit_code == 0
    assert "Clear stale Health Bridge tracking only?" in preview.stdout
    assert "may still have access" in preview.stdout
    assert receipt.exists()
    result = runner.invoke(app, [*command, "--apply", "--json"])
    assert result.exit_code == 0
    view = TypeAdapter(dict[str, object]).validate_json(result.stdout)
    assert view["schema_version"] == 1
    assert view["state"] == "removed"
    assert view["entry"] == ""
    assert "may still have access" in str(view["message"])
    assert not receipt.exists()
    assert _profile(profile) == before


def test_stale_receipt_bound_to_original_installation(
    tracked: tuple[Path, Path],
) -> None:
    profile, receipt = tracked
    profile.unlink()
    consent = confirm(_DISCONNECT)
    replacement = saved().model_copy(update={"installation_id": "9" * 32})
    _ = (config_directory() / RECORD).write_text(replacement.model_dump_json())
    assert connection(consent).state == "conflict"
    assert inspect_clients(saved(), upgrade=False) == ()
    assert receipt.exists()


@pytest.mark.parametrize("refreshed", [False, True])
def test_reinstalled_entry_only_authorizes_tracking_cleanup(
    tracked: tuple[Path, Path], monkeypatch: pytest.MonkeyPatch, *, refreshed: bool
) -> None:
    profile, receipt = tracked
    record = saved()
    executable = profile.parent / "health-bridge"
    executable.touch(mode=0o700)
    new = FileIdentity.capture(executable)
    monkeypatch.setattr(cli_installation, "executable_identity", Mock(return_value=new))
    monkeypatch.setattr(connect_probe, "stable_entry", Mock(return_value=new))
    if refreshed:
        # A failure after client verification can leave a newer receipt
        # than the installation checkpoint. Only cleanup is authorized.
        (change,) = inspect_clients(record, upgrade=True)
        _ = change.apply()
    assert connection(_DISCONNECT).state == "unavailable"
    assert maintain("uninstall", apply=True).state == "conflict"
    _detach(profile, "identical")
    before = _profile(profile)
    assert apply(_DISCONNECT).state == "removed"
    assert not receipt.exists()
    assert _profile(profile) == before


@pytest.mark.parametrize(
    ("kind", "disconnect"),
    [
        ("deleted", False),
        ("identical", False),
        ("modified", False),
        ("deleted", True),
        ("identical", True),
        ("in_place", False),
        ("in_place", True),
        ("owned", False),
    ],
)
def test_replacement_finishes_interrupted_removal(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, kind: str, *, disconnect: bool
) -> None:
    # Model a separate prior console script, then remove its entire directory.
    launcher = tmp_path / "old" / "health-bridge"
    launcher.parent.mkdir(mode=0o700)
    launcher.touch(mode=0o700)
    original = FileIdentity.capture(launcher)
    with monkeypatch.context() as old:
        for module in (cli_installation, state):
            old.setattr(module, "executable_identity", Mock(return_value=original))
        old.setattr(connect_probe, "stable_entry", Mock(return_value=original))
        old.setattr(connect_probe, "smoke", Mock(return_value=True))
        db = manual(tmp_path, monkeypatch)
        profile = Path(apply(_CONNECT).path)
        (receipt,) = config_directory().glob("connection-*.json")
        if kind != "owned":
            _detach(profile, kind)
        fault = Mock(side_effect=OSError(errno.EIO, "synthetic receipt error"))
        old.setattr(files, "remove", fault)
        assert maintain("uninstall", apply=True).state == "partial"
        fault.assert_called_once()
        assert saved().removing
        assert receipt.exists()
        prior = maintain("uninstall")
        assert prior.state == "preview"
    launcher.unlink()
    launcher.parent.rmdir()

    before = _profile(profile)
    data = db.read_bytes()
    if disconnect:
        assert apply(_DISCONNECT).state == "removed"
        assert not receipt.exists()
    snapshot = tree(tmp_path)
    assert maintain("update", apply=True).state == "unavailable"
    assert maintain("restore", apply=True).state == "conflict"
    assert maintain("uninstall", apply=True, snapshot=prior.snapshot).state == "invalid"
    assert maintain("uninstall").state == "preview"
    assert tree(tmp_path) == snapshot

    # A fresh process in the replacement installation finishes the cleanup.
    result = subprocess.run(
        [connect_probe.stable_entry().path, "uninstall", "--apply", "--json"],
        cwd=tmp_path,
        capture_output=True,
        check=True,
    )
    view = TypeAdapter(dict[str, object]).validate_json(result.stdout)
    assert view["state"] == "removed"
    assert saved().retained
    assert not receipt.exists()
    assert maintain("uninstall", apply=True).state == "nothing_to_remove"
    assert maintain("restore").state == "preview"
    assert maintain("update", apply=True).state == "updated"
    assert saved().retained
    assert maintain("restore", apply=True).state == "restored"
    assert receiving(PlanInput(route="resume")).state == "resume"
    assert db.read_bytes() == data
    if kind == "owned":
        assert profile.read_text().strip() == "{}"
    else:
        assert _profile(profile) == before
