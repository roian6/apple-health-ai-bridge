from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path
from typing import Final, Literal

import pytest

ROOT: Final = Path(__file__).resolve().parents[2]
SCRIPT: Final = ROOT / "scripts/ci-scope.sh"
METADATA: Final = (
    ".github/ISSUE_TEMPLATE/bug_report.yml",
    ".github/ISSUE_TEMPLATE/feature_request.yml",
    ".github/ISSUE_TEMPLATE/setup_feedback.yml",
    ".github/ISSUE_TEMPLATE/config.yml",
    ".github/pull_request_template.md",
)
SCOPED: Final = (
    ("README.md", "maintenance"),
    (".github/SUPPORT.md", "maintenance"),
    (".coderabbit.yaml", "full"),
    (".github/labeler.yml", "full"),
    (".github/workflows/labels.yml", "full"),
    ("assets/brand/health-bridge-lockup.svg", "maintenance"),
    ("assets/brand/build.py", "full"),
    ("docs/examples/demo.py", "full"),
    ("docs/reference/cli.md", "maintenance"),
    ("src/health_bridge/queries/daily.py", "python"),
    ("src/health_bridge/mcp/server.py", "python"),
    ("tests/queries/test_date_boundaries.py", "python"),
    ("ios/HealthBridgeCompanion/App/ContentView.swift", "native"),
    ("scripts/generate_brand_assets.py", "native"),
    (".github/linters/swiftlint.yml", "full"),
    ("scripts/public-release-audit.py", "catalog"),
    ("tests/guardrails/test_client_catalog.py", "catalog"),
    ("assets/clients/provenance.json", "catalog"),
    ("macos/HealthBridgeMailboxAckPublisher/main.swift", "helper"),
    ("ios/HealthBridgeCompanion/MailboxQA/MailboxQAApp.swift", "qa"),
    ("src/health_bridge/mcp/types.py", "full"),
    ("ios/HealthBridgeCompanion/Sources/DeliveryProtocolV1.swift", "full"),
    ("ios/HealthBridgeCompanion/Package.swift", "full"),
    ("macos/HealthBridgeMailboxAckPublisher/Sources/main.swift", "full"),
)
UNCLASSIFIED: Final = (
    "src/health_bridge/__init__.py",
    "pyproject.toml",
    ".github/workflows/python.yml",
    "docs/reference/batch-v1.md",
    ".github/release/criteria.md",
    ".github/ISSUE_TEMPLATE/unlisted.yml",
    ".github/ISSUE_TEMPLATE/setup_feedback.yml\nextra",
)


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env={
            **os.environ,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Synthetic",
            "GIT_AUTHOR_EMAIL": "synthetic",
            "GIT_COMMITTER_NAME": "Synthetic",
            "GIT_COMMITTER_EMAIL": "synthetic",
        },
        check=True,
        capture_output=True,
        text=True,
        timeout=10,
    ).stdout.strip()


def _commit(repo: Path) -> str:
    _ = _git(repo, "add", "--all")
    _ = _git(repo, "commit", "-qm", "synthetic change")
    return _git(repo, "rev-parse", "HEAD")


def _scope(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["/bin/bash", str(SCRIPT), *args],
        cwd=repo,
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )


@pytest.fixture
def history(tmp_path: Path) -> tuple[Path, str]:
    repo = tmp_path / "repo"
    repo.mkdir()
    _ = _git(repo, "init", "--template=", "-b", "main")
    _ = _git(repo, "config", "core.filemode", "true")
    for name in (*METADATA, *UNCLASSIFIED, *(name for name, _ in SCOPED)):
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        _ = path.write_text("synthetic original\n")
    return repo, _commit(repo)


@pytest.mark.parametrize("name", METADATA)
def test_existing_metadata_modification_selects_light_checks(
    history: tuple[Path, str], name: str
) -> None:
    # Given: one ordinary modification in a real committed Git history.
    repo, base = history
    _ = (repo / name).write_text("synthetic updated\n")
    head = _commit(repo)
    # When: the production classifier reads the complete diff.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: this PR may use the metadata lane.
    assert (result.returncode, result.stdout) == (0, "maintenance\n"), result.stderr


