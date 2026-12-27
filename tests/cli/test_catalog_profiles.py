import json
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

from health_bridge import connect_probe
from health_bridge.cli import app
from health_bridge.cli_connections import connection
from health_bridge.cli_ui_protocol import ClientInput
from health_bridge.connect_adapters import ADAPTERS, profile_environment
from health_bridge.connect_profiles import parse
from tests.cli.test_connect_transactions import apply, confirm, selection

SAMPLES = {
    "hermes": b'# active\nmodel: "example"\n',
    "goose": b"extensions:\n  other: {enabled: true}\n",
    "codex": b"# hello\n[other]\nlist = [1, 2]",
    "chatgpt-desktop": b'mcp_servers = { local = {command="other"} }\n',
    "openclaw": b'{/* existing */ "mcp": {"other": true,},}\n',
}
OVERRIDES = {
    "codex": "CODEX_HOME",
    "chatgpt-desktop": "CODEX_HOME",
    "hermes": "HERMES_HOME",
    "openclaw": "OPENCLAW_STATE_DIR",
    "opencode": "OPENCODE_CONFIG_DIR",
}


@pytest.fixture
def local(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> ClientInput:
    for name in (
        *OVERRIDES.values(),
        "OPENCLAW_CONFIG_PATH",
        "OPENCODE_CONFIG",
        "OPENCODE_CONFIG_CONTENT",
    ):
        monkeypatch.delenv(name, raising=False)
    return selection(tmp_path, monkeypatch, "codex").model_copy(
        update={"config": "", "scope": "user"}
    )


@pytest.fixture
def smoke(monkeypatch: pytest.MonkeyPatch) -> Mock:
    mock = Mock(return_value=True)
    monkeypatch.setattr(connect_probe, "smoke", mock)
    return mock


@pytest.mark.parametrize("client", [key for key, a in ADAPTERS.items() if a.user])
def test_recipe_and_exact_removal(
    tmp_path: Path, local: ClientInput, client: str, smoke: Mock
) -> None:
    inputs = local.model_copy(update={"client": client})
    adapter = ADAPTERS[client]
    path = tmp_path / adapter.user
    path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    for parent in path.parents:
        if parent == tmp_path:
            break
        parent.chmod(0o700)
    original = SAMPLES.get(client, b'{"untouched":1}\n')
    _ = path.write_bytes(original)
    path.chmod(0o600)
    preview = connection(inputs)
    assert preview.path == str(path)
    assert path.read_bytes() == original
    saved = apply(inputs)
    assert saved.state == "saved"
    smoke.assert_called_once()
    assert saved.readable
    assert saved.empty
    assert Path(saved.backup).read_bytes() == original
    assert Path(saved.backup).stat().st_mode & 0o777 == 0o600
    entry = TypeAdapter(dict[str, object]).validate_json(saved.entry)
    exe = connect_probe.stable_entry().path
    args = ["mcp", "start", "--db", local.db]
    base: dict[str, object] = {"command": exe, "args": args}
    recipes: dict[str, dict[str, object]] = {
        "goose": {
            "name": "Health Bridge",
            "type": "stdio",
            "cmd": exe,
            "args": args,
            "enabled": True,
            "envs": {},
            "timeout": 300,
        },
        "copilot-cli": {**base, "type": "local", "env": {}, "tools": ["*"]},
        "factory-droid": {**base, "type": "stdio", "disabled": False},
        "claude-code": {**base, "type": "stdio"},
        "opencode": {"type": "local", "command": [exe, *args], "enabled": True},
    }
    expected = recipes.get(client, base)
    assert entry == expected
    assert parse(adapter, path.read_bytes()).descriptor == expected
    if client == "amp":
        assert json.loads(path.read_text())["amp.mcpServers"]["health-bridge"] == base
    old = path.stat()
    assert connection(inputs).state == "matching"
    assert path.stat().st_mtime_ns == old.st_mtime_ns
    assert apply(inputs.model_copy(update={"disconnect": True})).state == "removed"
    assert path.read_bytes() == original


@pytest.mark.parametrize("client", SAMPLES)
def test_format_transactions_fail_closed(
    tmp_path: Path, local: ClientInput, client: str, smoke: Mock
) -> None:
    path = tmp_path / ("test" + ADAPTERS[client].suffixes[0])
    inputs = local.model_copy(update={"client": client, "config": str(path)})
    request = confirm(inputs)
    original = SAMPLES[client]
    _ = path.write_bytes(original)
    path.chmod(0o600)
    assert connection(request).state == "conflict"
    smoke.side_effect = OSError
    assert apply(inputs).state == "rolled_back"
    assert path.read_bytes() == original
    assert not list(tmp_path.rglob("connection-*.json"))
    smoke.side_effect = None
    assert apply(inputs).state == "saved"
    _ = path.write_bytes(path.read_bytes().replace(b"--db", b"--changed"))
    assert connection(inputs).state == "conflict"
    assert (
        connection(inputs.model_copy(update={"disconnect": True})).state == "conflict"
    )


@pytest.mark.parametrize("client", SAMPLES)
def test_refuse_unsafe_and_foreign(
    tmp_path: Path, local: ClientInput, client: str, smoke: Mock
) -> None:
    adapter = ADAPTERS[client]
    path = tmp_path / ("target" + adapter.suffixes[0])
    other = tmp_path / "original"
    data = parse(adapter, None).insert({"command": "/foreign", "args": []})
    _ = other.write_bytes(data)
    other.chmod(0o600)
    inputs = local.model_copy(update={"client": client, "config": str(path)})
    path.symlink_to(other)
    assert connection(inputs).code == 1
    path.unlink()
    path.hardlink_to(other)
    assert connection(inputs).code == 1
    other.unlink()
    assert connection(inputs).state == "conflict"
    assert (
        connection(inputs.model_copy(update={"disconnect": True})).state == "conflict"
    )
    assert path.read_bytes() == data
    smoke.assert_not_called()


@pytest.mark.parametrize(
    ("owner", "other"), [("codex", "chatgpt-desktop"), ("chatgpt-desktop", "codex")]
)
def test_shared_profile_ownership(
    local: ClientInput, owner: str, other: str, smoke: Mock
) -> None:
    source = local.model_copy(update={"client": owner})
    second = local.model_copy(update={"client": other})
    first = apply(source)
    path = Path(first.path)
    before = path.stat()
    assert connection(second).state == "equivalent"
    assert (
        connection(second.model_copy(update={"disconnect": True})).state == "conflict"
    )
    assert path.stat().st_mtime_ns == before.st_mtime_ns
    assert apply(source.model_copy(update={"disconnect": True})).state == "removed"
    smoke.assert_called_once()


@pytest.mark.parametrize("client", OVERRIDES)
def test_override(
    tmp_path: Path, local: ClientInput, monkeypatch: pytest.MonkeyPatch, client: str
) -> None:
    request = local.model_copy(update={"client": client})
    name = OVERRIDES[client]
    folder = tmp_path / "profile dir"
    monkeypatch.setenv(name, str(folder))
    assert profile_environment()[name] == str(folder)
    assert Path(connection(request).path).parent == folder
    for bad in ("relative", str(folder) + "\n", str(folder) + "\udcff"):
        monkeypatch.setenv(name, bad)
        assert connection(request).state == "invalid"
        assert profile_environment()[name] == ""
    assert not folder.exists()


def test_ambiguous_opencode(
    tmp_path: Path, local: ClientInput, monkeypatch: pytest.MonkeyPatch
) -> None:
    inputs = local.model_copy(update={"client": "opencode"})
    folder = tmp_path / "opencode"
    folder.mkdir(mode=0o700)
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path))
    plain, comments = folder / "opencode.json", folder / "opencode.jsonc"
    assert connection(inputs).path == str(plain)
    _ = comments.write_text("{}")
    comments.chmod(0o600)
    assert connection(inputs).path == str(comments)
    _ = plain.write_text("{}")
    plain.chmod(0o600)
    project = inputs.model_copy(update={"scope": "project", "workspace": str(folder)})
    for request in (inputs, project):
        plan = connection(request)
        assert plan.state == "invalid"
        assert plan.message.startswith("Multiple OpenCode")
        assert "opencode.json" in plan.message.replace("opencode.jsonc", "")
        assert "opencode.jsonc" in plan.message
        assert "--config" in plan.message
    selected = inputs.model_copy(update={"config": str(comments)})
    preview = connection(selected)
    assert preview.state == "preview"
    assert preview.path == str(comments)
    assert plain.read_bytes() == comments.read_bytes() == b"{}"
    monkeypatch.setenv("OPENCODE_CONFIG", str(plain))
    assert connection(inputs).path == str(plain)
    assert connection(project).state == "invalid"
    monkeypatch.setenv("OPENCODE_CONFIG_DIR", str(tmp_path))
    assert connection(inputs).state == "invalid"
    monkeypatch.setenv("OPENCODE_CONFIG_CONTENT", "private inline settings")
    assert connection(inputs).state == "invalid"
    assert "private inline settings" not in str(profile_environment())
    assert connection(inputs.model_copy(update={"config": str(comments)})).path == str(
        comments
    )


