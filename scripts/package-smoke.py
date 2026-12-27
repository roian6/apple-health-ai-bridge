#!/usr/bin/env python3
# ruff: noqa: T201,S603
"""Inspect and smoke-test built wheel/sdist release artifacts.

Run this only after the hash-constrained ``uv build`` command in
``.github/release/criteria.md``. The smoke installs the wheel in a
fresh environment so repository imports cannot hide missing package data.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sqlite3
import stat
import subprocess
import tarfile
import tempfile
import zipfile
from enum import StrEnum
from pathlib import Path, PurePosixPath
from typing import NoReturn, cast

from health_bridge.cli_ui_launcher import ASSETS, FILES, verify_assets

ROOT = Path(__file__).resolve().parents[1]
SOURCE_MIGRATIONS = ROOT / "src/health_bridge/storage/migrations"
SYNTHETIC_FIXTURE = ROOT / "fixtures/health_bridge_batch_v1.synthetic.json"
CRYPTO_IMPORT = (
    "from cryptography.hazmat.primitives.asymmetric import ed25519,x25519; "
    "from cryptography.hazmat.primitives.ciphers.aead import AESGCM"
)
QA_RUNTIME_IMPORTS = (
    "import health_bridge.mailbox_qa.device_operations; "
    "import health_bridge.mailbox_qa.parent_operations; "
    "import health_bridge.mailbox_qa.receiver_operations; "
    "import health_bridge.mailbox_qa.scenario_issuance"
)
FORBIDDEN_MEMBER_PARTS = {
    ".codegraph",
    ".coverage",
    ".git",
    ".hermes",
    ".public-release-denylist.local",
    ".tmp",
    ".venv",
    "__pycache__",
    "htmlcov",
}
FORBIDDEN_OUTPUT_MARKERS = (
    "bearer_token",
    "healthbridge://pair",
    "pairing_url",
)


class PackageSmokeError(RuntimeError):
    """Raised when a built release artifact fails a release invariant."""


class CryptoPlatformMarker(StrEnum):
    CURRENT = "current"
    SYNTHETIC_UNSUPPORTED = "synthetic-unsupported"


def fail(message: str) -> NoReturn:
    """Abort with one concise package-smoke failure."""
    raise PackageSmokeError(message)


def clean_subprocess_environment() -> dict[str, str]:
    """Return an environment that cannot import from the source checkout."""
    environment = dict(os.environ)
    _ = environment.pop("PYTHONPATH", None)
    _ = environment.pop("PYTHONHOME", None)
    return environment


def run(
    command: list[str], *, cwd: Path, legacy: bool = False
) -> subprocess.CompletedProcess[str]:
    """Run a fixed local command and surface bounded diagnostics on failure."""
    env = clean_subprocess_environment()
    if legacy:
        env = {
            "PATH": str(Path(command[0]).parent),
            "HOME": str(cwd),
            "LANG": "C.UTF-8",
        }
    result = subprocess.run(
        command,
        cwd=cwd,
        check=False,
        capture_output=True,
        text=True,
        env=env,
    )
    if result.returncode != 0:
        executable = Path(command[0]).name
        stderr = result.stderr.strip()[-2000:]
        fail(f"{executable} failed with exit {result.returncode}: {stderr}")
    return result


def artifact_members(path: Path) -> list[str]:
    """Return normalized member names from a wheel or source distribution."""
    if path.suffix == ".whl":
        with zipfile.ZipFile(path) as archive:
            members = archive.infolist()
            for member in members:
                member_type = stat.S_IFMT(member.external_attr >> 16)
                if member_type not in {0, stat.S_IFREG, stat.S_IFDIR}:
                    fail(f"{path.name} contains a non-regular archive member")
            return [member.filename for member in members]
    with tarfile.open(path) as archive:
        members = archive.getmembers()
        if any(not member.isfile() and not member.isdir() for member in members):
            fail(f"{path.name} contains a non-regular archive member")
        return [member.name for member in members]


def validate_member_paths(artifact: Path, members: list[str]) -> None:
    """Reject private/tool-state members and archive path traversal."""
    for member in members:
        member_path = PurePosixPath(member)
        if member_path.is_absolute() or ".." in member_path.parts:
            fail(f"{artifact.name} contains an unsafe archive path")
        blocked = FORBIDDEN_MEMBER_PARTS.intersection(member_path.parts)
        if blocked:
            blocked_text = ", ".join(sorted(blocked))
            prefix = f"{artifact.name} contains forbidden private/tool-state paths:"
            fail(f"{prefix} {blocked_text}")


def migration_names(members: list[str]) -> set[str]:
    """Return packaged SQL migration basenames."""
    return {
        PurePosixPath(member).name
        for member in members
        if "/storage/migrations/" in f"/{member}" and member.endswith(".sql")
    }


def select_artifacts(dist_dir: Path) -> tuple[Path, Path]:
    """Require exactly one wheel and one source distribution."""
    wheels = sorted(dist_dir.glob("*.whl"))
    sdists = sorted(dist_dir.glob("*.tar.gz"))
    if len(wheels) != 1 or len(sdists) != 1:
        required = "dist directory must contain exactly one wheel and one .tar.gz"
        artifact_kind = "source distribution"
        fail(f"{required} {artifact_kind}")
    return wheels[0], sdists[0]


def validate_artifacts(wheel: Path, sdist: Path) -> list[str]:
    """Inspect both artifacts and return expected migration IDs."""
    expected_files = sorted(
        path.name for path in SOURCE_MIGRATIONS.glob("[0-9][0-9][0-9]_*.sql")
    )
    if not expected_files:
        fail("no source migrations found")
    expected_set = set(expected_files)

    for artifact in (wheel, sdist):
        members = artifact_members(artifact)
        validate_member_paths(artifact, members)
        packaged = migration_names(members)
        if packaged != expected_set:
            missing = sorted(expected_set - packaged)
            unexpected = sorted(packaged - expected_set)
            detail = f"missing={missing}, unexpected={unexpected}"
            fail(f"{artifact.name} migration mismatch; {detail}")

    return [Path(name).stem for name in expected_files]


def check_renderer(wheel: Path, sdist: Path) -> None:
    """Rebuild without npm or network and compare all renderer bytes."""
    uv = shutil.which("uv")
    if not uv:
        fail("uv executable not found")
    verify_assets(ASSETS)
    expected = {
        name: (ASSETS / name).read_bytes() for name in FILES | {"manifest.json"}
    }
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        _ = run(
            [
                uv,
                "build",
                "--offline",
                "--wheel",
                "--build-constraints",
                str(ROOT / ".github/release/build-constraints.txt"),
                "--require-hashes",
                "--out-dir",
                folder,
                str(sdist),
            ],
            cwd=root,
        )
        for artifact in (wheel, root / wheel.name):
            with zipfile.ZipFile(artifact) as archive:
                prefix = "health_bridge/_clack/"
                names = [name for name in archive.namelist() if name.startswith(prefix)]
                if sorted(names) != sorted(prefix + name for name in expected):
                    fail("unexpected wheel renderer contents")
                if any(
                    archive.read(prefix + key) != value
                    for key, value in expected.items()
                ):
                    fail("wheel renderer differs from staging")
    with tarfile.open(sdist) as source:
        prefix = f"{sdist.name.removesuffix('.tar.gz')}/src/health_bridge/_clack/"
        items = [
            item for item in source if item.isfile() and item.name.startswith(prefix)
        ]
        if sorted(item.name for item in items) != sorted(
            prefix + key for key in expected
        ):
            fail("unexpected source renderer contents")
        for item in items:
            file = source.extractfile(item)
            if not file or file.read() != expected[item.name.removeprefix(prefix)]:
                fail("source renderer differs from staging")


def venv_executable(venv: Path, name: str) -> Path:
    """Resolve a virtual-environment executable on POSIX or Windows."""
    posix = venv / "bin" / name
    if posix.exists():
        return posix
    suffix = ".exe" if name in {"python", "health-bridge"} else ""
    return venv / "Scripts" / f"{name}{suffix}"


def verify_crypto_primitives(python: Path, *, cwd: Path) -> None:
    _ = run([str(python), "-c", CRYPTO_IMPORT], cwd=cwd)


def smoke_client_formats(cli: Path, database: Path) -> None:
    """Use only the installed console entry with a private HOME and no Node."""
    for client, name in (
        ("codex", "codex.toml"),
        ("hermes", "hermes.yaml"),
        ("opencode", "opencode.jsonc"),
        ("openclaw", "openclaw.json"),
        ("amp", "amp.json"),
        ("warp", ""),
        ("cherry-studio", ""),
    ):
        config = ["--config", str(database.parent / name)] if name else []
        for action, expected in (("connect", "saved"), ("disconnect", "removed")):
            result = run(
                [
                    str(cli),
                    action,
                    client,
                    *config,
                    "--db",
                    str(database),
                    "--apply",
                    "--json",
                ],
                cwd=database.parent,
                legacy=True,
            )
            view = json.loads(result.stdout)
            if view["schema_version"] != 1 or view["state"] != (
                expected if name else "manual"
            ):
                fail(f"unexpected installed {client} {action} result")


def verify_reinstall(uv: str, wheel: Path, venv: Path, home: Path) -> None:
    """Reinstall the actual wheel over a saved setup in this disposable venv."""
    python = venv_executable(venv, "python")
    cli = venv_executable(venv, "health-bridge")
    home.mkdir(mode=0o700)
    save = """
