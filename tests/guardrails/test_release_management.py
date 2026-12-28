import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING, ClassVar, Literal, cast

import pytest
from pydantic import BaseModel, ConfigDict, JsonValue, TypeAdapter
from ruamel.yaml import YAML

from health_bridge import __version__
from health_bridge.mcp.types import JsonObject, required_list, required_object
from tests.guardrails.release_cli import run_release_tool as _run_release_tool
from tests.guardrails.test_release_recovery import recovery_transport

if TYPE_CHECKING:
    from tests.guardrails.test_ci_workflows import YamlLoader

ROOT = Path(__file__).parents[2]
LATEST_RELEASE = "https://github.com/roian6/apple-health-ai-bridge/releases/latest"
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
RELEASE_NOTES = ROOT / ".github/release/notes-receiver-v1.1.1.md"
HISTORICAL_V101_RELEASE_NOTES = ROOT / ".github/release/notes-v1.0.1.md"
COMPONENT_VERSIONS = ROOT / "component-versions.json"
XCODE_PROJECT = (
    ROOT / "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
)


def test_candidate_notes_selection_uses_planned_tag_on_main(
    tmp_path: Path,
) -> None:
    notes = b"# Synthetic Receiver release\n\nExact candidate notes.\n"
    notes_directory = tmp_path / ".github/release"
    notes_directory.mkdir(parents=True)
    _ = (notes_directory / "notes-receiver-v9.0.1.md").write_bytes(notes)
    (tmp_path / "dist").mkdir()
    commands = [
        line.strip()
        for line in RELEASE_WORKFLOW.read_text(encoding="utf-8").splitlines()
        if line.strip().startswith("cp ")
        and line.strip().endswith("dist/release-notes.md")
    ]
    assert len(commands) == 1
    result = subprocess.run(
        ["bash", "-euc", commands[0]],
        cwd=tmp_path,
        env={
            **os.environ,
            "GITHUB_REF_NAME": "main",
            "RELEASE_TAG": "receiver-v9.0.1",
        },
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert (tmp_path / "dist/release-notes.md").read_bytes() == notes


def _current_ios_setting(key: str) -> str:
    values: set[str] = set()
    for line in XCODE_PROJECT.read_text(encoding="utf-8").splitlines():
        name, separator, value = line.partition("=")
        if separator and name.strip() == key:
            values.add(value.strip().removesuffix(";").strip())
    assert len(values) == 1
    return values.pop()


def test_current_ios_setting_matches_only_exact_assignments(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = tmp_path / "project.pbxproj"
    monkeypatch.setattr(sys.modules[__name__], "XCODE_PROJECT", project)
    lines = (
        "OLD_MARKETING_VERSION = 1.2.1;\n"
        "\tMARKETING_VERSION = 1.2.2;\n"
        "    MARKETING_VERSION\t= 1.2.2;  \n"
    )
    _ = project.write_text(lines, encoding="utf-8")
    assert _current_ios_setting("MARKETING_VERSION") == "1.2.2"
    _ = project.write_text(lines + "MARKETING_VERSION = 1.2.3;\n", encoding="utf-8")
    with pytest.raises(AssertionError):
        _ = _current_ios_setting("MARKETING_VERSION")


class ValidateOutput(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", strict=True)

    batch_schema_id: str
    batch_version: str
    ios_build: str
    ios_marketing_version: str
    project_version: str
    release_scope: Literal["receiver", "ios", "coordinated"]
    tag: str


class ArtifactOutput(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", strict=True)

    bytes: int
    filename: str
    sha256: str


class PythonReleaseOutput(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", strict=True)

    artifacts: list[ArtifactOutput]
    package: Literal["apple-health-ai-bridge"]
    requires_python: Literal[">=3.11"]
    version: Literal["1.1.1"]


class ReleaseMetadataOutput(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", strict=True)

    schema_id: Literal["health_bridge.release.v3"]
    release_scope: Literal["receiver"]
    release_version: Literal["1.1.1"]
    git: dict[str, str]
    ios: dict[str, str]
    batch_contract: dict[str, str]
    python: PythonReleaseOutput
    macos_mailbox_ack_helper: dict[str, object]


def _packet_verify_args(
    *, repo: Path, dist: Path, tag_object: str, commit: str, tree: str
) -> tuple[str, ...]:
    return (
        "verify-packet",
        "--repo",
        str(repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        tag_object,
        "--commit",
        commit,
        "--tree",
        tree,
    )


def _checksum_args(*, repo: Path, dist: Path, output: Path) -> tuple[str, ...]:
    return (
        "checksums",
        "--repo",
        str(repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
        "--output",
        str(output),
    )


def _create_manifest_fixture(repo: Path, dist: Path) -> Path:
    dist.mkdir(parents=True, exist_ok=True)
    _ = (dist / "apple_health_ai_bridge-1.1.1-py3-none-any.whl").write_bytes(
        b"wheel fixture\n"
    )
    _ = (dist / "apple_health_ai_bridge-1.1.1.tar.gz").write_bytes(b"sdist fixture\n")
    metadata = dist / "release-metadata.json"
    completed = _run_release_tool(
        "manifest",
        "--repo",
        str(repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
        "--output",
        str(metadata),
    )
    assert completed.returncode == 0, completed.stderr
    return metadata


def _write_version_fixture(
    repo: Path,
    *,
    receiver_version: str,
    release_tag: str,
    index_receiver_version: str | None = None,
    ios_marketing_version: str = "1.0.0",
) -> None:
    xcode_project = repo / XCODE_PROJECT.relative_to(ROOT)
    xcode_project.parent.mkdir(parents=True)
    _ = xcode_project.write_text(
        (
            f"MARKETING_VERSION = {ios_marketing_version};\n"
            "CURRENT_PROJECT_VERSION = 15;\n"
        ),
        encoding="utf-8",
    )
    _ = (repo / "pyproject.toml").write_text(
        (f'[project]\nversion = "{receiver_version}"\nrequires-python = ">=3.11"\n'),
        encoding="utf-8",
    )
    fixture = repo / "fixtures/health_bridge_batch_v1.synthetic.json"
    fixture.parent.mkdir(parents=True)
    _ = fixture.write_text(
        json.dumps(
            {
                "schema_id": "health_bridge.batch.v1",
                "schema_version": "1.0.0",
            }
        ),
        encoding="utf-8",
    )
    notes = repo / ".github/release" / f"notes-{release_tag}.md"
    notes.parent.mkdir(parents=True)
    if release_tag.startswith("receiver-v"):
        note_lines = (
            f"# {release_tag}",
            f"@{release_tag}",
            "Receiver-only release",
            f"Compatible iOS Companion: `{ios_marketing_version} (15)`",
            "Compatible Batch Protocol: `health_bridge.batch.v1 (1.0.0)`",
            "No TestFlight update is required",
        )
    else:
        note_lines = (
            f"# {release_tag}",
            f"@{release_tag}",
            "Receiver-only release",
            f"Compatible iOS companion: `{ios_marketing_version} (15)`",
            "No TestFlight update is required",
        )
    _ = notes.write_text("\n".join(note_lines) + "\n", encoding="utf-8")
    _ = (repo / COMPONENT_VERSIONS.relative_to(ROOT)).write_text(
        json.dumps(
            {
                "batch_protocol": {
                    "schema_id": "health_bridge.batch.v1",
                    "version": "1.0.0",
                },
                "ios_companion": {
                    "build": "15",
                    "marketing_version": ios_marketing_version,
                },
                "receiver_cli": {
                    "release_tag": release_tag,
                    "version": index_receiver_version or receiver_version,
                },
                "release_scope": "receiver",
                "schema_id": "health_bridge.component_versions.v1",
            },
            indent=2,
            sort_keys=True,
        )
        + "\n",
        encoding="utf-8",
    )


def _mutate_release_metadata(payload: dict[str, object], mutation: str) -> None:
    if mutation == "wrong-schema":
        payload["schema_id"] = "health_bridge.release.untrusted"
    elif mutation == "missing-schema":
        _ = payload.pop("schema_id")
    elif mutation == "wrong-scope":
        payload["release_scope"] = "coordinated"
    elif mutation == "missing-scope":
        _ = payload.pop("release_scope")
    elif mutation in {"wrong-git-commit", "missing-git-commit", "extra-git-field"}:
        git_value = payload.get("git")
        assert isinstance(git_value, dict)
        git = cast("dict[str, object]", git_value)
        if mutation == "wrong-git-commit":
            git["commit"] = "4" * 40
        elif mutation == "missing-git-commit":
            _ = git.pop("commit")
        else:
            git["unexpected"] = "5" * 40
    else:
        payload["unexpected"] = True


def _current_release_target() -> tuple[str, str]:
    index = TypeAdapter(dict[str, JsonValue]).validate_json(
        COMPONENT_VERSIONS.read_bytes()
    )
    scope = index["release_scope"]
    assert isinstance(scope, str)
    if scope == "ios":
        version = _current_ios_setting("MARKETING_VERSION")
        build = _current_ios_setting("CURRENT_PROJECT_VERSION")
        return scope, f"ios-v{version}-build.{build}"
    assert scope in ("receiver", "coordinated")
    return scope, f"receiver-v{__version__}"


def test_release_validate_accepts_exact_component_scoped_project_version() -> None:
    scope, tag = _current_release_target()
    completed = _run_release_tool(
        "validate",
        "--repo",
        str(ROOT),
        "--tag",
        tag,
    )

    assert completed.returncode == 0, completed.stderr
    output = ValidateOutput.model_validate_json(completed.stdout)
    assert output.model_dump() == {
        "batch_schema_id": "health_bridge.batch.v1",
        "batch_version": "1.0.0",
        "ios_build": _current_ios_setting("CURRENT_PROJECT_VERSION"),
        "ios_marketing_version": _current_ios_setting("MARKETING_VERSION"),
        "project_version": __version__,
        "release_scope": scope,
        "tag": tag,
    }


@pytest.mark.parametrize(
    ("tag", "version", "title", "prerelease"),
    [
        ("v1.0.0", "1.0.0", "v1.0.0", False),
        ("v1.0.1", "1.0.1", "v1.0.1", False),
        ("receiver-v1.0.2", "1.0.2", "receiver-v1.0.2", False),
        ("receiver-v0.3.4", "0.3.4", "receiver-v0.3.4", True),
        ("receiver-v0.9.0", "0.9.0", "receiver-v0.9.0", True),
        ("receiver-v1.1.2", "1.1.2", "receiver-v1.1.2", False),
        ("receiver-v1.1.3", "1.1.3", "receiver-v1.1.3", False),
        ("receiver-v1.1.4", "1.1.4", "Receiver/CLI 1.1.4", False),
        ("receiver-v1.2.0", "1.2.0", "Receiver/CLI 1.2.0", False),
        ("receiver-v1.2.1", "1.2.1", "Receiver/CLI 1.2.1", False),
        ("receiver-v2.0.0", "2.0.0", "Receiver/CLI 2.0.0", False),
    ],
)
def test_tag_info_derives_exact_release_title(
    tag: str, version: str, title: str, prerelease: bool
) -> None:
    completed = _run_release_tool("tag-info", "--tag", tag)

    assert completed.returncode == 0, completed.stderr
    assert json.loads(completed.stdout) == {
        "tag": tag,
        "version": version,
        "title": title,
        "prerelease": prerelease,
    }


@pytest.mark.parametrize(
    ("tag", "title"),
    [
        ("receiver-v1.1.3", "receiver-v1.1.3"),
        ("receiver-v1.1.4", "Receiver/CLI 1.1.4"),
    ],
)
def test_release_workflow_passes_derived_title_to_create(
    tmp_path: Path, tag: str, title: str
) -> None:
    environment, state = recovery_transport(tmp_path, "none")
    runner = tmp_path / "title.py"
    _ = runner.write_text(f"""import sys
from pathlib import Path
sys.path.insert(0, {str(ROOT / "scripts")!r})
from release_tools import release_title
from release_reconciliation import ExpectedRelease, synchronize
expected = ExpectedRelease(
    tag=sys.argv[1], commit="1"*40, title=release_title(sys.argv[1]),
    notes="synthetic notes", assets=[],
)
synchronize(Path(sys.argv[2]), expected, Path(sys.argv[2]))
""")
    result = subprocess.run(
        [sys.executable, str(runner), tag, str(tmp_path)],
        env=environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    payload = TypeAdapter(dict[str, JsonValue]).validate_json(state.read_bytes())
    releases = payload["releases"]
    assert isinstance(releases, list)
    release = releases[0]
    assert isinstance(release, dict)
    assert release["tag_name"] == tag
    assert release["name"] == title
    assert release["draft"] is True


def test_component_version_index_matches_current_release_surfaces() -> None:
    payload = cast(
        "dict[str, object]",
        json.loads(COMPONENT_VERSIONS.read_text(encoding="utf-8")),
    )

    assert payload["release_scope"] in ("receiver", "ios", "coordinated")
    assert payload == {
        "batch_protocol": {
            "schema_id": "health_bridge.batch.v1",
            "version": "1.0.0",
        },
        "ios_companion": {
            "build": _current_ios_setting("CURRENT_PROJECT_VERSION"),
            "marketing_version": _current_ios_setting("MARKETING_VERSION"),
        },
        "receiver_cli": {
            "release_tag": f"receiver-v{__version__}",
            "version": __version__,
        },
        "release_scope": payload["release_scope"],
        "schema_id": "health_bridge.component_versions.v1",
    }


def test_next_receiver_release_requires_component_scoped_tag(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    _write_version_fixture(
        repo,
        receiver_version="1.0.2",
        release_tag="receiver-v1.0.2",
    )

    accepted = _run_release_tool(
        "validate",
        "--repo",
        str(repo),
        "--tag",
        "receiver-v1.0.2",
    )
    legacy = _run_release_tool(
        "validate",
        "--repo",
        str(repo),
        "--tag",
        "v1.0.2",
    )

    assert accepted.returncode == 0, accepted.stderr
    assert legacy.returncode == 1
    assert "receiver-v1.0.2" in legacy.stderr


def test_release_validate_rejects_component_version_index_drift(
    tmp_path: Path,
) -> None:
    repo = tmp_path / "repo"
    _write_version_fixture(
        repo,
        receiver_version="1.1.1",
        release_tag="receiver-v1.1.1",
        index_receiver_version="1.0.0",
    )

    completed = _run_release_tool(
        "validate",
        "--repo",
        str(repo),
        "--tag",
        "receiver-v1.1.1",
    )

    assert completed.returncode == 1
    assert "component version index" in completed.stderr


@pytest.mark.parametrize("tag", ["1.1.0", "v1.0.0", "receiver-v1.1.1", "main"])
def test_release_validate_rejects_noncanonical_or_mismatched_tag(tag: str) -> None:
    _, expected_tag = _current_release_target()
    completed = _run_release_tool("validate", "--repo", str(ROOT), "--tag", tag)

    assert completed.returncode == 1
    assert completed.stdout == ""
    assert completed.stderr.rstrip().endswith(f" {expected_tag}")


def test_receiver_and_ios_semver_order_does_not_define_compatibility(
    tmp_path: Path,
) -> None:
    repo = tmp_path / "repo"
    _write_version_fixture(
        repo,
        receiver_version="1.0.2",
        release_tag="receiver-v1.0.2",
        ios_marketing_version="1.1.0",
    )

    completed = _run_release_tool(
        "validate",
        "--repo",
        str(repo),
        "--tag",
        "receiver-v1.0.2",
    )

    assert completed.returncode == 0, completed.stderr
    output = ValidateOutput.model_validate_json(completed.stdout)
    assert output.release_scope == "receiver"
    assert output.project_version == "1.0.2"
    assert output.ios_marketing_version == "1.1.0"


def test_release_metadata_and_checksums_are_deterministic(
    tmp_path: Path,
    receiver_release_repo: Path,
) -> None:
    dist = tmp_path / "dist"
    dist.mkdir()
    wheel = dist / "apple_health_ai_bridge-1.1.1-py3-none-any.whl"
    sdist = dist / "apple_health_ai_bridge-1.1.1.tar.gz"
    _ = wheel.write_bytes(b"wheel fixture\n")
    _ = sdist.write_bytes(b"sdist fixture\n")
    metadata = dist / "release-metadata.json"
    checksums = dist / "SHA256SUMS"
    commit = "1" * 40
    tree = "2" * 40
    tag_object = "3" * 40

    manifest_args = (
        "manifest",
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        tag_object,
        "--commit",
        commit,
        "--tree",
        tree,
        "--output",
        str(metadata),
    )
    first = _run_release_tool(*manifest_args)
    assert first.returncode == 0, first.stderr
    first_bytes = metadata.read_bytes()

    second = _run_release_tool(*manifest_args)
    assert second.returncode == 0, second.stderr
    assert metadata.read_bytes() == first_bytes

    payload = ReleaseMetadataOutput.model_validate_json(first_bytes)
    assert payload.git == {
        "commit": commit,
        "tag": "receiver-v1.1.1",
        "tag_object": tag_object,
        "tree": tree,
    }
    assert payload.ios == {
        "build": "39",
        "marketing_version": "1.1.0",
        "source_settings": (
            "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
        ),
        "source_settings_sha256": hashlib.sha256(
            (receiver_release_repo / XCODE_PROJECT.relative_to(ROOT)).read_bytes()
        ).hexdigest(),
    }
    assert payload.batch_contract == {
        "schema_id": "health_bridge.batch.v1",
        "schema_version": "1.0.0",
    }
    assert [item.filename for item in payload.python.artifacts] == [
        wheel.name,
        sdist.name,
    ]
    assert (
        payload.python.artifacts[0].sha256
        == hashlib.sha256(wheel.read_bytes()).hexdigest()
    )

    _ = (dist / "release-notes.md").write_bytes(
        (
            receiver_release_repo / ".github/release/notes-receiver-v1.1.1.md"
        ).read_bytes()
    )
    checksum_result = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )
    assert checksum_result.returncode == 0, checksum_result.stderr
    lines = checksums.read_text(encoding="utf-8").splitlines()
    assert [line.split("  ", 1)[1] for line in lines] == [
        "apple_health_ai_bridge-1.1.1-py3-none-any.whl",
        "apple_health_ai_bridge-1.1.1.tar.gz",
        "release-metadata.json",
    ]

    verify_result = _run_release_tool(
        *_packet_verify_args(
            repo=receiver_release_repo,
            dist=dist,
            tag_object=tag_object,
            commit=commit,
            tree=tree,
        )
    )
    assert verify_result.returncode == 0, verify_result.stderr

    _ = wheel.write_bytes(b"tampered after download")
    tampered = _run_release_tool(
        *_packet_verify_args(
            repo=receiver_release_repo,
            dist=dist,
            tag_object=tag_object,
            commit=commit,
            tree=tree,
        )
    )
    assert tampered.returncode == 1
    assert "checksum" in tampered.stderr.lower()

    _ = wheel.write_bytes(b"wheel fixture\n")
    metadata_payload = payload.model_dump(mode="json")
    metadata_payload["schema_id"] = "health_bridge.release.untrusted"
    _ = metadata.write_text(
        json.dumps(metadata_payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    refreshed = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )
    assert refreshed.returncode == 1
    assert "metadata" in refreshed.stderr.lower()

    artifact_payload = payload.model_dump(mode="json")
    artifact_payload["python"]["artifacts"][0]["unexpected"] = True
    _ = metadata.write_text(
        json.dumps(artifact_payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    extra_key = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )
    assert extra_key.returncode == 1
    assert "invalid artifact record" in extra_key.stderr


@pytest.mark.parametrize(
    "mutation",
    [
        "wrong-schema",
        "missing-schema",
        "wrong-scope",
        "missing-scope",
        "wrong-git-commit",
        "missing-git-commit",
        "extra-git-field",
        "extra-top-level",
    ],
)
def test_checksums_reject_nonexact_release_metadata(
    tmp_path: Path,
    receiver_release_repo: Path,
    mutation: str,
) -> None:
    dist = tmp_path / "dist"
    metadata = _create_manifest_fixture(receiver_release_repo, dist)
    _ = (dist / "release-notes.md").write_bytes(RELEASE_NOTES.read_bytes())
    payload = ReleaseMetadataOutput.model_validate_json(
        metadata.read_bytes()
    ).model_dump(mode="json")
    _mutate_release_metadata(payload, mutation)
    _ = metadata.write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    completed = _run_release_tool(
        *_checksum_args(
            repo=receiver_release_repo,
            dist=dist,
            output=dist / "SHA256SUMS",
        )
    )

    assert completed.returncode == 1
    assert "metadata" in completed.stderr.lower()


def test_release_manifest_rejects_wrong_or_extra_python_artifacts(
    tmp_path: Path,
    receiver_release_repo: Path,
) -> None:
    dist = tmp_path / "dist"
    dist.mkdir()
    _ = (dist / "apple_health_ai_bridge-1.1.1-py3-none-any.whl").write_bytes(b"wheel")
    _ = (dist / "apple_health_ai_bridge-9.9.9.tar.gz").write_bytes(b"wrong")

    completed = _run_release_tool(
        "manifest",
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
        "--output",
        str(dist / "release-metadata.json"),
    )

    assert completed.returncode == 1
    assert (
        "release artifacts must exactly match project version 1.1.1" in completed.stderr
    )
    assert not (dist / "release-metadata.json").exists()


def test_checksums_reject_artifact_changed_after_manifest(
    tmp_path: Path,
    receiver_release_repo: Path,
) -> None:
    dist = tmp_path / "dist"
    dist.mkdir()
    wheel = dist / "apple_health_ai_bridge-1.1.1-py3-none-any.whl"
    sdist = dist / "apple_health_ai_bridge-1.1.1.tar.gz"
    _ = wheel.write_bytes(b"original wheel")
    _ = sdist.write_bytes(b"original sdist")
    metadata = dist / "release-metadata.json"
    checksums = dist / "SHA256SUMS"

    manifest = _run_release_tool(
        "manifest",
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
        "--output",
        str(metadata),
    )
    assert manifest.returncode == 0, manifest.stderr
    _ = (dist / "release-notes.md").write_bytes(RELEASE_NOTES.read_bytes())
    _ = wheel.write_bytes(b"mutated wheel")

    completed = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )

    assert completed.returncode == 1
    assert "artifact no longer matches release metadata" in completed.stderr
    assert not checksums.exists()


def test_release_packet_rejects_directories_nested_files_and_symlinks(
    tmp_path: Path,
    receiver_release_repo: Path,
) -> None:
    dist = tmp_path / "dist"
    dist.mkdir()
    wheel = dist / "apple_health_ai_bridge-1.1.1-py3-none-any.whl"
    sdist = dist / "apple_health_ai_bridge-1.1.1.tar.gz"
    _ = wheel.write_bytes(b"wheel")
    _ = sdist.write_bytes(b"sdist")
    metadata = dist / "release-metadata.json"
    checksums = dist / "SHA256SUMS"
    commit = "1" * 40
    tree = "2" * 40
    tag_object = "3" * 40
    manifest = _run_release_tool(
        "manifest",
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        tag_object,
        "--commit",
        commit,
        "--tree",
        tree,
        "--output",
        str(metadata),
    )
    assert manifest.returncode == 0, manifest.stderr
    _ = (dist / "release-notes.md").write_bytes(RELEASE_NOTES.read_bytes())

    nested = dist / "nested"
    nested.mkdir()
    _ = (nested / "undeclared.bin").write_bytes(b"extra")
    nested_result = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )
    assert nested_result.returncode == 1
    assert "file set" in nested_result.stderr.lower()
    (nested / "undeclared.bin").unlink()
    nested.rmdir()

    created = _run_release_tool(
        *_checksum_args(repo=receiver_release_repo, dist=dist, output=checksums)
    )
    assert created.returncode == 0, created.stderr
    (dist / "undeclared-link").symlink_to(wheel.name)
    symlink_result = _run_release_tool(
        *_packet_verify_args(
            repo=receiver_release_repo,
            dist=dist,
            tag_object=tag_object,
            commit=commit,
            tree=tree,
        )
    )
    assert symlink_result.returncode == 1
    assert "file set" in symlink_result.stderr.lower()


def test_draft_release_verifier_checks_metadata_body_and_remote_digests(
    tmp_path: Path,
    receiver_release_repo: Path,
) -> None:
    dist = tmp_path / "dist"
    _ = _create_manifest_fixture(receiver_release_repo, dist)
    names = (
        "apple_health_ai_bridge-1.1.1-py3-none-any.whl",
        "apple_health_ai_bridge-1.1.1.tar.gz",
        "SHA256SUMS",
        "release-metadata.json",
    )
    _ = (dist / "SHA256SUMS").write_bytes(b"checksum fixture\n")
    digests = {
        name: hashlib.sha256((dist / name).read_bytes()).hexdigest() for name in names
    }
    release_json = tmp_path / "release.json"
    assets: list[dict[str, str | int]] = [
        {
            "digest": f"sha256:{digests[name]}",
            "name": name,
            "size": (dist / name).stat().st_size,
            "state": "uploaded",
        }
        for name in names
    ]
    payload: dict[str, object] = {
        "assets": assets,
        "body": RELEASE_NOTES.read_text(encoding="utf-8"),
        "draft": True,
        "name": "receiver-v1.1.1",
        "prerelease": False,
        "tag_name": "receiver-v1.1.1",
    }
    _ = release_json.write_text(json.dumps(payload), encoding="utf-8")
    args = (
        "verify-draft",
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--release-json",
        str(release_json),
        "--notes-file",
        str(RELEASE_NOTES),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
    )

    valid = _run_release_tool(*args)
    assert valid.returncode == 0, valid.stderr

    assets[0]["digest"] = f"sha256:{'0' * 64}"
    _ = release_json.write_text(json.dumps(payload), encoding="utf-8")
    bad_digest = _run_release_tool(*args)
    assert bad_digest.returncode == 1
    assert "remote asset digest mismatch" in bad_digest.stderr

    assets[0]["digest"] = (
        f"sha256:{hashlib.sha256((dist / names[0]).read_bytes()).hexdigest()}"
    )
    payload["body"] = "different notes"
    _ = release_json.write_text(json.dumps(payload), encoding="utf-8")
    bad_body = _run_release_tool(*args)
    assert bad_body.returncode == 1
    assert "release body does not match exact notes" in bad_body.stderr

    payload["body"] = RELEASE_NOTES.read_text(encoding="utf-8")
    payload["draft"] = False
    _ = release_json.write_text(json.dumps(payload), encoding="utf-8")
    published = _run_release_tool("verify-published", *args[1:])
    assert published.returncode == 0, published.stderr

    payload["draft"] = True
    _ = release_json.write_text(json.dumps(payload), encoding="utf-8")
    wrong_published_state = _run_release_tool("verify-published", *args[1:])
    assert wrong_published_state.returncode == 1
    assert "published release metadata is not exact" in wrong_published_state.stderr


@pytest.mark.parametrize(
    ("command", "draft"),
    [("verify-draft", True), ("verify-published", False)],
)
@pytest.mark.parametrize(
    "mutation",
    [
        "wrong-schema",
        "missing-schema",
        "wrong-scope",
        "missing-scope",
        "wrong-git-commit",
        "missing-git-commit",
        "extra-git-field",
        "extra-top-level",
    ],
)
def test_draft_and_published_verifiers_reject_nonexact_release_metadata(
    tmp_path: Path,
    receiver_release_repo: Path,
    command: str,
    draft: bool,
    mutation: str,
) -> None:
    dist = tmp_path / "dist"
    metadata = _create_manifest_fixture(receiver_release_repo, dist)
    _ = (dist / "SHA256SUMS").write_bytes(b"checksum fixture\n")
    metadata_payload = ReleaseMetadataOutput.model_validate_json(
        metadata.read_bytes()
    ).model_dump(mode="json")
    _mutate_release_metadata(metadata_payload, mutation)
    _ = metadata.write_text(
        json.dumps(metadata_payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    names = (
        "apple_health_ai_bridge-1.1.1-py3-none-any.whl",
        "apple_health_ai_bridge-1.1.1.tar.gz",
        "SHA256SUMS",
        "release-metadata.json",
    )
    digests = {
        name: hashlib.sha256((dist / name).read_bytes()).hexdigest() for name in names
    }
    assets = [
        {
            "digest": f"sha256:{digests[name]}",
            "name": name,
            "size": (dist / name).stat().st_size,
            "state": "uploaded",
        }
        for name in names
    ]
    release_json = tmp_path / "release.json"
    _ = release_json.write_text(
        json.dumps(
            {
                "assets": assets,
                "body": RELEASE_NOTES.read_text(encoding="utf-8"),
                "draft": draft,
                "name": "receiver-v1.1.1",
                "prerelease": False,
                "tag_name": "receiver-v1.1.1",
            }
        ),
        encoding="utf-8",
    )

    completed = _run_release_tool(
        command,
        "--repo",
        str(receiver_release_repo),
        "--dist-dir",
        str(dist),
        "--release-json",
        str(release_json),
        "--notes-file",
        str(RELEASE_NOTES),
        "--tag",
        "receiver-v1.1.1",
        "--tag-object",
        "3" * 40,
        "--commit",
        "1" * 40,
        "--tree",
        "2" * 40,
    )

    assert completed.returncode == 1
    assert "metadata" in completed.stderr.lower()


def test_release_workflow_separates_candidate_and_publication_permissions() -> None:
    workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    publish = (ROOT / ".github/workflows/publish-release.yml").read_text()
    assert "workflow_dispatch:" in workflow
    assert "source_commit:" in workflow
    assert "signed_tag_object:" in workflow
    assert "contents: write" not in workflow
    assert "environment: github-release" not in workflow
    assert "gh release" not in workflow
    assert "needs: [verify, python, ios]" in workflow
    assert "id-token: write" in workflow
    assert "attestations: write" in workflow
    assert "ref: ${{ github.sha }}" in workflow
    assert 'test "$GITHUB_SHA" = "$REQUESTED_SOURCE"' in workflow
    assert 'test "$GITHUB_WORKFLOW_SHA" = "$REQUESTED_SOURCE"' in workflow
    assert 'test "$GITHUB_REF" = refs/heads/main' in workflow
    assert "release.yml@refs/heads/main" in workflow
    assert "release_candidate.py --repo ." in workflow
    assert "release_candidate.py --phase seal" in workflow
    assert "name: candidate-${{ github.run_id }}-${{ github.run_attempt }}" in workflow
    assert "release_tools.py manifest --candidate" in workflow
    assert '--source-receipt "$RUNNER_TEMP/source.json"' in workflow
    assert "release_tools.py verify-packet" in workflow
    assert "uv run pytest -q" in workflow
    assert "uv run basedpyright" in workflow
    assert "package-smoke.py --dist-dir dist" in workflow
    assert "bash scripts/run-checks.sh native full" in workflow
    runner = (ROOT / "scripts/run-checks.sh").read_text()
    assert "swift test" in runner
    assert "-only-testing:HealthBridgeCompanionAppTests test" in runner
    assert "CODE_SIGNING_ALLOWED=NO" in runner
    assert "subject-path: |" in workflow
    assert "subject-path: dist/*" not in workflow
    assert "receiver-build-provenance.intoto.jsonl" in workflow
    assert "environment: github-release" in publish
    assert 'test "$GITHUB_REF" = "refs/tags/$RELEASE_TAG"' in publish
    assert "publish-release.yml@refs/tags/" in publish
    assert "needs: verify_helper_on_macos" in publish
    assert "group: release-publication-${{ github.repository }}" in publish
    assert "cancel-in-progress: false" in publish
    assert "release_candidate.py --phase download" in publish
    assert "release_recovery.py --phase prepare-final" in publish
    assert "release_recovery.py --phase publish" in publish
    assert "if: steps.final.outputs.attest == 'true'" in publish
    assert "verify_helper_distribution.py" in publish
    assert "--clobber" not in workflow + publish
    assert "--generate-notes" not in workflow + publish
    assert "pypi" not in (workflow + publish).lower()


@pytest.fixture
def pypi_jobs() -> JsonObject:
    path = RELEASE_WORKFLOW.with_name("publish-pypi.yml")
    text = path.read_text()
    loader = cast("YamlLoader", YAML(typ="safe"))
    workflow = required_object(loader.load(text))
    assert set(required_object(workflow["on"])) == {"workflow_dispatch"}
    assert workflow["permissions"] == {}
    assert "secrets." not in text
    assert "uv build" not in text
    jobs = required_object(workflow["jobs"])
    assert set(jobs) == {"verify", "publish"}
    return jobs


def _steps(job: JsonObject) -> list[JsonObject]:
    return [required_object(step) for step in required_list(job["steps"])]


def test_pypi_only_transfers_verified_published_distributions(
    pypi_jobs: JsonObject,
) -> None:
    verify = required_object(pypi_jobs["verify"])
    assert verify["permissions"] == {"contents": "read", "attestations": "read"}
    assert "environment" not in verify
    steps = _steps(verify)
    assert all("continue-on-error" not in step and "if" not in step for step in steps)
    commands = "\n".join(str(step.get("run", "")) for step in steps)
    for check in (
        "verify-tag --format",
        ".immutable == true",
        ".target_commitish == $commit",
        "gh release download",
        "verify-final-published",
        "--helper-manifest-sha256",
        'cp "$packet/$wheel" "$packet/$sdist" publish/',
    ):
        assert check in commands
    assert commands.index("verify-final-published") < commands.index("cp ")
    assert required_object(steps[-1]["with"])["path"] == "publish/"
    assert required_object(verify["outputs"])["artifact_id"] == (
        "${{ steps.upload.outputs.artifact-id }}"
    )
    publish = required_object(pypi_jobs["publish"])
    assert publish["needs"] == "verify"
    assert publish["environment"] == "pypi"
    assert publish["permissions"] == {"id-token": "write"}
    download, check_bytes, upload = _steps(publish)
    assert str(download["uses"]).startswith("actions/download-artifact@")
    assert required_object(download["with"])["artifact-ids"] == (
        "${{ needs.verify.outputs.artifact_id }}"
    )
    assert "if" not in check_bytes
    assert "continue-on-error" not in check_bytes
    assert str(upload["uses"]).startswith("pypa/gh-action-pypi-publish@")
    assert upload["with"] == {"packages-dir": "dist/", "attestations": True}


def test_pypi_handoff_rejects_changed_or_extra_files(
    pypi_jobs: JsonObject, tmp_path: Path
) -> None:
    script = _steps(required_object(pypi_jobs["publish"]))[1]["run"]
    assert isinstance(script, str)
    dist = tmp_path / "dist"
    dist.mkdir()
    wheel = dist / "apple_health_ai_bridge-9.0.0-py3-none-any.whl"
    sdist = dist / "apple_health_ai_bridge-9.0.0.tar.gz"
    _ = wheel.write_bytes(b"wheel")
    _ = sdist.write_bytes(b"sdist")

    def accepted() -> bool:
        result = subprocess.run(
            ["bash", "-c", script],
            cwd=tmp_path,
            env={
                **os.environ,
                "GITHUB_REF_NAME": "receiver-v9.0.0",
                "WHEEL_SHA256": hashlib.sha256(b"wheel").hexdigest(),
                "SDIST_SHA256": hashlib.sha256(b"sdist").hexdigest(),
            },
            check=False,
        )
        return result.returncode == 0

    assert accepted()
    (dist / ".extra").touch()
    assert not accepted()
    (dist / ".extra").unlink()
    _ = wheel.write_bytes(b"changed")
    assert not accepted()


def test_historical_release_compatibility_and_artifacts() -> None:
    notes = HISTORICAL_V101_RELEASE_NOTES.read_text(encoding="utf-8")
    assert "1.0.0 (15)" in notes
    assert "@v1.0.1" in notes
    assert "SHA256SUMS" in notes
    assert "release-metadata.json" in notes
    assert "same-host stdio" in notes

    helper_notes = RELEASE_NOTES.read_text(encoding="utf-8")
    for marker in (
        "1.1.0 (39)",
        "health_bridge.batch.v1 (1.0.0)",
        "@receiver-v1.1.1",
        "HealthBridgeMailboxAckPublisher-1.1.1.zip",
        "HealthBridgeMailboxAckPublisher-1.1.1.manifest.json",
        "Developer ID",
        "notarized",
        "Gatekeeper",
    ):
        assert marker in helper_notes


def test_brand_readme_local_links_resolve_inside_repository() -> None:
    readme = ROOT / "assets/brand/README.md"
    destinations: list[str] = re.findall(
        r"\]\(([^)]+)\)", readme.read_text(encoding="utf-8")
    )

    assert {
        "health-bridge-mark.svg",
        "health-bridge-mark-inverted.svg",
        "health-bridge-mark-dark.svg",
        "health-bridge-tile-charcoal.svg",
        "health-bridge-tile-near-black.svg",
        "favicon.svg",
        "health-bridge-lockup.html",
        "health-bridge-lockup.png",
        "health-bridge-lockup.svg",
        "health-bridge-social-card.html",
        "health-bridge-social-card.png",
        "../../ios/HealthBridgeCompanion/App/Assets.xcassets/AppIcon.appiconset",
        "../../scripts/generate_brand_assets.py",
    } <= set(destinations)
    for destination in destinations:
        target = (readme.parent / destination.split("#", 1)[0]).resolve()
        assert target.is_relative_to(ROOT.resolve())
        assert target.exists(), destination


@pytest.mark.parametrize(
    "path",
    [
        "README.md",
        "docs/roadmap.md",
        "docs/versioning.md",
        "docs/setup.md",
        "docs/icloud-mailbox-service.md",
        ".github/SECURITY.md",
    ],
)
def test_installation_guides_point_to_stable_releases(path: str) -> None:
    text = (ROOT / path).read_text(encoding="utf-8")
    assert f"({LATEST_RELEASE})" in text
    assert "/releases/tag/receiver-v" not in text
    assert "/releases/download/receiver-v" not in text
    assert "git+https://github.com/roian6/apple-health-ai-bridge.git" not in text


def test_install_commands_require_one_verified_local_wheel() -> None:
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    setup = (ROOT / "docs/setup.md").read_text(encoding="utf-8")
    mailbox = (ROOT / "docs/icloud-mailbox-service.md").read_text(encoding="utf-8")

    assert "(docs/setup.md)" in readme
    assert "(docs/icloud-mailbox-service.md)" in readme
    assert "(docs/setup.md#upgrade-the-receiver)" in readme
    assert "(setup.md#upgrade-the-receiver)" in mailbox
    assert "## Upgrade the Receiver" in setup
    wheel = '"./apple_health_ai_bridge-${version:?Set version}-py3-none-any.whl"'
    fresh, upgrade = setup.split("## Upgrade the Receiver", 1)
    standard, verified = fresh.split("## Verify the Receiver release", 1)
    commands = [
        "brew install roian6/tap/health-bridge",
        "uv tool install apple-health-ai-bridge",
    ]
    for guide in (readme, standard):
        assert re.findall(r"(?:brew|uv tool) install .+", guide) == commands
        for command in commands:
            assert f"```bash\n{command}\n```" in guide.replace("\n   ", "\n")
    assert re.findall(r"uv tool install (.+)", verified) == [f"{wheel} &&"]
    assert re.findall(r"uv tool install (.+)", upgrade) == [f"--force {wheel} &&"]
    assert verified.index("SHA256SUMS") < verified.index("uv tool install")
    portable = "(icloud-mailbox-service.md#verify-published-release-provenance)"
    assert verified.index(portable) < verified.index("uv tool install")
    assert "## Verify published release provenance" in mailbox
    shared = mailbox.split("## Verify the helper on macOS", 1)[1]
    for guide, command in (
        (verified, "uv tool install"),
        (shared, "uv tool install"),
        (shared, "health-bridge mailbox service uninstall"),
    ):
        assert guide.index("${tag:?") < guide.index('version="${tag#receiver-v}"')
        assert guide.index('version="${tag#receiver-v}"') < guide.index(command)


def test_mailbox_checks_isolated_helper_before_install_or_replacement() -> None:
    setup = (ROOT / "docs/setup.md").read_text(encoding="utf-8")
    mailbox = (ROOT / "docs/icloud-mailbox-service.md").read_text(encoding="utf-8")
    shared = mailbox.split("## Verify the helper on macOS", 1)[1]
    checks, install = shared.split("## Install the verified wheel and helper", 1)
    fresh, replacement = install.split("## Replace the installed helper", 1)
    preflight = checks.split("```bash\n", 1)[1].split("\n```", 1)[0]
    assert mailbox.count("scripts/verify_helper_distribution.py") == 1
    assert mailbox.index(preflight) < mailbox.index("uv tool install")
    assert "set -euo pipefail" in preflight
    assert 'wheel="./apple_health_ai_bridge-${version}-py3-none-any.whl"' in preflight
    assert 'helper="./HealthBridgeMailboxAckPublisher-${version}"' in preflight
    verifier = "${commit}:scripts/verify_helper_distribution.py"
    assert f'git -C ../source cat-file blob "{verifier}" |' in preflight
    assert (
        'uv run --no-project --isolated --python 3.11 --with "$wheel" python -I -'
        in preflight
    )
    assert '--archive "$helper.zip" --manifest "$helper.manifest.json"' in preflight
    assert "uv tool install" not in preflight
    assert "health-bridge mailbox" not in preflight
    success = "`helper distribution verified`"
    assert checks.index(preflight) < checks.index(success)
    for path, command in (
        (fresh, "uv tool install"),
        (replacement, "health-bridge mailbox service uninstall"),
    ):
        assert path.index("(#verify-the-helper-on-macos)") < path.index(command)
        assert path.index(success) < path.index(command)
    assert "(#replace-the-installed-helper)" in checks
    upgrade = setup.split("## Upgrade the Receiver", 1)[1]
    assert "(icloud-mailbox-service.md#verify-the-helper-on-macos)" in upgrade
    assert upgrade.index(success) < upgrade.index("Stop the Receiver")


def test_setup_verifies_signed_tag_before_trusting_asset_metadata() -> None:
    setup = (ROOT / "docs/setup.md").read_text(encoding="utf-8")
    mailbox = (ROOT / "docs/icloud-mailbox-service.md").read_text(encoding="utf-8")
    assert "(setup.md#verify-the-signed-tag)" in mailbox
    guide = setup.split("### Verify the signed tag", 1)[1]
    steps = (
        'git clone --no-checkout --single-branch --branch "$tag"',
        "gh api users/roian6/ssh_signing_keys",
        'gpg.ssh.allowedSignersFile="$PWD/allowed_signers"',
        "verify-tag --format='%(tag)'",
        'test "$signed_tag" = "$tag"',
        'tag_object=$(git -C source rev-parse --verify "$ref^{tag}")',
        'commit=$(git -C source rev-parse --verify "$ref^{commit}")',
        'tree=$(git -C source rev-parse --verify "$commit^{tree}")',
        ".[0].git == {$tag, $tag_object, $commit, $tree}",
        ".[1].release == .[0].git",
        "(icloud-mailbox-service.md#verify-published-release-provenance)",
        "uv tool install",
    )
    positions = [guide.index(step) for step in steps]
    assert positions == sorted(positions)


def test_versioned_setup_links_to_matching_mailbox_release_assets() -> None:
    setup = (ROOT / "docs/setup.md").read_text(encoding="utf-8")
    self_build = (ROOT / "docs/self-build.md").read_text(encoding="utf-8")
    mailbox = (ROOT / "docs/icloud-mailbox-service.md").read_text(encoding="utf-8")

    assert re.search(r"\]\(setup\.md(?:#[^)]+)?\)", self_build)
    assert "(icloud-mailbox-service.md)" in setup
    release_notes_path = ROOT / f".github/release/notes-receiver-v{__version__}.md"
    assert release_notes_path.is_file()
    release_notes = release_notes_path.read_text(encoding="utf-8")
    expected_assets = set(re.findall(r"^- `([^`]+)`[.;]?", release_notes, re.MULTILINE))
    download_section = mailbox.split("download them:\n", 1)[1].split(
        "Do not extract the helper", 1
    )[0]
    asset_names: list[str] = re.findall(
        r"^- `([^`]+)`[.;]?", download_section, re.MULTILINE
    )
    downloaded_assets = {name.replace("<VERSION>", __version__) for name in asset_names}
    assert expected_assets == {
        f"apple_health_ai_bridge-{__version__}-py3-none-any.whl",
        f"apple_health_ai_bridge-{__version__}.tar.gz",
        "release-metadata.json",
        "receiver-build-provenance.intoto.jsonl",
        f"HealthBridgeMailboxAckPublisher-{__version__}.zip",
        f"HealthBridgeMailboxAckPublisher-{__version__}.manifest.json",
        "SHA256SUMS",
        "receiver-final-provenance.intoto.jsonl",
    }
    assert downloaded_assets == expected_assets
    direct = setup.split("## Verify the Receiver release", 1)[1].split(
        "### Verify the signed tag", 1
    )[0]
    assert re.findall(r"^- `([^`]+)`$", direct, re.MULTILINE) == asset_names
    assert not re.search(
        r"(?:apple_health_ai_bridge|HealthBridgeMailboxAckPublisher)-\d", mailbox
    )


@pytest.mark.parametrize("guide", ["setup.md", "icloud-mailbox-service.md"])
def test_versioned_guide_links_published_release_before_commands(guide: str) -> None:
    document = (ROOT / "docs" / guide).read_text(encoding="utf-8")
    if guide == "setup.md":
        document = document.split("## Verify the Receiver release", 1)[1]
    release_link = f"({LATEST_RELEASE})"
    assert document.index(release_link) < document.index("```bash\n")
    if guide == "icloud-mailbox-service.md":
        assert document.index(release_link) < document.index(
            "HealthBridgeMailboxAckPublisher-<VERSION>.zip"
        )


def test_receiver_130_notes_link_to_matching_install_and_verification_steps() -> None:
    tag = "receiver-v1.3.0"
    notes = (ROOT / f".github/release/notes-{tag}.md").read_text(encoding="utf-8")
    repository = "https://github.com/roian6/apple-health-ai-bridge"
    guide_path = f"docs/{tag}.md"
    links: list[str] = re.findall(
        r"\]\((https://github\.com/[^)]+/blob/[^)]+)\)", notes
    )
    assert set(links) == {
        f"{repository}/blob/{tag}/{guide_path}#{anchor}"
        for anchor in ("verify-the-release", "direct", "mailbox", "verify-the-helper")
    }
    guide = (ROOT / guide_path).read_text(encoding="utf-8")
    headings: list[str] = re.findall(r"^#{2,3} (.+)$", guide, re.MULTILINE)
    anchors = {heading.lower().replace(" ", "-") for heading in headings}
    assert all(link.split("#")[1] in anchors for link in links)

    assert f"({repository}/releases/tag/{tag})" in guide
    assert set(re.findall(r"receiver-v[\d.]+", guide)) == {tag}
    assets = {
        "apple_health_ai_bridge-1.3.0-py3-none-any.whl",
        "apple_health_ai_bridge-1.3.0.tar.gz",
        "HealthBridgeMailboxAckPublisher-1.3.0.zip",
        "HealthBridgeMailboxAckPublisher-1.3.0.manifest.json",
        "release-metadata.json",
        "receiver-build-provenance.intoto.jsonl",
        "SHA256SUMS",
        "receiver-final-provenance.intoto.jsonl",
    }
    for document in (notes, guide):
        listed = re.findall(r"^- `([^`]+)`$", document, re.MULTILINE)
        assert sorted(listed) == sorted(assets)
    commands = "\n".join(re.findall(r"```bash\n(.*?)```", guide, re.DOTALL))
    filenames = set(
        re.findall(
            r"(?:apple_health_ai_bridge|HealthBridgeMailboxAckPublisher)-[\w.-]+",
            commands,
        )
    )
    assert filenames == {
        name for name in assets if name.endswith((".whl", ".zip", ".manifest.json"))
    }
    assert (
        commands.index("verify-tag")
        < commands.index("release_tools.py verify-final")
        < commands.index("uv tool install")
    )
    assert commands.index("verify_helper_distribution.py") < commands.index(
        "health-bridge mailbox helper install"
    )
    assert "health-bridge receiver start" in commands


def test_receiver_130_install_upgrade_and_pairing_by_route() -> None:
    guide = (ROOT / "docs/receiver-v1.3.0.md").read_text(encoding="utf-8")
    before, _ = guide.split("\n## Direct\n", 1)
    assert "health-bridge status" in before
    assert "latest_sync.sync_run_id" in before
    for route in ("Direct", "Mailbox"):
        first, upgrade = guide.split(f"### New {route} Receiver\n", 1)[1].split(
            f"### Existing {route} Receiver\n", 1
        )
        upgrade = upgrade.split("\n## ", 1)[0]
        start = first.index("health-bridge receiver start")
        assert start < first.index("(#pair-the-iphone)")
        assert "health-bridge setup" not in upgrade
        assert "create-pairing" not in upgrade
        assert "(#confirm-receipt)" in upgrade
        if route == "Direct":
            assert first.index("health-bridge setup") < first.index("--json") < start
            assert "receiver_start_command" in first
            assert "receiver_health_url" in first
        else:
            create = first.index("health-bridge receiver create-pairing")
            assert first.index("health-bridge init") < create < start
            assert "--transport icloud-mailbox" in first[create:start]
            assert "--format setup-page" in first[create:start]
            for option in ("--db", "--mailbox-root", "--icloud-container-identifier"):
                assert option in first[create:start]
                assert option in first[start:]

    pairing, receipt = guide.split("## Pair the iPhone\n", 1)[1].split(
        "## Confirm receipt\n", 1
    )
    assert "QR" in pairing
    assert "Sync Now" in pairing
    assert "health-bridge status" in receipt
    assert "health-bridge query synced-metrics" in receipt
    assert receipt.index("Sync Now") < receipt.index("health-bridge status")
    assert "latest_sync.sync_run_id" in receipt
    assert "greater than" in receipt
    assert "latest_sync.status" in receipt
    assert "succeeded" in receipt
    _check_replacement_invitations(pairing)


def _check_replacement_invitations(pairing: str) -> None:
    assert "Retry Pairing" in pairing
    commands: list[str] = re.findall(
        r"```bash\n(health-bridge receiver create-pairing.*?)```", pairing, re.DOTALL
    )
    direct, mailbox = commands
    for command in commands:
        assert '--db "$HEALTH_BRIDGE_DB"' in command
        assert "--label iPhone" in command
        assert '--format setup-page --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"' in command
    assert '--receiver-url "$HEALTH_BRIDGE_RECEIVER_URL"' in direct
    assert "--receiver-url" not in mailbox
    assert "--transport icloud-mailbox" in mailbox
    assert '--mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT"' in mailbox
    assert (
        '--icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER"'
        in mailbox
    )
