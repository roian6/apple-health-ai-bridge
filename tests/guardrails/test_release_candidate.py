from __future__ import annotations

import base64
import os
import shutil
import stat
import subprocess
import sys
from dataclasses import dataclass, replace
from typing import TYPE_CHECKING

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_policy_fixtures import (
    REPOSITORY,
    TAG,
    ReleaseGraph,
    install_transport,
    obj,
    release_graph,
    replace_target,
)
from tests.guardrails.release_version_fixtures import ROOT, git_output

if TYPE_CHECKING:
    from collections.abc import Callable
    from pathlib import Path


@dataclass(frozen=True, slots=True)
class SignedCandidate:
    graph: ReleaseGraph
    encoded: str
    environment: dict[str, str]


if TYPE_CHECKING:
    CandidateFactory = Callable[[Path, pytest.MonkeyPatch], SignedCandidate]


def freeze_candidate(candidate: SignedCandidate) -> CandidateFactory:
    """Expose only private working copies of the synthetic repository and packet."""
    root = candidate.graph.transport.parent
    (root / "synthetic-signing-key").unlink()
    modes: dict[Path, int] = {}
    for path in root.rglob("*"):
        if path.is_file():
            mode = stat.S_IMODE(path.stat().st_mode)
            modes[path.relative_to(root)] = mode
            path.chmod(mode & ~0o222)

    def copy_candidate(
        tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> SignedCandidate:
        _ = shutil.copytree(root, tmp_path, dirs_exist_ok=True)
        for relative, mode in modes.items():
            (tmp_path / relative).chmod(mode)

        # Git configuration and synthetic gh responses embed absolute paths.
        graph = replace(
            candidate.graph,
            repo=tmp_path / "repo",
            transport=tmp_path / "transport.json",
        )
        _ = git_output(graph.repo, "remote", "set-url", "origin", str(graph.repo))
        _ = git_output(
            graph.repo, "config", "core.hooksPath", str(graph.repo / ".git/hooks")
        )
        graph.transport.with_suffix(".calls").unlink(missing_ok=True)
        graph.write(graph.read())
        install_transport(tmp_path, monkeypatch)
        monkeypatch.setenv("SOURCE_TRANSPORT", str(graph.transport))
        environment = candidate.environment | {
            "PATH": os.environ["PATH"],
            "SOURCE_TRANSPORT": str(graph.transport),
        }
        return replace(candidate, graph=graph, environment=environment)

    return copy_candidate


@pytest.fixture(scope="module")
def signed_template(tmp_path_factory: pytest.TempPathFactory) -> CandidateFactory:
    with pytest.MonkeyPatch.context() as patch:
        graph = release_graph(tmp_path_factory.mktemp("signed"), patch)
        return freeze_candidate(sign_candidate(graph))


@pytest.fixture
def signed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, signed_template: CandidateFactory
) -> SignedCandidate:
    return signed_template(tmp_path, monkeypatch)