import os, secrets
from pathlib import Path
from health_bridge.cli_installation import (
    Installation, database_identity, executable_identity,
)
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.storage import initialize_database
db = Path.home() / "saved.sqlite"
with setup_transaction(db) as tx:
    initialize_database(db)
    tx.checkpoint(Installation(canonical_home=str(Path.home()), uid=os.getuid(),
        installation_id=secrets.token_hex(16), executable=executable_identity(),
        db_identity=database_identity(db), transport="direct", phase="saved"))
"""
    _ = run([str(python), "-I", "-c", save], cwd=home, legacy=True)

    def profile(action: str, expected: str) -> None:
        cmd = [str(cli), action, "claude-code", "--scope", "user", "--json", "--apply"]
        result = run(cmd, cwd=home, legacy=True)
        if json.loads(result.stdout)["state"] != expected:
            fail(f"unexpected {action} result across console replacement")

    profile("connect", "saved")
    # Keep the original inode allocated so the test cannot pass through reuse.
    with cli.open("rb") as original:
        _ = run(
            [
                uv,
                "pip",
                "install",
                "--python",
                str(python),
                "--reinstall",
                "--no-deps",
                str(wheel),
            ],
            cwd=home,
        )
        if os.path.samestat(os.fstat(original.fileno()), cli.stat()):
            fail("reinstall did not replace the console script")
    status = run([str(cli), "doctor", "--json"], cwd=home, legacy=True)
    if json.loads(status.stdout)["installation"] != "saved":
        fail("reinstall lost the saved receiver")
    profile("connect", "matching")
    profile("disconnect", "removed")


def smoke_installed_wheel(wheel: Path, expected_migrations: list[str]) -> None:
    """Install the wheel cleanly and run synthetic CLI/MCP checks."""
    uv = shutil.which("uv")
    if uv is None:
        fail("uv executable not found")

    with tempfile.TemporaryDirectory(prefix="health-bridge-package-smoke-") as temp:
        temp_root = Path(temp)
        venv = temp_root / "venv"
        _ = run([uv, "venv", str(venv)], cwd=temp_root)
        python = venv_executable(venv, "python")
        _ = run(
            [uv, "pip", "install", "--python", str(python), str(wheel)],
            cwd=temp_root,
        )
        verify_crypto_primitives(python, cwd=temp_root)
        _ = run([str(python), "-c", QA_RUNTIME_IMPORTS], cwd=temp_root)
        verify_reinstall(uv, wheel, venv, temp_root / "reinstall")
        cli = venv_executable(venv, "health-bridge")
        node = shutil.which("node")
        if not node:
            fail("Node.js required for package checks")
        second = temp_root / "second"
        _ = run([uv, "venv", str(second)], cwd=temp_root)
        _ = run(
            [
                uv,
                "pip",
                "install",
                "--python",
                str(venv_executable(second, "python")),
                str(wheel),
            ],
            cwd=temp_root,
        )
        upgraded = venv_executable(second, "health-bridge")
        _ = run(
            [
                node,
                str(ROOT / "node-cli/launcher.integration.mjs"),
                str(cli),
                str(upgraded),
            ],
            cwd=temp_root,
        )
        for args in (
            [],
            ["--version"],
            ["--help"],
            ["setup", "--help"],
            ["query", "--help"],
            ["receiver", "--help"],
            ["dev", "--help"],
        ):
            _ = run([str(cli), *args], cwd=temp_root, legacy=True)
        _ = run([str(cli), "mailbox", "helper", "--help"], cwd=temp_root, legacy=True)

        database = temp_root / "fresh.sqlite"
        _ = run([str(cli), "init", "--db", str(database)], cwd=temp_root, legacy=True)
        smoke_client_formats(cli, database)
        with sqlite3.connect(database) as connection:
            rows = cast(
                "list[tuple[str]]",
                connection.execute(
                    "select migration_id from schema_migrations order by migration_id"
                ).fetchall(),
            )
            applied = [row[0] for row in rows]
        if applied != expected_migrations:
            prefix = "installed wheel initialized unexpected migrations;"
            fail(f"{prefix} expected={expected_migrations}, applied={applied}")

        _ = run(
            [
                str(cli),
                "ingest-fixture",
                "--db",
                str(database),
                "--input",
                str(SYNTHETIC_FIXTURE),
            ],
            cwd=temp_root,
            legacy=True,
        )
        status = run(
            [str(cli), "status", "--db", str(database), "--markdown"],
            cwd=temp_root,
            legacy=True,
        ).stdout
        smoke = run(
            [str(cli), "mcp", "smoke", "--db", str(database)],
            cwd=temp_root,
            legacy=True,
        ).stdout
        if not status.strip():
            fail("installed wheel returned empty Markdown status")
        if any(marker in status for marker in FORBIDDEN_OUTPUT_MARKERS):
            fail("installed wheel status exposed a forbidden secret-shaped marker")
        raw_payload = cast("object", json.loads(smoke))
        if not isinstance(raw_payload, dict):
            fail("installed wheel MCP smoke returned an invalid root result")
        payload = cast("dict[str, object]", raw_payload)
        raw_context_result = payload.get("context_result", {})
        if not isinstance(raw_context_result, dict):
            fail("installed wheel MCP smoke returned an invalid context result")
        context_result = cast("dict[str, object]", raw_context_result)
        if context_result.get("forbidden_hits") != []:
            fail("installed wheel MCP smoke reported forbidden output")


def main() -> int:
    """Run release-artifact validation."""
    parser = argparse.ArgumentParser(description=__doc__)
    _ = parser.add_argument(
        "--dist-dir",
        type=Path,
        default=Path("dist"),
        help="Directory containing exactly one wheel and one .tar.gz sdist.",
    )
    _ = parser.add_argument(
        "--crypto-platform-marker",
        choices=tuple(marker.value for marker in CryptoPlatformMarker),
        default=CryptoPlatformMarker.CURRENT.value,
        help=argparse.SUPPRESS,
    )
    raw_args = cast("dict[str, object]", vars(parser.parse_args()))
    raw_crypto_platform_marker = raw_args.get("crypto_platform_marker")
    if not isinstance(raw_crypto_platform_marker, str):
        fail("--crypto-platform-marker must resolve to a supported marker")
    crypto_platform_marker = CryptoPlatformMarker(raw_crypto_platform_marker)
    match crypto_platform_marker:
        case CryptoPlatformMarker.CURRENT:
            pass
        case CryptoPlatformMarker.SYNTHETIC_UNSUPPORTED:
            reason = "cryptography dependency unavailable"
            platform = "synthetic unsupported platform"
            fail(f"{reason} for {platform}; package startup blocked")
    raw_dist_dir = raw_args.get("dist_dir")
    if not isinstance(raw_dist_dir, Path):
        fail("--dist-dir must resolve to a path")
    dist_dir = raw_dist_dir.resolve()
    if not dist_dir.is_dir():
        fail(f"distribution directory does not exist: {dist_dir}")

    wheel, sdist = select_artifacts(dist_dir)
    expected_migrations = validate_artifacts(wheel, sdist)
    check_renderer(wheel, sdist)
    smoke_installed_wheel(wheel, expected_migrations)
    artifact_checks = (
        "wheel/sdist, offline rebuild, guided PTY and Node-free install checks"
    )
    runtime_checks = (
        "cryptography primitives, QA runtime imports, synthetic status, and MCP smoke"
    )
    print(f"PASS: {artifact_checks}, {runtime_checks}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
