"""Consent to clear obsolete tracking must never authorize a profile edit."""

from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

from health_bridge import connect_probe
from health_bridge.cli import app
from health_bridge.cli_connections import connection
from health_bridge.cli_installation import (
    RECORD,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_ui_protocol import ClientInput
from tests.cli.pairing_support import manual
from tests.cli.test_connect_transactions import apply, confirm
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
def test_only_clear_tracking_after_consent(
    tracked: tuple[Path, Path],
    kind: str,
) -> None:
    profile, receipt = tracked
    _detach(profile, kind)
    before = _profile(profile)
    home = tree(profile.parent)
    disconnect = connection(_DISCONNECT)
    assert disconnect.state == "preview"
    assert not disconnect.entry
    assert "may still have access" in disconnect.notice
    assert (
        connection(confirm(_DISCONNECT).model_copy(update={"confirmed": False})).state
        == "declined"
    )
    assert tree(profile.parent) == home
    result = apply(_DISCONNECT)
    assert result.state == "removed"
    assert "may still have access" in result.message
    assert not result.entry
    assert not result.backup
    assert not receipt.exists()
    assert _profile(profile) == before
    if kind == "in_place":
        assert connection(_DISCONNECT).state == "absent"
        assert apply(_CONNECT).state == "saved"
    if kind == "identical":
        assert connection(_CONNECT).state == "equivalent"
        assert connection(_DISCONNECT).state == "conflict"


@pytest.mark.parametrize("swap", ["receipt", "profile"])
def test_retirement_rejects_concurrent_replacement(
    tracked: tuple[Path, Path], swap: str
) -> None:
    profile, receipt = tracked
    _detach(profile, "identical")
    consent = confirm(_DISCONNECT)
    _detach(receipt if swap == "receipt" else profile, "identical")
    before = tree(profile.parent)
    assert connection(consent).state == "conflict"
    assert tree(profile.parent) == before


def test_unverified_receipt_cannot_be_forgotten(tracked: tuple[Path, Path]) -> None:
    profile, receipt = tracked
    profile.unlink()
    _ = receipt.write_text(receipt.read_text().replace('"entry": "', '"entry": "x'))
    before = tree(profile.parent)
    assert connection(_DISCONNECT).state != "preview"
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
    record = inspect_installation().installation
    assert record
    replacement = record.model_copy(update={"installation_id": "9" * 32})
    _ = (config_directory() / RECORD).write_text(replacement.model_dump_json())
    assert connection(consent).state == "conflict"
    assert receipt.exists()