def sign_candidate(graph: ReleaseGraph) -> SignedCandidate:
    key = graph.transport.parent / "synthetic-signing-key"
    generated = subprocess.run(
        [
            "ssh-keygen",
            "-q",
            "-t",
            "ed25519",
            "-N",
            "",
            "-C",
            "synthetic-test-only",
            "-f",
            str(key),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert generated.returncode == 0, generated.stderr
    _ = git_output(graph.repo, "tag", "-d", TAG)
    _ = git_output(
        graph.repo,
        "-c",
        "user.name=Chanhyo Jung",
        "-c",
        "user.email=23256775+roian6" + "@users.noreply.github.com",
        "-c",
        "gpg.format=ssh",
        "-c",
        f"user.signingkey={key}",
        "tag",
        "-s",
        TAG,
        "-m",
        "Synthetic signing test; never publish",
    )
    oid = git_output(graph.repo, "rev-parse", TAG)
    raw = subprocess.run(
        ["git", "cat-file", "tag", oid], cwd=graph.repo, capture_output=True, check=True
    ).stdout
    payload = graph.read()
    payload["/users/roian6/ssh_signing_keys?per_page=100"] = [
        {"key": " ".join(key.with_suffix(".pub").read_text().split()[:2])}
    ]
    graph.write(payload)
    graph = replace(graph, tag_object=oid)
    encoded = base64.b64encode(raw).decode()
    environment = os.environ | {
        "GITHUB_REPOSITORY": REPOSITORY,
        "GITHUB_EVENT_NAME": "workflow_dispatch",
        "GITHUB_REF": "refs/heads/main",
        "GITHUB_SHA": graph.target,
        "GITHUB_WORKFLOW_SHA": graph.target,
        "GITHUB_WORKFLOW_REF": (
            f"{REPOSITORY}/.github/workflows/release.yml@refs/heads/main"
        ),
        "GITHUB_RUN_ID": "1234",
        "GITHUB_RUN_ATTEMPT": "2",
        "SIGNED_TAG_OBJECT": encoded,
    }
    return SignedCandidate(graph, encoded, environment)


def prepare(signed: SignedCandidate) -> subprocess.CompletedProcess[str]:
    graph = signed.graph
    return subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/release_candidate.py"),
            "--repo",
            str(graph.repo),
            "--tag",
            TAG,
            "--commit",
            graph.target,
            "--tag-object",
            graph.tag_object,
            "--output",
            str(graph.transport.parent / "candidate.json"),
            "--source-output",
            str(graph.transport.parent / "source.json"),
        ],
        env=signed.environment,
        capture_output=True,
        text=True,
        check=False,
    )


def test_genuine_local_signed_tag_is_verified_without_public_ref(
    signed: SignedCandidate,
) -> None:
    refs = git_output(signed.graph.repo, "show-ref")
    result = prepare(signed)
    assert result.returncode == 0, result.stderr
    record = TypeAdapter(dict[str, JsonValue]).validate_json(
        (signed.graph.transport.parent / "candidate.json").read_bytes()
    )
    assert record["remote_tag_verification"] == "pending"
    assert record["run_id"] == 1234
    assert record["run_attempt"] == 2
    assert git_output(signed.graph.repo, "show-ref") == refs


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("GITHUB_SHA", "a" * 40),
        ("GITHUB_WORKFLOW_SHA", "b" * 40),
        ("GITHUB_REF", "refs/heads/release"),
        ("GITHUB_EVENT_NAME", "push"),
        (
            "GITHUB_WORKFLOW_REF",
            "other/repo/.github/workflows/release.yml@refs/heads/main",
        ),
        ("SIGNED_TAG_OBJECT", "not base64"),
    ],
)
def test_dispatch_and_transport_mismatches_fail_before_qualification(
    signed: SignedCandidate, field: str, value: str
) -> None:
    result = prepare(replace(signed, environment=signed.environment | {field: value}))
    assert result.returncode == 1
    assert not (signed.graph.transport.parent / "candidate.json").exists()


def test_unregistered_signature_is_rejected(
    signed: SignedCandidate, tmp_path: Path
) -> None:
    other = tmp_path / "other-synthetic-key"
    _ = subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(other)],
        capture_output=True,
        check=True,
    )
    payload = signed.graph.read()
    payload["/users/roian6/ssh_signing_keys?per_page=100"] = [
        {"key": " ".join(other.with_suffix(".pub").read_text().split()[:2])}
    ]
    signed.graph.write(payload)
    result = prepare(signed)
    assert result.returncode == 1
    assert not (signed.graph.transport.parent / "candidate.json").exists()


def test_same_source_with_different_tag_bytes_is_rejected(
    signed: SignedCandidate,
) -> None:
    raw = base64.b64decode(signed.encoded).replace(
        b"Synthetic signing test", b"Changed signing test"
    )
    result = prepare(
        replace(
            signed,
            environment=signed.environment
            | {"SIGNED_TAG_OBJECT": base64.b64encode(raw).decode()},
        )
    )
    assert result.returncode == 1
    assert "hash mismatch" in result.stderr


def test_missing_local_ref_is_imported_without_changing_other_refs(
    signed: SignedCandidate,
) -> None:
    _ = git_output(signed.graph.repo, "tag", "-d", TAG)
    before = git_output(signed.graph.repo, "show-ref").splitlines()
    result = prepare(signed)
    assert result.returncode == 0, result.stderr
    after = git_output(signed.graph.repo, "show-ref").splitlines()
    assert set(after) - set(before) == {f"{signed.graph.tag_object} refs/tags/{TAG}"}
    assert set(before) <= set(after)


