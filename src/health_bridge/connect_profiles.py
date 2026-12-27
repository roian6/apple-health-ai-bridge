"""Format-specific profile edits share a single guarded publication path."""

import json
from typing import Protocol

from health_bridge.connect_adapters import Adapter
from health_bridge.connect_json import Profile as JsonProfile
from health_bridge.connect_probe import Origin


class Document(Protocol):
    @property
    def entry(self) -> object: ...

    @property
    def descriptor(self) -> object: ...

    @property
    def created(self) -> int: ...

    def original(self) -> str: ...

    def insert(self, descriptor: dict[str, object]) -> bytes: ...

    def remove(self, *, created_group: int) -> bytes: ...


def parse(adapter: Adapter, data: bytes | None) -> Document:
    if adapter.format == "toml":
        from health_bridge.connect_toml import Profile as TomlProfile  # noqa: PLC0415

        return TomlProfile(data or b"", adapter.group)
    if adapter.format == "yaml":
        from health_bridge.connect_yaml import Profile as YamlProfile  # noqa: PLC0415

        return YamlProfile(data or b"", adapter.group)
    nested = adapter.format == "openclaw"
    return JsonProfile(
        b"{}\n" if data is None else data,
        ("mcp", "servers") if nested else adapter.group,
        jsonc=adapter.jsonc,
        openclaw=nested,
    )


def descriptor(client: str, adapter: Adapter, origin: Origin) -> dict[str, object]:
    base = origin.descriptor(typed=adapter.typed)
    if client == "opencode":
        return {
            "type": "local",
            "command": [
                origin.executable.path,
                "mcp",
                "start",
                "--db",
                origin.database.path,
            ],
            "enabled": True,
        }
    if client == "goose":
        return {
            "name": "Health Bridge",
            "type": "stdio",
            "cmd": base["command"],
            "args": base["args"],
            "enabled": True,
            "envs": {},
            "timeout": 300,
        }
    if client == "copilot-cli":
        return {**base, "type": "local", "env": {}, "tools": ["*"]}
    if client == "factory-droid":
        return {**base, "disabled": False}
    return base


def matches(value: object, expected: dict[str, object]) -> bool:
    # Distinguish booleans from integers in enabled, disabled and timeout fields.
    try:
        return json.dumps(value, sort_keys=True, allow_nan=False) == json.dumps(
            expected, sort_keys=True
        )
    except (ValueError, TypeError):
        return False


def manual_entry(client: str, origin: Origin) -> str:
    base = origin.descriptor(typed=False)
    entry: dict[str, object]
    if client == "cherry-studio":
        entry = {
            "Name": "health-bridge",
            "Command": base["command"],
            "Arguments": base["args"],
        }
    elif client == "openclaw":
        entry = {"mcp": {"servers": {"health-bridge": base}}}
    else:
        entry = {"mcpServers": {"health-bridge": base}}
    return json.dumps(entry, ensure_ascii=False)
