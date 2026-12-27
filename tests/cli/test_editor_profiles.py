import json
import subprocess
import sysconfig
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

from health_bridge import connect_probe
from health_bridge.cli import app
from health_bridge.cli_connections import connection
from health_bridge.connect_adapters import ABSOLUTE, ADAPTERS
from health_bridge.connect_json import Profile
from tests.cli.test_connect_transactions import apply, selection


@pytest.mark.parametrize("client", ["vscode", "cursor"])
@pytest.mark.parametrize("nested", [True, False])
def test_jsonc_roundtrip(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, client: str, *, nested: bool
) -> None:
    selected = selection(tmp_path, monkeypatch, client)
    adapter = ADAPTERS[client]
    path = Path(selected.config)
    other = """/* retain */ "other":{"url":"https://demo.invalid/a//b",
    "tags":[1,2,],}, // stay
"""
    mapping = '"' + adapter.group + '":{\n' + other + "}," if nested else other
    raw = ("{\n" + mapping + '\n"notes": [true,],\n}\n').replace("\n", "\r\n").encode()
    _ = path.write_bytes(raw)
    path.chmod(0o600)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=False))
    assert apply(selected).state == "saved"
    current = path.read_bytes()
    parsed = Profile(current, adapter.group, jsonc=True)
    assert "/* retain */" in parsed.source
    assert "// stay" in parsed.source
    assert parsed.descriptor == connect_probe.Origin.observe(
        Path(selected.db)
    ).descriptor(typed=adapter.typed)
    _ = path.write_bytes(current.replace(b'"notes"', b'"edited"'))
    assert apply(selected.model_copy(update={"disconnect": True})).state == "removed"
    assert path.read_bytes() == raw.replace(b'"notes"', b'"edited"')


@pytest.mark.parametrize("client", ["vscode", "cursor"])
def test_editor_scope(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, client: str
) -> None:
    selected = selection(tmp_path, monkeypatch, client).model_copy(
        update={"config": "", "scope": "user"}
    )
    if client == "cursor":
        assert connection(selected).path == str(tmp_path / ".cursor/mcp.json")
    else:
        assert connection(selected).code == 2
    project = selected.model_copy(
        update={"scope": "project", "workspace": str(tmp_path)}
    )
    assert connection(project).path == str(tmp_path / ADAPTERS[client].project)
    assert not (tmp_path / ADAPTERS[client].project).exists()


@pytest.mark.parametrize("action", ["connect", "disconnect"])
@pytest.mark.parametrize(
    "args",
    [
        [],
        ["vscode"],
        ["cursor", "--config", "relative.json"],
        ["vscode", "--config", "relative.json"],
        ["codex", "--config", "relative.toml"],
        ["opencode", "--config", "relative.json"],
        ["vscode", "--workspace", "."],
        ["claude-code", "--scope", "project"],
        ["claude-code", "--db", "db"],
    ],
)
def test_precise_usage_errors(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, action: str, args: list[str]
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    runner = CliRunner()
    result = runner.invoke(app, [action, *args, "--apply", "--json"])
    assert result.exit_code == 2, result.output
    view = TypeAdapter(dict[str, object]).validate_json(result.stdout)
    assert view["schema_version"] == 1
    assert view["state"] == "invalid"
    message = str(view["message"])
    if "--workspace" in args:
        assert "absolute directory path" in message
        assert "/work/my-project" in message
        assert ".json" not in message
    elif "--config" in args:
        assert "absolute path" in message
        assert "/work/" in message
        assert {
            "cursor": "mcp.json",
            "vscode": ".vscode/mcp.json",
            "opencode": "opencode.json",
            "codex": "config.toml",
        }[args[0]] in message
        if args[0] != "vscode":
            assert ".vscode/" not in message
    elif "--db" in args:
        assert message == ABSOLUTE
    assert not list(tmp_path.iterdir())


def test_node_free_flags(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    selected = selection(tmp_path, monkeypatch, "vscode")
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    path = Path(selected.config)

    def run(action: str, *args: str) -> str:
        result = subprocess.run(
            [
                str(cli),
                action,
                "--client",
                "vscode",
                "--config",
                str(path),
                "--db",
                selected.db,
                *args,
            ],
            env={"HOME": str(tmp_path), "PATH": ""},
            capture_output=True,
            text=True,
            check=True,
            timeout=15,
        )
        if "--apply" in args and result.stderr:
            assert "provider" in result.stderr
        return result.stdout

    assert "Preview only" in run("connect")
    assert not path.exists()
    result = TypeAdapter(dict[str, object]).validate_json(
        run("connect", "--apply", "--json")
    )
    assert result["state"] == "saved"
    assert result["empty"] is True
    assert result["readable"] is True
    saved = path.stat()
    assert "Already connected" in run("connect", "--apply")
    assert path.stat().st_mtime_ns == saved.st_mtime_ns
    assert json.loads(run("disconnect", "--json"))["state"] == "preview"
    assert "Connection removed" in run("disconnect", "--apply")
