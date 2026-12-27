#!/usr/bin/env python3
"""Prepare the reviewed runtime subset after a locked, script-free npm ci."""

import hashlib
import json
import shutil
import tempfile
from pathlib import Path

from health_bridge.cli_ui_launcher import (
    ASSETS,
    FILES,
    MODULES,
    PACKAGES,
    manifest,
    verify_assets,
)

LOCK_VERSION = 3
SOURCE = Path(__file__).resolve().parents[1] / "node-cli"
EXCLUDED = {
    "@clack": ("CHANGELOG.md", "README.md", "dist/index.d.mts", "dist/index.mjs.map"),
    "picocolors": (
        "README.md",
        "picocolors.browser.js",
        "picocolors.d.ts",
        "types.d.ts",
    ),
    "sisteransi": ("readme.md", "src/sisteransi.d.ts"),
}
# Bind the extracted runtime bytes as well as npm's archive integrity checks.
DEPENDENCY_DIGEST = "1cc81301e3620d65e78ea6827503cd185c6950e36345fcc9a12e3514f6ca2d77"


def validate(source: Path) -> None:
    if any(
        path.is_symlink()
        for path in [source, source / "package.json", source / "package-lock.json"]
    ):
        raise ValueError
    project = json.loads((source / "package.json").read_bytes())
    if project.get("scripts") != {"test": "node --test *.test.mjs"}:
        raise ValueError
    expected = (
        FILES
        | {
            f"node_modules/{name}/{file}"
            for name in PACKAGES
            for file in EXCLUDED[name.split("/")[0]]
        }
        | {"node_modules/.package-lock.json"}
    )
    modules = source / "node_modules"
    for path in [modules, *modules.rglob("*"), *(source / name for name in MODULES)]:
        name = path.relative_to(source).as_posix()
        if path.is_symlink() or (
            not (path.is_file() and name in expected)
            and not (path.is_dir() and any(f.startswith(f"{name}/") for f in expected))
        ):
            msg = f"Unexpected dependency path: {name}"
            raise ValueError(msg)
    lock = json.loads((source / "package-lock.json").read_bytes())
    packages = lock["packages"]
    if lock["lockfileVersion"] != LOCK_VERSION or set(packages) != {
        "",
        *(f"node_modules/{name}" for name in PACKAGES),
    }:
        raise ValueError
    digest = hashlib.sha256()
    for name, (version, main, notice) in PACKAGES.items():
        root = modules / name
        package = json.loads((root / "package.json").read_bytes())
        locked = packages[f"node_modules/{name}"]
        if (
            package["name"] != name
            or package["version"] != version
            or locked["version"] != version
            or locked.get("hasInstallScript")
            or package["main"].removeprefix("./") != main
            or not (root / notice).read_bytes().strip()
            or {"preinstall", "install", "postinstall"}.intersection(
                package.get("scripts", {})
            )
        ):
            msg = f"Invalid locked dependency: {name}"
            raise ValueError(msg)
        for file in ("package.json", main, notice):
            digest.update(hashlib.sha256((root / file).read_bytes()).digest())
    if digest.hexdigest() != DEPENDENCY_DIGEST:
        msg = "Unexpected runtime bytes in locked dependencies"
        raise ValueError(msg)


def stage(source: Path, target: Path) -> None:
    validate(source)
    if target.is_symlink():
        raise ValueError
    with tempfile.TemporaryDirectory(dir=target.parent) as scratch:
        bundle = Path(scratch) / "_clack"
        for name in sorted(FILES):
            path = bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            _ = path.write_bytes((source / name).read_bytes())
        _ = (bundle / "manifest.json").write_bytes(manifest(bundle))
        verify_assets(bundle)
        if target.exists():
            shutil.rmtree(target)
        _ = bundle.rename(target)


if __name__ == "__main__":
    stage(SOURCE, ASSETS)