@pytest.mark.parametrize(
    "mutation",
    [
        "attempt",
        "workflow",
        "branch",
        "source",
        "nonpassing",
        "expired",
        "artifact-id",
        "artifact-run",
        "artifact-attempt",
        "artifact-source",
        "duplicate",
        "artifact-digest",
    ],
)
def test_download_rejects_stale_or_wrong_execution_evidence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, mutation: str
) -> None:
    monkeypatch.delenv("GITHUB_ACTIONS", raising=False)
    graph = release_graph(tmp_path, monkeypatch)
    payload = graph.read()
    releases = payload[f"/repos/{REPOSITORY}/releases?per_page=100&page=1"]
    assert isinstance(releases, list)
    releases.append(download_release(graph, published=False))
    run: dict[str, JsonValue] = {
        "id": 1234,
        "run_attempt": 2,
        "head_sha": graph.target,
        "head_branch": "main",
        "event": "workflow_dispatch",
        "path": ".github/workflows/release.yml",
        "status": "completed",
        "conclusion": "success",
        "repository": {"full_name": REPOSITORY},
    }
    artifact: dict[str, JsonValue] = {
        "id": 456,
        "name": "candidate-1234-2",
        "expired": False,
        "workflow_run": {"head_sha": graph.target},
        "digest": "sha256:" + "a" * 64,
    }
    artifacts: list[JsonValue] = [artifact]
    if mutation == "attempt":
        run["run_attempt"] = 3
    elif mutation == "workflow":
        run["path"] = ".github/workflows/other.yml"
    elif mutation == "branch":
        run["head_branch"] = "release"
    elif mutation == "source":
        run["head_sha"] = "b" * 40
    elif mutation == "nonpassing":
        run["conclusion"] = "failure"
    elif mutation == "expired":
        artifact["expired"] = True
    elif mutation == "artifact-id":
        artifact["id"] = 457
    elif mutation == "duplicate":
        artifacts.append(artifact)
    wrong_parent: dict[str, dict[str, JsonValue]] = {
        "artifact-run": {"id": 777},
        "artifact-attempt": {"run_attempt": 3},
        "artifact-source": {"head_sha": graph.base},
    }
    obj(artifact["workflow_run"]).update(wrong_parent.get(mutation, {}))
    prefix = f"/repos/{REPOSITORY}"
    payload[prefix + "/actions/runs/1234/attempts/2"] = run
    payload[prefix + "/actions/runs/1234/artifacts?per_page=100&page=1"] = {
        "artifacts": artifacts
    }
    payload[prefix + "/actions/artifacts/456/zip"] = {
        "synthetic_binary": base64.b64encode(b"wrong synthetic archive").decode()
    }
    graph.write(payload)
    result = download(
        graph.repo,
        tmp_path / "download",
        tmp_path / "record.json",
        "--tag",
        TAG,
        "--release-id",
        "17",
    )
    assert result.returncode == 1
    assert "synthetic transport missing route" not in result.stderr
    calls = graph.transport.with_suffix(".calls").read_text().splitlines()
    assert (prefix + "/actions/artifacts/456/zip" in calls) is (
        mutation == "artifact-digest"
    )
    assert not (tmp_path / "record.json").exists()
    assert not (tmp_path / "download").exists()


def download(
    repo: Path,
    dist: Path,
    output: Path,
    *source: str,
    environment: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/release_candidate.py"),
            "--phase",
            "download",
            "--repo",
            str(repo),
            *source,
            "--run-id",
            "1234",
            "--attempt",
            "2",
            "--artifact-id",
            "456",
            "--dist-dir",
            str(dist),
            "--output",
            str(output),
        ],
        env=environment,
        capture_output=True,
        text=True,
        check=False,
    )


def download_release(graph: ReleaseGraph, *, published: bool) -> dict[str, JsonValue]:
    return {
        "id": 17,
        "tag_name": TAG,
        "name": "Receiver/CLI 1.1.4",
        "target_commitish": graph.target,
        "body": (graph.repo / f".github/release/notes-{TAG}.md").read_text(),
        "draft": not published,
        "prerelease": False,
        "published_at": "2026-01-01T00:00:00Z" if published else None,
        "assets": [],
    }


