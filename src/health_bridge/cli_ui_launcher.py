"""Launch only the adjacent, version-matched guided renderer."""

import contextlib
import hashlib
import json
import os
import re
import shutil
import subprocess  # nosec B404
import sys
from pathlib import Path
from typing import Final

from health_bridge import __version__
from health_bridge.cli_invocation import installed_command, setup_command
from health_bridge.cli_ui_protocol import (
    REVISION,
    ROOT_HINT,
    renderable_path,
    renderable_roots,
)

ASSETS: Final = Path(__file__).parent / "_clack"
MODULES: Final = (
    "health-bridge.mjs",
    "operations.mjs",
    "ui.mjs",
    "onboarding.mjs",
    "pairing.mjs",
    "clients.mjs",
)
PACKAGES: Final = {
    "@clack/core": ("1.0.1", "dist/index.mjs", "LICENSE"),
    "@clack/prompts": ("1.0.1", "dist/index.mjs", "LICENSE"),
    "picocolors": ("1.1.1", "picocolors.js", "LICENSE"),
    "sisteransi": ("1.0.5", "src/index.js", "license"),
}
FILES: Final = frozenset(MODULES) | {
    f"node_modules/{name}/{file}"
    for name, (_, main, notice) in PACKAGES.items()
    for file in ("package.json", main, notice)
}
NODE_MINIMUM: Final = 22


def manifest(root: Path) -> bytes:
    hashes = {
        name: hashlib.sha256((root / name).read_bytes()).hexdigest()
        for name in sorted(FILES)
    }
    metadata = {"version": __version__, "revision": REVISION, "files": hashes}
    return (json.dumps(metadata, sort_keys=True, indent=2) + "\n").encode()


def verify_assets(root: Path) -> None:
    expected = FILES | {"manifest.json"}
    if root.is_symlink():
        raise ValueError
    for path in root.rglob("*"):
        name = path.relative_to(root).as_posix()
        if path.is_symlink() or (
            not (path.is_file() and name in expected)
            and not (path.is_dir() and any(f.startswith(f"{name}/") for f in expected))
        ):
            raise ValueError
    # Exact canonical bytes reject duplicate fields and unknown metadata too.
    if (root / "manifest.json").read_bytes() != manifest(root):
        raise ValueError


def clean_environment() -> dict[str, str]:
    return {
        key: value
        for key, value in os.environ.items()
        if key
        in {
            "PATH",
            "HOME",
            "XDG_CONFIG_HOME",
            "TERM",
            "LANG",
            "LC_ALL",
            "LC_CTYPE",
            "NO_COLOR",
            "SSH_CONNECTION",
            "SSH_CLIENT",
            "SSH_TTY",
            "TMUX",
            "STY",
            "ZELLIJ",
            "DISPLAY",
            "WAYLAND_DISPLAY",
            "XDG_RUNTIME_DIR",
            "DBUS_SESSION_BUS_ADDRESS",
        }
    }


def probe(command: list[str], env: dict[str, str]) -> str:
    # Only absolute executables with fixed probe arguments, never shell input.
    result = subprocess.run(  # noqa: S603  # nosec B603
        command,
        check=True,
        capture_output=True,
        text=True,
        env=env,
        timeout=5,
        stdin=subprocess.DEVNULL,
    )
    return result.stdout.strip()


def verify_interpreter(env: dict[str, str]) -> None:
    # Preserve the venv executable even when it is a symlink.
    origin = probe(
        [
            sys.executable,
            "-I",
            "-B",
            "-c",
            "import health_bridge; print(health_bridge.__file__)",
        ],
        env,
    )
    if not Path(origin).samefile(ASSETS.parent / "__init__.py"):
        raise ValueError


class OldNodeError(ValueError):
    """A parsed release below the supported Node.js version."""


def find_node(env: dict[str, str]) -> str:
    node = shutil.which("node")
    if not node or not Path(node).is_absolute():
        raise ValueError
    node = str(Path(node).resolve(strict=True))
    version = probe([node, "--version"], env)
    match = re.fullmatch(r"v([0-9]{1,5})\.[0-9]{1,5}\.[0-9]{1,5}", version)
    if not match:
        raise ValueError
    if int(match[1]) < NODE_MINIMUM:
        raise OldNodeError(version[1:])
    return node


def _has_terminal(*, include_stderr: bool = True) -> bool:
    try:
        return all(
            stream is not None and not stream.closed and stream.isatty()
            for stream in (
                (sys.stdin, sys.stdout, sys.stderr)
                if include_stderr
                else (sys.stdin, sys.stdout)
            )
        )
    except (OSError, ValueError):
        return False