@pytest.mark.parametrize(
    "name",
    UNCLASSIFIED,
)
def test_mixed_or_unknown_change_keeps_full_checks(
    history: tuple[Path, str], name: str
) -> None:
    # Given: metadata alongside a runtime, configuration, or unknown path.
    repo, base = history
    _ = (repo / METADATA[0]).write_text("synthetic updated\n")
    path = repo / name
    path.parent.mkdir(parents=True, exist_ok=True)
    _ = path.write_text("synthetic change\n")
    head = _commit(repo)
    # When: classification runs with both changes present.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: no unrecognized change can take the light lane.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


@pytest.mark.parametrize("change", ["delete", "rename", "executable", "symlink"])
def test_metadata_path_without_ordinary_file_modification_keeps_full_checks(
    history: tuple[Path, str],
    change: Literal["delete", "rename", "executable", "symlink"],
) -> None:
    # Given: a known path with a non-content-only change.
    repo, base = history
    path = repo / METADATA[0]
    match change:
        case "delete":
            path.unlink()
        case "rename":
            _ = path.rename(path.with_name("renamed.yml"))
        case "executable":
            path.chmod(0o755)
        case "symlink":
            path.unlink()
            path.symlink_to("setup_feedback.yml")
    head = _commit(repo)
    # When: Git reports deletion, rename, mode change, or symlink replacement.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: filename membership alone is insufficient.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


def test_new_allowlisted_file_keeps_full_checks(history: tuple[Path, str]) -> None:
    # Given: the known filename did not exist in the base revision.
    repo, _ = history
    path = repo / METADATA[0]
    path.unlink()
    base = _commit(repo)
    _ = path.write_text("synthetic new file\n")
    head = _commit(repo)
    # When: the filename is added rather than modified.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: additions retain complete validation.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


def test_empty_diff_keeps_full_checks(history: tuple[Path, str]) -> None:
    # Given: there is no affirmative metadata-only change.
    repo, base = history
    # When: both revisions are identical.
    result = _scope(repo, "classify", "pull_request", base, base)
    # Then: an empty selection cannot skip validation.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


@pytest.mark.parametrize(
    "event", ["push", "workflow_dispatch", "schedule", "pull_request_target", ""]
)
def test_non_pr_event_keeps_full_checks(history: tuple[Path, str], event: str) -> None:
    # Given: a push, tag push, manual run, or unrecognized event has no PR refs.
    repo, _ = history
    # When: classification runs without PR-only data.
    result = _scope(repo, "classify", event, "", "")
    # Then: these events always retain all existing gates.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


@pytest.mark.parametrize("head", ["", "main", "0" * 40, "main; echo metadata"])
def test_invalid_pr_ref_fails_closed(history: tuple[Path, str], head: str) -> None:
    # Given: a PR ref is missing, malformed, or absent from the repository.
    repo, base = history
    # When: the production classifier attempts to inspect it.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: it fails rather than manufacturing a successful light selection.
    assert result.returncode != 0
    assert result.stdout not in {"maintenance\n", "python\n", "native\n"}


@pytest.mark.parametrize(("name", "expected"), SCOPED)
def test_component_profiles_follow_reviewed_consumers(
    history: tuple[Path, str], name: str, expected: str
) -> None:
    # Given: an existing reviewed component path and ordinary content modification.
    repo, base = history
    _ = (repo / name).write_text("synthetic updated\n")
    head = _commit(repo)
    # When: the same classifier used in CI processes its committed diff.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: shared/native-generator inputs are not mistaken for passive docs.
    assert (result.returncode, result.stdout) == (0, f"{expected}\n"), result.stderr


