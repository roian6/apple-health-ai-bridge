"""Explicit local stdio targets. No vendor commands or profile discovery."""

import os
import re
import socket
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Final, Literal

from health_bridge.cli_installation import config_directory, home_directory, present
from health_bridge.cli_ui_protocol import ClientInput, renderable_path

PATH_RULE: Final = (
    r"^/(?!/)(?!.*(?:^|/)\.\.(?:/|$))(?!\.\.(?:/|$))[^\x00-\x1f\x7f-\x9f]*$"
)
MAX_PATH: Final = 4095
ABSOLUTE: Final = "Use an absolute path, for example /work/health.sqlite."
DIRECTORY: Final = "Use an absolute directory path, for example /work/my-project."
PROVIDER: Final = """The app can read synced records.
Read-only prevents changes to Apple Health.
Its AI model provider may process answers.""".replace("\n", " ")
LOCAL: Final = """Local stdio runs on the computer storing the database.
A remote laptop or cloud agent cannot use these paths.""".replace("\n", " ")
PROJECT: Final = "Do not commit private local paths to a shared project."


class SelectionError(ValueError):
    """Human guidance for incomplete or invalid profile selections."""


@dataclass(frozen=True, slots=True)
class Adapter:
    name: str
    next_step: str
    project: str = ""
    user: str = ""
    group: str = "mcpServers"
    jsonc: bool = False
    typed: bool = False
    format: Literal["json", "toml", "yaml", "openclaw", "gui"] = "json"

    @property
    def suffixes(self) -> tuple[str, ...]:
        if self.format == "toml":
            return (".toml",)
        if self.format == "yaml":
            return (".yaml", ".yml")
        if self.format == "openclaw":
            return (".json", ".jsonc", ".json5")
        return (".json", ".jsonc") if self.jsonc else (".json",)


ADAPTERS: Final = {
    "claude-desktop": Adapter(
        "Claude Desktop", "Fully quit Claude Desktop (Cmd+Q on Mac), then reopen it."
    ),
    "claude-code": Adapter(
        "Claude Code",
        "Start a new Claude Code session and review the server trust prompt.",
        project=".mcp.json",
        user=".claude.json",
        typed=True,
    ),
    "cursor": Adapter(
        "Grok Build (Cursor)",
        "Reload the local Agents Window and check its MCP settings.",
        project=".cursor/mcp.json",
        user=".cursor/mcp.json",
        jsonc=True,
    ),
    "vscode": Adapter(
        "VS Code",
        "Reload the window. Review trust and start health-bridge in MCP: List Servers.",
        project=".vscode/mcp.json",
        group="servers",
        jsonc=True,
        typed=True,
    ),
    "codex": Adapter(
        "Codex CLI",
        "Start a new Codex session and inspect /mcp.",
        user=".codex/config.toml",
        project=".codex/config.toml",
        group="mcp_servers",
        format="toml",
    ),
    "chatgpt-desktop": Adapter(
        "ChatGPT Desktop",
        (
            "Open Settings > MCP servers in ChatGPT Desktop, select "
            "Restart, and inspect /mcp."
        ),
        user=".codex/config.toml",
        group="mcp_servers",
        format="toml",
    ),
    "hermes": Adapter(
        "Hermes Agent",
        "Reload MCP in your active Hermes session and inspect its tools.",
        user=".hermes/config.yaml",
        group="mcp_servers",
        format="yaml",
    ),
    "goose": Adapter(
        "Goose",
        "Restart Goose and verify Health Bridge is enabled under Extensions.",
        user=".config/goose/config.yaml",
        group="extensions",
        format="yaml",
    ),
    "opencode": Adapter(
        "OpenCode",
        "Start a local OpenCode session and run opencode mcp list.",
        user=".config/opencode/opencode.json",
        project="opencode.json",
        group="mcp",
        jsonc=True,
    ),
    "openclaw": Adapter(
        "OpenClaw",
        "Reload your active OpenClaw gateway/session and verify the MCP connection.",
        user=".openclaw/openclaw.json",
        group="mcp",
        jsonc=True,
        format="openclaw",
    ),
    "antigravity": Adapter(
        "Antigravity CLI",
        "Restart your Antigravity CLI session and review MCP trust.",
        user=".gemini/config/mcp_config.json",
        project=".agents/mcp_config.json",
    ),
    "copilot-cli": Adapter(
        "GitHub Copilot CLI",
        "Open a local Copilot CLI session and run /mcp show health-bridge.",
        user=".copilot/mcp-config.json",
    ),
    "pi": Adapter(
        "Pi",
        "Run /reload in Pi, then inspect connections with /mcp or pi mcp list.",
        user=".pi/agent/mcp.json",
        project=".pi/mcp.json",
    ),
    "amp": Adapter(
        "Amp",
        "Start a local Amp session and run amp mcp doctor.",
        user=".config/amp/settings.json",
        project=".amp/settings.json",
        group="amp.mcpServers",
    ),
    "factory-droid": Adapter(
        "Factory Droid",
        "In a local Droid session, inspect /mcp or run droid mcp list.",
        user=".factory/mcp.json",
        typed=True,
    ),
    "lm-studio": Adapter(
        "LM Studio",
        (
            "Save in LM Studio, inspect the server tools, and select a "
            "model that supports tool use."
        ),
        user=".lmstudio/mcp.json",
    ),
    "cherry-studio": Adapter(
        "Cherry Studio",
        (
            "Open Settings > MCP > MCP Servers > Add. Choose local "
            "stdio and enter each argument separately. Enable the "
            "server, then bind it under Work > Agent > Edit > MCP."
        ),
        format="gui",
    ),
    "warp": Adapter(
        "Warp",
        (
            "Open Settings > Agents > MCP servers > Add. Paste the "
            "JSON, save, start the server and use a local agent."
        ),
        format="gui",
    ),
}


