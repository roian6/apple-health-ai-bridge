import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from health_bridge import connect_adapters as profiles
from health_bridge import connect_probe
from health_bridge.cli_connections import connection
from tests.cli.test_connect_transactions import apply, selection


def test_desktop_mac_only_default(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    chosen = selection(tmp_path, monkeypatch, "claude-desktop")
    default = chosen.model_copy(update={"config": ""})
    monkeypatch.setattr(profiles, "sys", SimpleNamespace(platform="linux"))
    assert connection(default).code == 2
    assert connection(chosen).state == "preview"
    monkeypatch.setattr(profiles, "sys", SimpleNamespace(platform="darwin"))
    result = apply(default)
    path = tmp_path / "Library/Application Support/Claude/claude_desktop_config.json"
    assert result.path == str(path)
    assert result.state == "saved"
    assert "Cmd+Q" in result.next_step
    assert "type" not in json.loads(path.read_text())["mcpServers"]["health-bridge"]


def test_code_project_or_explicit_user(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    selected = selection(tmp_path, monkeypatch, "claude-code").model_copy(
        update={"config": ""}
    )
    assert connection(selected).code == 2
    user = selected.model_copy(update={"scope": "user"})
    project = selected.model_copy(update={"workspace": str(tmp_path)})
    profile = tmp_path / ".claude.json"
    raw = b'{"projects":{"repo":{"mcpServers":{"health-bridge":{"command":"other"}}}}}'
    _ = profile.write_bytes(raw)
    profile.chmod(0o600)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=False))
    assert apply(user).state == "saved"
    local = apply(project)
    assert local.state == "saved"
    assert "Do not commit" in local.notice
    assert local.path == str(tmp_path / ".mcp.json")
    assert (
        json.loads(profile.read_bytes())["mcpServers"]["health-bridge"]["type"]
        == "stdio"
    )
    assert apply(user.model_copy(update={"disconnect": True})).state == "removed"
    assert profile.read_bytes() == raw
    assert connection(project).state == "matching"


@pytest.mark.parametrize(
    "data", ['{"mcpServers":{},}', '{/*editable*/"mcpServers":{}}']
)
def test_strict_json(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, data: str
) -> None:
    selected = selection(tmp_path, monkeypatch, "claude-code")
    path = Path(selected.config)
    _ = path.write_text(data)
    path.chmod(0o600)
    assert connection(selected).code == 1
    assert path.read_text() == data