@pytest.mark.parametrize("client", ["cherry-studio", "warp", "openclaw"])
def test_manual_only(
    tmp_path: Path,
    local: ClientInput,
    monkeypatch: pytest.MonkeyPatch,
    smoke: Mock,
    client: str,
) -> None:
    path = tmp_path / "rich.json5"
    if client == "openclaw":
        monkeypatch.setenv("OPENCLAW_CONFIG_PATH", str(path))
        _ = path.write_text("{foo: 'do not print', number: 0xff}")
        path.chmod(0o600)
    before = {p: p.stat().st_mtime_ns for p in tmp_path.rglob("*")}
    monkeypatch.setenv("SSH_CONNECTION", "synthetic")
    request = local.model_copy(update={"client": client})
    assert connection(request).state == "invalid"
    smoke.assert_not_called()
    for action in ["connect", "disconnect"]:
        out = CliRunner().invoke(
            app,
            [action, client, "--apply", "--db", local.db, "--host", "local", "--json"],
        )
        assert out.exit_code == 0
        result = TypeAdapter(dict[str, object]).validate_json(out.stdout)
        assert result["schema_version"] == 1
        assert result["state"] == "manual"
        assert result["readable"]
        assert result["empty"]
        assert not result["backup"]
        assert "do not print" not in out.stdout
        assert isinstance(result["entry"], str)
        assert isinstance(result["notice"], str)
        assert isinstance(result["next_step"], str)
        if action == "connect":
            assert local.db in result["entry"]
            assert connect_probe.stable_entry().path in result["entry"]
            assert "provider" in result["notice"]
            if client == "openclaw":
                block = TypeAdapter(dict[str, object]).validate_json(result["entry"])
                assert block == {
                    "mcp": {
                        "servers": {
                            "health-bridge": {
                                "command": connect_probe.stable_entry().path,
                                "args": ["mcp", "start", "--db", local.db],
                            }
                        }
                    }
                }
                assert "top level" in result["next_step"]
                assert "mcp.servers" in result["next_step"]
                assert "Merge the snippet into mcp.servers" not in result["next_step"]
            if client == "cherry-studio":
                assert json.loads(result["entry"]) == {
                    "Name": "health-bridge",
                    "Command": connect_probe.stable_entry().path,
                    "Arguments": ["mcp", "start", "--db", local.db],
                }
        else:
            assert result["entry"] == ""
            assert "remove" in result["next_step"].lower()
    smoke.side_effect = OSError
    assert connection(request.model_copy(update={"host": "local"})).code == 1
    assert {p: p.stat().st_mtime_ns for p in tmp_path.rglob("*")} == before


