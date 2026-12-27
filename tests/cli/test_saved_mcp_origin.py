import json
import os
import subprocess
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

from health_bridge import connect_probe
from health_bridge.cli import app
from health_bridge.cli_connections import connection
from health_bridge.cli_installation import FileIdentity
from health_bridge.cli_ui_protocol import ClientInput
from health_bridge.connect_adapters import ADAPTERS
from tests.cli.test_connect_transactions import JSON_CLIENTS, apply, selection


def test_no_setup_or_remote_write(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    request = ClientInput(client="cursor", scope="user", host="local")
    assert connection(request).state == "unavailable"
    assert not list(tmp_path.iterdir())
    selected = selection(tmp_path, monkeypatch, "cursor")
    assert connection(selected.model_copy(update={"host": "remote.invalid"})).code == 2
    monkeypatch.setenv("SSH_CONNECTION", "synthetic")
    assert connection(selected).code == 2
    assert connection(selected.model_copy(update={"host": "local"})).state == "preview"
    assert not Path(selected.config).exists()


@pytest.mark.parametrize("client", JSON_CLIENTS)
def test_never_run_foreign_command(
    client: str, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    selected = selection(tmp_path, monkeypatch, client)
    entry: dict[str, object] = {"command": "/untrusted/program", "args": []}
    path = Path(selected.config)
    _ = path.write_text(json.dumps({ADAPTERS[client].group: {"health-bridge": entry}}))
    path.chmod(0o600)
    run = Mock(side_effect=AssertionError)
    monkeypatch.setattr(subprocess, "run", run)
    assert connection(selected).state == "conflict"
    run.assert_not_called()


def test_executable_identity(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    selected = selection(tmp_path, monkeypatch, "vscode")
    fake = tmp_path / "health-bridge"
    _ = fake.write_text("#!/bin/sh\nexit 0\n")
    fake.chmod(0o700)
    monkeypatch.setattr(
        connect_probe,
        "executable_identity",
        Mock(return_value=FileIdentity.capture(fake)),
    )
    monkeypatch.setattr(
        connect_probe, "installed_command", Mock(return_value=str(fake))
    )
    assert connection(selected).code == 1
    assert not Path(selected.config).exists()


def test_actual_isolated_read_only_smoke(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    selected = selection(tmp_path, monkeypatch, "vscode")
    monkeypatch.setenv("PATH", "")
    monkeypatch.setenv("PYTHONPATH", str(tmp_path))
    monkeypatch.setenv("NODE_OPTIONS", "invalid")
    _ = (tmp_path / "sitecustomize.py").write_text("raise SystemExit(80)")
    result = apply(selected)
    assert result.state == "saved"
    assert result.readable
    assert result.empty
    assert "AI response unverified" in result.next_step
    assert "provider" in result.notice
    assert "Apple Health" in result.notice
    assert "remote laptop" in result.notice
    data = TypeAdapter(dict[str, dict[str, dict[str, object]]]).validate_json(
        Path(selected.config).read_text()
    )
    saved = data["servers"]["health-bridge"]
    assert saved["args"] == ["mcp", "start", "--db", selected.db]
    assert saved["command"] == connect_probe.stable_entry().path
    assert isinstance(saved["command"], str)
    assert Path(saved["command"]).is_absolute()


@pytest.mark.parametrize("key", ["HOME", "XDG_CONFIG_HOME"])
@pytest.mark.parametrize(
    "name", ["private\nfolder", "private\u202efolder", b"private\xff"]
)
def test_inherited_roots_rejected_before_profile_access(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, key: str, name: str | bytes
) -> None:
    selected = selection(tmp_path, monkeypatch, "vscode")
    path = Path(selected.config)
    _ = path.write_text('{"servers":{}}')
    path.chmod(0o600)
    if isinstance(name, bytes):
        # APFS rejects invalid UTF-8 filenames, but the environment accepts bytes.
        monkeypatch.setitem(
            os.environb, os.fsencode(key), os.fsencode(tmp_path) + b"/" + name
        )
    else:
        bad = tmp_path / name
        bad.mkdir(mode=0o700)
        monkeypatch.setenv(key, str(bad))
    before = set(tmp_path.rglob("*"))
    info = path.stat()
    for action in ("connect", "disconnect"):
        for flags in ([], ["--apply"]):
            result = CliRunner().invoke(
                app,
                [
                    action,
                    "vscode",
                    "--db",
                    selected.db,
                    "--config",
                    str(path),
                    "--json",
                    *flags,
                ],
            )
            assert result.exit_code == 2, result.output
            assert json.loads(result.stdout)["state"] == "invalid"
            assert "printable UTF-8" in result.stdout
            assert "private" not in result.output
    assert set(tmp_path.rglob("*")) == before
    assert path.stat() == info
    assert path.read_text() == '{"servers":{}}'


def test_config_root_resolves_to_control_character(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    selected = selection(tmp_path, monkeypatch, "cursor")
    actual = tmp_path / "hidden\nroot"
    actual.mkdir(mode=0o700)
    link = tmp_path / "config"
    link.symlink_to(actual, target_is_directory=True)
    monkeypatch.setenv("XDG_CONFIG_HOME", str(link))
    assert connection(selected).state == "invalid"
    assert not list(actual.iterdir())
    assert not Path(selected.config).exists()