def _diagnostic(message: str) -> None:
    # Never leave a failed diagnostic buffered for a second flush at shutdown.
    with contextlib.suppress(OSError, ValueError):
        if sys.stderr is not None and not sys.stderr.closed:
            _ = os.write(sys.stderr.fileno(), f"{message}\n".encode())


def _node_hint(action: str, command: str, version: str = "") -> str:
    found = f" (found {version})" if version else ""
    title = "Guided setup" if action == "setup" else f"Interactive {action}"
    return (
        f"{title} needs Node.js {NODE_MINIMUM} or newer{found}. "
        f"Install Node {NODE_MINIMUM}+ and retry, or run '{command}' for options."
    )


def _assets_hint() -> str:
    source = Path(__file__).resolve().parents[1]
    if source.name == "src" and (source.parent / "scripts/stage-clack.py").is_file():
        return (
            "Stage the interactive CLI with "
            "npm --prefix node-cli ci --ignore-scripts --no-audit --no-fund "
            "&& uv run python scripts/stage-clack.py"
        )
    return "Reinstall Health Bridge to restore interactive setup."


def _without_ui(*, terminal: bool, optional: bool, action: str) -> int | None:
    if optional:
        return None
    if not terminal:
        _diagnostic(
            "Guided setup needs a terminal. Use health-bridge setup --help."
            if action == "setup"
            else f"Use a terminal or run health-bridge {action} --help."
        )
        return 2
    if action != "setup":
        _diagnostic(ROOT_HINT)
        return 2
    _diagnostic("Guided setup requires UTF-8 paths for HOME and XDG_CONFIG_HOME.")
    return 1


def launch(  # noqa: PLR0913, C901 - one isolated exec boundary for the public modes.
    *,
    doctor: bool = False,
    implicit: bool = False,
    db: Path | None = None,
    devices: str = "",
    device_id: str = "",
    clients: str = "",
    maintenance: str = "",
) -> int | None:
    action = (
        maintenance
        or clients
        or (
            "doctor"
            if doctor
            else "devices add"
            if devices == "add"
            else "devices"
            if devices
            else "setup"
        )
    )
    terminal = _has_terminal(include_stderr=not implicit)
    optional = bool(maintenance) or doctor or devices in {"devices", "remove"}
    if implicit and not terminal:
        message = (
            "Run health-bridge setup in an interactive terminal with Node.js 22+.\n"
            "For scripts, use health-bridge setup --receiver-url URL without Node.js."
        )
        _diagnostic(message)
        return 2
    if not terminal or not renderable_roots():
        return _without_ui(
            terminal=terminal,
            optional=optional,
            action=action,
        )
    env = clean_environment()
    message = "Cannot verify the installed CLI."
    try:
        target = str(db.absolute()) if db is not None else ""
        if target and not renderable_path(target):
            return None
        message = _assets_hint()
        verify_assets(ASSETS)
        message = "Run health-bridge from a stable, installed Python environment."
        resume = setup_command()
        command = installed_command(*action.split(), "--help")
        verify_interpreter(env)
        message = _node_hint(action, command)
        try:
            node = find_node(env)
        except OldNodeError as exc:
            message = _node_hint(action, command, str(exc))
            raise
        args = [
            node,
            str(ASSETS / MODULES[0]),
            sys.executable,
            __version__,
            command,
            resume,
        ]
        if clients:
            from health_bridge.connect_adapters import (  # noqa: PLC0415
                ABSOLUTE,
                ADAPTERS,
                MAX_PATH,
                profile_environment,
                profile_example,
            )

            env.update(profile_environment())
            args.extend(
                [
                    clients,
                    json.dumps(
                        {
                            "message": ABSOLUTE,
                            "examples": {k: profile_example(k) for k in ADAPTERS},
                            "limit": MAX_PATH,
                            "setup": resume,
                            "command": installed_command(clients),
                        }
                    ),
                ]
            )
        elif maintenance:
            args.extend([maintenance, ""])
        elif devices:
            if devices == "add":
                device_id = resume
                args[-1] = installed_command("devices", "add")
            args.extend([devices, target if devices == "devices" else device_id])
        elif doctor:
            args.extend(["doctor", target])
        # Replace the launcher so the foreground terminal has one signal owner.
        os.execve(  # noqa: S606  # nosec B606
            node,
            args,
            env,
        )
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        if optional:
            return None
        _diagnostic(message)
        return 1