@pytest.mark.parametrize(
    ("client", "relative"),
    [
        ("codex", ".codex/config.toml"),
        ("opencode", "opencode.json"),
        ("antigravity", ".agents/mcp_config.json"),
        ("pi", ".pi/mcp.json"),
        ("amp", ".amp/settings.json"),
    ],
)
def test_explicit_projects(
    tmp_path: Path, local: ClientInput, client: str, relative: str, smoke: Mock
) -> None:
    folder = tmp_path / "shared workspace"
    folder.mkdir(mode=0o700)
    selected = local.model_copy(
        update={"client": client, "scope": "project", "workspace": str(folder)}
    )
    plan = connection(selected)
    assert plan.path == str(folder / relative)
    assert "Do not commit" in plan.notice
    assert not list(folder.iterdir())
    assert apply(selected).state == "saved"
    assert connection(selected).state == "matching"
    assert apply(selected.model_copy(update={"disconnect": True})).state == "removed"
    smoke.assert_called_once()


def test_code_override_never_exposes_inline_settings(
    local: ClientInput, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("OPENCODE_CONFIG_CONTENT", "private override")
    result = connection(local.model_copy(update={"client": "opencode"}))
    assert result.state == "invalid"
    assert "--config" in result.message
    assert "private override" not in result.message
    assert profile_environment()["OPENCODE_CONFIG_CONTENT"] == "present"


@pytest.mark.parametrize("client", ["cherry-studio", "warp"])
def test_manual_clients_reject_paths(
    local: ClientInput, client: str, smoke: Mock
) -> None:
    request = local.model_copy(update={"client": client, "config": local.db})
    assert connection(request).state == "invalid"
    smoke.assert_not_called()