@pytest.mark.parametrize(
    ("component", "expected"),
    [
        ("src/health_bridge/queries/daily.py", "python"),
        ("ios/HealthBridgeCompanion/App/ContentView.swift", "native"),
    ],
)
def test_local_selection_includes_committed_staged_and_unstaged_changes(
    history: tuple[Path, str], component: str, expected: str
) -> None:
    # Given: committed docs, staged support copy, and an unstaged component change.
    repo, base = history
    _ = (repo / "README.md").write_text("synthetic committed\n")
    _ = _commit(repo)
    _ = (repo / ".github/SUPPORT.md").write_text("synthetic staged\n")
    _ = _git(repo, "add", ".github/SUPPORT.md")
    _ = (repo / component).write_text("synthetic unstaged\n")
    # When: local validation is selected against the PR base.
    result = _scope(repo, "local", base)
    # Then: it includes all three layers rather than inspecting only HEAD.
    assert (result.returncode, result.stdout) == (0, f"{expected}\n"), result.stderr


def test_mixed_python_and_native_changes_select_both_consumers(
    history: tuple[Path, str],
) -> None:
    # Given: both components change, with ordinary metadata in the same PR.
    repo, base = history
    for name in (
        "README.md",
        "src/health_bridge/queries/daily.py",
        "ios/HealthBridgeCompanion/App/ContentView.swift",
    ):
        _ = (repo / name).write_text("synthetic updated\n")
    head = _commit(repo)
    # When: the whole committed diff is classified.
    result = _scope(repo, "classify", "pull_request", base, head)
    # Then: the Python consumers and shipping app both run.
    assert (result.returncode, result.stdout) == (0, "combined\n"), result.stderr


def test_untracked_local_inputs_fail_closed_to_full(history: tuple[Path, str]) -> None:
    # Given: a local file is not represented by the tracked diff.
    repo, base = history
    _ = (repo / "untracked.py").write_text("synthetic change\n")
    # When: the local selector includes untracked inputs.
    result = _scope(repo, "local", base)
    # Then: it cannot issue a scoped pass while ignoring that file.
    assert (result.returncode, result.stdout) == (0, "full\n"), result.stderr


@pytest.mark.parametrize(
    ("action", "draft", "branch", "expected"),
    [
        ("opened", True, "main", "draft"),
        ("converted_to_draft", True, "main", "draft"),
        ("ready_for_review", False, "main", "native"),
        ("synchronize", False, "main", "native"),
        ("reopened", False, "main", "full"),
        ("edited", False, "release", "full"),
        ("ready_for_review", True, "main", None),
        ("converted_to_draft", False, "main", None),
        ("opened", "false", "main", None),
    ],
)
def test_route_checks_the_checked_out_merge_candidate(
    history: tuple[Path, str],
    action: str,
    draft: bool | str,
    branch: str,
    expected: str | None,
) -> None:
    repo, base = history
    _ = _git(repo, "switch", "-qc", "topic")
    _ = (repo / "ios/HealthBridgeCompanion/App/ContentView.swift").write_text("changed")
    head = _commit(repo)
    _ = _git(repo, "switch", "-q", "main")
    if action == "reopened":
        _ = (repo / "pyproject.toml").write_text("synthetic dependency policy update")
        base = _commit(repo)
    _ = _git(repo, "merge", "--no-ff", "-m", "synthetic candidate", head)
    merge = _git(repo, "rev-parse", "HEAD")
    event = repo.parent / "event.json"
    output = repo.parent / "outputs"
    _ = event.write_text(
        json.dumps(
            {
                "number": 3,
                "action": action,
                "pull_request": {
                    "base": {"sha": base, "ref": branch},
                    "head": {"sha": head},
                    "draft": draft,
                },
            }
        )
    )
    env = {
        **os.environ,
        "GITHUB_EVENT_PATH": str(event),
        "GITHUB_OUTPUT": str(output),
        "GITHUB_EVENT_NAME": "pull_request",
        "GITHUB_REF": "refs/pull/3/merge",
        "GITHUB_SHA": merge,
        "GITHUB_REPOSITORY": "fixture/repo",
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), "route"],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    if expected is None:
        assert result.returncode != 0
    else:
        assert result.returncode == 0, result.stderr
        assert f"mode={expected}" in output.read_text().splitlines()
        assert ("draft_scope=native" in output.read_text().splitlines()) is (
            expected == "draft"
        )
    _ = _git(repo, "checkout", "-q", head)
    wrong_checkout = subprocess.run(
        ["bash", str(SCRIPT), "route"],
        cwd=repo,
        env={**env, "GITHUB_SHA": head},
        check=False,
    )
    assert wrong_checkout.returncode != 0


