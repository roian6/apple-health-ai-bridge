"""Verify the installed entry and exercise only the generated local stdio target."""

import json
import shlex
import subprocess  # nosec B404
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from pydantic import BaseModel

from health_bridge.cli_installation import (
    FileIdentity,
    database_identity,
    executable_identity,
)
from health_bridge.cli_invocation import installed_command
from health_bridge.status import BridgeStatusSnapshot
from health_bridge.storage._query_database import connect_query_database

# The generated argv is processed by the real entry point in isolated Python.
# Never interpret a command or environment supplied by the client profile.
_DRIVER: Final = """
import sys
from pathlib import Path
import health_bridge.cli as cli
from health_bridge.storage._query_database import connect_query_database
if not Path(cli.__file__).samefile(sys.argv[1]):
    sys.exit(1)
sys.argv=sys.argv[2:]
with connect_query_database(Path(sys.argv[-1]), existing_only=True):
    cli.run()
"""
_CALL: Final = json.dumps(
    {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"name": "get_bridge_status", "arguments": {}},
    }
).encode()


class _Response(BaseModel):
    result: dict[str, list[dict[str, str]]]


def stable_entry() -> FileIdentity:
    # Shared verification checks the interpreter, entry point and RECORD digest.
    identity = executable_identity()
    entry = Path(identity.path)
    if (
        shlex.split(installed_command(absolute=True)) != [str(entry)]
        or Path(sys.executable).parent != entry.parent
        or not Path(sys.executable).name.startswith("python")
        or any(
            part in {"uvx", "_npx", "pip-build-env", "node_modules"}
            for part in entry.parts
        )
    ):
        raise ValueError
    if identity != executable_identity():
        raise ValueError
    return identity


@dataclass(frozen=True, slots=True)
class Origin:
    executable: FileIdentity
    database: FileIdentity

    @classmethod
    def observe(cls, db: Path) -> "Origin":
        if db.resolve(strict=True) != db:
            raise ValueError
        identity = database_identity(db)
        with connect_query_database(db, existing_only=True):
            if identity != database_identity(db):
                raise ValueError
        return cls(stable_entry(), identity)

    def descriptor(self, *, typed: bool) -> dict[str, object]:
        entry: dict[str, object] = {
            "command": self.executable.path,
            "args": ["mcp", "start", "--db", self.database.path],
        }
        if typed:
            entry["type"] = "stdio"
        return entry

    def verify(self) -> None:
        if self.executable != stable_entry() or self.database != database_identity(
            Path(self.database.path)
        ):
            raise ValueError


def smoke(origin: Origin) -> bool:
    """Return whether the store is empty. Discard all tool payloads."""
    origin.verify()
    result = subprocess.run(  # noqa: S603  # nosec B603
        [
            sys.executable,
            "-I",
            "-B",
            "-c",
            _DRIVER,
            str(Path(__file__).with_name("cli.py")),
            origin.executable.path,
            "mcp",
            "start",
            "--db",
            origin.database.path,
        ],
        shell=False,
        check=True,
        input=_CALL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        cwd="/",
        timeout=12,
        env={"HOME": str(Path.home()), "LANG": "C.UTF-8"},
    )
    origin.verify()
    response = _Response.model_validate_json(result.stdout)
    status = BridgeStatusSnapshot.model_validate_json(
        response.result["content"][0]["text"]
    )
    return not any(
        status.counts[key] for key in ("samples", "workouts", "sleep_sessions")
    )