def profile_example(client: str) -> str:
    adapter = ADAPTERS.get(client)
    if client == "vscode":
        return "/work/.vscode/mcp.json"
    if client == "claude-desktop":
        return "/work/claude_desktop_config.json"
    name = Path(adapter.user).name if adapter else ""
    return "/work/" + (name or "mcp.json")


def validate_path(value: str, *, client: str = "", workspace: bool = False) -> Path:
    if (
        not renderable_path(value)
        or not re.fullmatch(PATH_RULE, value)
        or ".." in Path(value).parts
        or len(os.fsencode(value)) > MAX_PATH
    ):
        if workspace:
            raise SelectionError(DIRECTORY)
        if client:
            message = f"Use an absolute path, for example {profile_example(client)}."
            raise SelectionError(message)
        raise SelectionError(ABSOLUTE)
    return Path(value)


def host_name() -> str:
    name = socket.gethostname()
    if not name or not name.isprintable():
        raise ValueError
    return name


def confirm_host(host: str) -> str:
    here = host_name()
    ssh = any(os.getenv(k) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"))
    if host not in ("local", here) and (host or ssh):
        msg = "Use --host local only if the AI app runs on this computer."
        raise SelectionError(msg)
    return here


_CLIENT_PATHS: Final = (
    "CODEX_HOME",
    "HERMES_HOME",
    "OPENCODE_CONFIG",
    "OPENCODE_CONFIG_DIR",
    "OPENCLAW_CONFIG_PATH",
    "OPENCLAW_STATE_DIR",
)
_OPENCODE_HINT: Final = (
    "Multiple OpenCode settings may apply. Select the effective "
    "file with --config PATH."
)


def profile_environment() -> dict[str, str]:
    """Pass path overrides to the renderer without forwarding inline settings."""
    result = {
        key: value if renderable_path(value) else ""
        for key in _CLIENT_PATHS
        if (value := os.getenv(key)) is not None
    }
    if "OPENCODE_CONFIG_CONTENT" in os.environ:
        result["OPENCODE_CONFIG_CONTENT"] = "present"
    return result


def _override(name: str) -> Path | None:
    if name not in os.environ:
        return None
    try:
        return validate_path(os.environ[name])
    except SelectionError as exc:
        msg = f"Set {name} to a printable absolute path or pass --config PATH."
        raise SelectionError(msg) from exc


def _opencode(workspace: Path | None) -> Path:
    exact = _override("OPENCODE_CONFIG")
    directory = _override("OPENCODE_CONFIG_DIR")
    if (
        "OPENCODE_CONFIG_CONTENT" in os.environ
        or sum(bool(x) for x in (workspace, exact, directory)) > 1
    ):
        raise SelectionError(_OPENCODE_HINT)
    if exact:
        return exact
    folder = workspace or directory or config_directory().parent / "opencode"
    plain, commented = folder / "opencode.json", folder / "opencode.jsonc"
    if present(commented):
        if present(plain):
            msg = (
                "Multiple OpenCode files: opencode.json and opencode.jsonc. "
                "Select the effective file with --config PATH."
            )
            raise SelectionError(msg)
        return commented
    return plain


def _user_path(client: str, adapter: Adapter) -> Path:
    home = home_directory()
    if client == "opencode":
        return _opencode(None)
    if client == "openclaw":
        return (
            _override("OPENCLAW_CONFIG_PATH")
            or (_override("OPENCLAW_STATE_DIR") or home / ".openclaw") / "openclaw.json"
        )
    if client in {"codex", "chatgpt-desktop"}:
        return (_override("CODEX_HOME") or home / ".codex") / "config.toml"
    if client == "hermes":
        return (_override("HERMES_HOME") or home / ".hermes") / "config.yaml"
    return home / adapter.user


def _file(inputs: ClientInput, adapter: Adapter) -> Path:
    if inputs.workspace:
        folder = validate_path(inputs.workspace, workspace=True)
        if (
            inputs.config
            or inputs.scope == "user"
            or not adapter.project
            or not folder.is_dir()
        ):
            msg = "Choose one existing workspace for project scope."
            raise SelectionError(msg)
        return (
            _opencode(folder)
            if inputs.client == "opencode"
            else folder / adapter.project
        )
    if inputs.scope == "project":
        msg = "Select a project directory with --workspace PATH."
        raise SelectionError(msg)
    if inputs.config:
        return validate_path(inputs.config, client=inputs.client)
    if inputs.client == "claude-desktop" and sys.platform == "darwin":
        return (
            home_directory()
            / "Library/Application Support/Claude/claude_desktop_config.json"
        )
    if not adapter.user:
        msg = "Select the exact local user profile with --config PATH."
        raise SelectionError(msg)
    if not inputs.scope and inputs.client in {"claude-code", "cursor", "antigravity"}:
        msg = "Choose --scope user, --config PATH or --workspace PATH."
        raise SelectionError(msg)
    return _user_path(inputs.client, adapter)


def target(inputs: ClientInput) -> tuple[Adapter, Path | None]:
    adapter = ADAPTERS.get(inputs.client)
    if not adapter:
        msg = "Choose a supported client ID. See --help for the list."
        raise SelectionError(msg)
    if adapter.format == "gui":
        if inputs.workspace or inputs.config or inputs.scope == "project":
            msg = "This client uses manual app settings. Omit the profile path."
            raise SelectionError(msg)
        return adapter, None
    path = validate_path(str(_file(inputs, adapter)))
    if path.suffix not in adapter.suffixes or path.is_relative_to(config_directory()):
        msg = f"Select the app's configuration file ({', '.join(adapter.suffixes)})."
        raise SelectionError(msg)
    return adapter, path