def test_all_checkout_qa_target_sources_select_qa_compilation(tmp_path: Path) -> None:
    package = ROOT / "ios/HealthBridgeCompanion"
    project = (package / "HealthBridgeCompanion.xcodeproj/project.pbxproj").read_text()
    filenames: set[str] = set()
    for target in (
        "HealthBridgeCompanionMailboxQA",
        "HealthBridgeCompanionPublicDocumentsQA",
    ):
        block = project.split(f"/* {target} */ = {{", 1)[1].split("};", 1)[0]
        phase = re.search(r"([A-F0-9]+) /\* Sources \*/", block)
        assert phase
        sources = project.split(f"{phase[1]} /* Sources */ = ", 1)[1].split("};", 1)[0]
        names = re.findall(r"/\* (\w+\.swift) in Sources \*/", sources)
        assert names
        filenames.update(names)
    repo = tmp_path / "repo"
    repo.mkdir()
    _ = _git(repo, "init", "--template=", "-b", "main")
    paths = [
        p.relative_to(ROOT) for p in package.rglob("*.swift") if p.name in filenames
    ]
    assert {p.name for p in paths} == filenames
    for path in paths:
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        _ = (repo / path).write_text("synthetic base")
    base = _commit(repo)
    for path in paths:
        _ = (repo / path).write_text("synthetic update")
        result = _scope(repo, "local", base)
        assert (result.returncode, result.stdout.strip() in {"full", "qa"}) == (
            0,
            True,
        ), path
        _ = _git(repo, "restore", str(path))


@pytest.mark.parametrize(
    ("change", "parent_matches", "has_proof", "expected"),
    [
        ("README.md", True, True, "reused"),
        ("README.md", True, False, "full"),
        ("README.md", False, True, "full"),
        ("pyproject.toml", True, True, "full"),
        ("ios/HealthBridgeCompanion/Package.swift", True, True, "full"),
        (".github/workflows/python.yml", True, True, "full"),
        (".coderabbit.yaml", True, True, "full"),
        ("scripts/ci/jobs.py", True, True, "full"),
    ],
)
def test_main_push_requires_unchanged_policy_exact_parent_and_proof(
    history: tuple[Path, str],
    change: str,
    parent_matches: bool,
    has_proof: bool,
    expected: str,
) -> None:
    repo, base = history
    path = repo / change
    path.parent.mkdir(parents=True, exist_ok=True)
    _ = path.write_text("synthetic squash")
    after = _commit(repo)
    tree = _git(repo, "rev-parse", "HEAD^{tree}")
    directory = repo.parent
    reader = directory / "python3"
    _ = reader.write_text(
        """#!/bin/sh
printf "%s\\n" "$@" > "$PROOF_ARGS"
test "$AVAILABLE" = yes || exit 1
echo fixture-receipt
"""
    )
    reader.chmod(0o755)
    event = directory / "event.json"
    _ = event.write_text(
        json.dumps({"before": base if parent_matches else after, "after": after})
    )
    output = directory / "output"
    args = directory / "args"
    env = {
        **os.environ,
        "GITHUB_EVENT_NAME": "push",
        "GITHUB_REF": "refs/heads/main",
        "GITHUB_SHA": after,
        "GITHUB_EVENT_PATH": str(event),
        "GITHUB_OUTPUT": str(output),
        "GITHUB_STEP_SUMMARY": str(directory / "summary"),
        "PROOF_ARGS": str(args),
        "AVAILABLE": "yes" if has_proof else "no",
        "PATH": f"{directory}:{os.environ['PATH']}",
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), "route"],
        cwd=repo,
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert f"mode={expected}" in output.read_text().splitlines()
    if parent_matches and change == "README.md":
        assert args.read_text().splitlines() == [
            "-m",
            "scripts.ci.proof",
            "main",
            after,
            tree,
            base,
            "maintenance",
        ]
    else:
        assert not args.exists()
