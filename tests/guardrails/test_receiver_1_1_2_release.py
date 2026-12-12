from __future__ import annotations

import json
import plistlib
import re
import tomllib
from pathlib import Path
from typing import cast

from pydantic import BaseModel

from health_bridge import __version__

ROOT = Path(__file__).parents[2]


class LockedPackage(BaseModel):
    name: str
    version: str


class ProjectLock(BaseModel):
    package: list[LockedPackage]


def test_current_receiver_matches_component_sources_and_release_assets() -> None:
    with (ROOT / "pyproject.toml").open("rb") as handle:
        project = cast("dict[str, object]", tomllib.load(handle)["project"])
    component_versions = cast(
        "dict[str, object]",
        json.loads((ROOT / "component-versions.json").read_text()),
    )
    receiver = cast("dict[str, object]", component_versions["receiver_cli"])
    ios = cast("dict[str, object]", component_versions["ios_companion"])
    server = cast("dict[str, object]", json.loads((ROOT / "server.json").read_text()))
    package_init = (ROOT / "src/health_bridge/__init__.py").read_text()
    helper_info = cast(
        "dict[str, object]",
        plistlib.loads(
            (ROOT / "macos/HealthBridgeMailboxAckPublisher/Info.plist").read_bytes()
        ),
    )
    ios_project = (
        ROOT
        / "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
    ).read_text()

    assert project["version"] == __version__
    assert f'__version__: Final = "{__version__}"' in package_init
    assert server["version"] == __version__
    assert receiver == {
        "release_tag": f"receiver-v{__version__}",
        "version": __version__,
    }
    assert component_versions["release_scope"] in ("receiver", "coordinated", "ios")
    assert helper_info["CFBundleShortVersionString"] == __version__
    assert helper_info["CFBundleVersion"] == "1"
    assert ios_project.count(f"MARKETING_VERSION = {ios['marketing_version']};") == 2
    assert ios_project.count(f"CURRENT_PROJECT_VERSION = {ios['build']};") == 2
    notes = (ROOT / f".github/release/notes-receiver-v{__version__}.md").read_text(
        encoding="utf-8"
    )
    if component_versions["release_scope"] != "ios":
        assert f"{ios['marketing_version']} ({ios['build']})" in notes
        batch = cast("dict[str, object]", component_versions["batch_protocol"])
        assert f"{batch['schema_id']} ({batch['version']})" in notes
    assert f"@receiver-v{__version__}" in notes
    assert set(re.findall(r"^- `([^`]+)`[.;]?", notes, re.MULTILINE)) == {
        f"apple_health_ai_bridge-{__version__}-py3-none-any.whl",
        f"apple_health_ai_bridge-{__version__}.tar.gz",
        "release-metadata.json",
        "receiver-build-provenance.intoto.jsonl",
        f"HealthBridgeMailboxAckPublisher-{__version__}.zip",
        f"HealthBridgeMailboxAckPublisher-{__version__}.manifest.json",
        "SHA256SUMS",
        "receiver-final-provenance.intoto.jsonl",
    }


def test_current_receiver_lock_matches_project_version() -> None:
    lock = ProjectLock.model_validate(tomllib.loads((ROOT / "uv.lock").read_text()))
    project = LockedPackage.model_validate(
        tomllib.loads((ROOT / "pyproject.toml").read_text())["project"]
    )

    packages = [package for package in lock.package if package.name == project.name]

    assert len(packages) == 1
    assert packages[0].version == project.version == __version__


def test_receiver_1_1_1_release_notes_are_receiver_only_and_helper_bound() -> None:
    notes_path = ROOT / ".github/release/notes-receiver-v1.1.1.md"

    assert notes_path.is_file()
    notes = notes_path.read_text(encoding="utf-8")
    for marker in (
        "Receiver/CLI 1.1.1",
        "Receiver-only release",
        "Compatible iOS Companion: `1.1.0 (39)`",
        "Compatible Batch Protocol: `health_bridge.batch.v1 (1.0.0)`",
        "No TestFlight update is required",
        "@receiver-v1.1.1",
        "HealthBridgeMailboxAckPublisher-1.1.1.zip",
        "HealthBridgeMailboxAckPublisher-1.1.1.manifest.json",
        "Developer ID",
        "notarized",
        "Gatekeeper",
    ):
        assert marker in notes
    assert (ROOT / ".github/release/notes-receiver-v1.1.0.md").is_file()