@pytest.mark.parametrize(
    "pins",
    [
        ("--tag", TAG),
        ("--release-id", "17"),
        ("--local", "--tag", TAG),
        ("--local", "--tag", TAG, "--release-id", "17", "--tag-object", "1" * 40),
    ],
)
def test_direct_download_requires_unambiguous_pins(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, pins: tuple[str, ...]
) -> None:
    monkeypatch.delenv("GITHUB_ACTIONS", raising=False)
    graph = release_graph(tmp_path, monkeypatch)
    result = download(graph.repo, tmp_path / "dist", tmp_path / "record.json", *pins)
    assert result.returncode == 1
    assert not graph.transport.with_suffix(".calls").exists()
    assert not (tmp_path / "dist").exists()
    assert not (tmp_path / "record.json").exists()


@pytest.mark.parametrize("published", [False, True], ids=["draft", "published"])
@pytest.mark.parametrize(
    "wrong",
    ["notes", "title", "body", "prerelease", "state", "release-id", "tag", "run-head"],
)
def test_direct_download_holds_before_artifact_listing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, published: bool, wrong: str
) -> None:
    monkeypatch.delenv("GITHUB_ACTIONS", raising=False)
    graph = release_graph(tmp_path, monkeypatch)
    if wrong == "notes":
        notes = graph.repo / f".github/release/notes-{TAG}.md"
        _ = notes.write_text(notes.read_text().replace(f"@{TAG}", "@other"))
        graph = replace_target(graph, (graph.base,))
    release = download_release(graph, published=published)
    changes: dict[str, dict[str, JsonValue]] = {
        "title": {"name": "Other release"},
        "body": {"body": str(release["body"]) + "\n"},
        "prerelease": {"prerelease": True},
        "state": {"draft": published},
        "release-id": {"id": 18},
    }
    release.update(changes.get(wrong, {}))
    prefix = f"/repos/{REPOSITORY}"
    payload = graph.read()
    payload[prefix + "/releases?per_page=100&page=1"] = [release]
    head = graph.base if wrong == "run-head" else graph.target
    run_route = prefix + "/actions/runs/1234/attempts/2"
    payload[run_route] = {
        "id": 1234,
        "run_attempt": 2,
        "head_branch": "main",
        "event": "workflow_dispatch",
        "head_sha": head,
        "path": ".github/workflows/release.yml",
        "status": "completed",
        "conclusion": "success",
        "repository": {"full_name": REPOSITORY},
    }
    payload[prefix + "/actions/runs/1234/artifacts?per_page=100&page=1"] = {
        "artifacts": [
            {
                "id": 456,
                "name": "candidate-1234-2",
                "expired": False,
                "workflow_run": {"head_sha": head},
                "digest": "sha256:" + "0" * 64,
            }
        ]
    }
    payload[prefix + "/actions/artifacts/456/zip"] = {"synthetic_binary": ""}
    graph.write(payload)
    result = download(
        graph.repo,
        tmp_path / "dist",
        tmp_path / "record.json",
        "--tag",
        "receiver-v9.9.9" if wrong == "tag" else TAG,
        "--release-id",
        "17",
    )
    calls = graph.transport.with_suffix(".calls").read_text().splitlines()
    assert result.returncode == 1, result.stderr
    assert not any("artifacts" in route for route in calls), calls
    assert (run_route in calls) is (wrong == "run-head")
    assert not (tmp_path / "dist").exists()
    assert not (tmp_path / "record.json").exists()


def test_release_requires_locked_renderer_before_build() -> None:
    workflow = (ROOT / ".github/workflows/release.yml").read_text()
    inputs = [
        "actions/setup-node@249970729cb0ef3589644e2896645e5dc5ba9c38",
        "npm --prefix node-cli ci --ignore-scripts --no-audit --no-fund",
        "npm --prefix node-cli test",
        "uv run python scripts/stage-clack.py",
        "test -s src/health_bridge/_clack/manifest.json",
        "uv build",
        "uv run python scripts/package-smoke.py --dist-dir dist",
    ]
    positions = [workflow.index(step) for step in inputs]
    assert positions == sorted(positions)
