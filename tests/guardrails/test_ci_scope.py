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
SCOPED: Final = {
    "documentation": (
        ("README.md", "maintenance"),
        ("AGENTS.md", "maintenance"),
        ("docs/setup.md", "maintenance"),
        ("docs/clients.md", "catalog"),
        (".github/SUPPORT.md", "maintenance"),
        (".coderabbit.yaml", "maintenance"),
        ("assets/brand/health-bridge-lockup.svg", "maintenance"),
        ("docs/reference/cli.md", "maintenance"),
        ("scripts/public-release-audit.py", "catalog"),
        ("tests/guardrails/test_client_catalog.py", "catalog"),
        ("tests/guardrails/test_public_language.py", "maintenance"),
        ("assets/clients/provenance.json", "catalog"),
    ),
    "runtime": (
        ("src/health_bridge/queries/daily.py", "python"),
        ("src/health_bridge/mcp/server.py", "python"),
        ("tests/queries/test_date_boundaries.py", "python"),
    ),
    "native-helper": (
        ("ios/HealthBridgeCompanion/App/ContentView.swift", "native"),
        ("scripts/generate_brand_assets.py", "native"),
        ("tests/guardrails/test_ios_app_privacy.py", "native"),
        ("tests/guardrails/test_ios_sleep_durability.py", "native"),
        ("macos/HealthBridgeMailboxAckPublisher/main.swift", "helper"),
        ("ios/HealthBridgeCompanion/MailboxQA/MailboxQAApp.swift", "qa"),
    ),
    "shared-fallback": (
        (".github/labeler.yml", "full"),
        (".github/workflows/labels.yml", "full"),
        ("assets/brand/build.py", "full"),
        ("docs/examples/demo.py", "full"),
        (".github/linters/swiftlint.yml", "full"),
        ("src/health_bridge/mcp/types.py", "full"),
        ("ios/HealthBridgeCompanion/Sources/DeliveryProtocolV1.swift", "full"),
        ("ios/HealthBridgeCompanion/Package.swift", "full"),
        ("macos/HealthBridgeMailboxAckPublisher/Sources/main.swift", "full"),
    ),
}
UNCLASSIFIED: Final = (
    "component-versions.json",
    "ios/Foo.xcodeproj/project.pbxproj",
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


@pytest.fixture(scope="session")
def history_template(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, str]:
    repo = tmp_path_factory.mktemp("scope-base")
    _ = _git(repo, "init", "--template=", "-b", "main")
    _ = _git(repo, "config", "core.filemode", "true")
    reviewed = (name for group in SCOPED.values() for name, _ in group)
    for name in (*METADATA, *UNCLASSIFIED, *reviewed):
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        _ = path.write_text("synthetic original\n")
    return repo, _commit(repo)


def _clone_history(template: tuple[Path, str], destination: Path) -> tuple[Path, str]:
    source, base = template
    _ = _git(destination.parent, "clone", "--template=", str(source), destination.name)
    _ = _git(destination, "config", "core.filemode", "true")
    return destination, base


@pytest.fixture
def history(history_template: tuple[Path, str], tmp_path: Path) -> tuple[Path, str]:
    return _clone_history(history_template, tmp_path / "repo")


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
    _assert_push_routes(repo, base, "full")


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


@pytest.mark.parametrize("consumer", SCOPED)
def test_component_profiles_follow_reviewed_consumers(
    history_template: tuple[Path, str], tmp_path: Path, consumer: str
) -> None:
    failures: list[str] = []
    for index, (name, expected) in enumerate(SCOPED[consumer]):
        # Give every path its own committed diff against the same base.
        repo, base = _clone_history(history_template, tmp_path / str(index))
        _ = (repo / name).write_text("synthetic updated\n")
        result = _scope(repo, "classify", "pull_request", base, _commit(repo))
        if (result.returncode, result.stdout) != (0, f"{expected}\n"):
            failures.append(f"{name} expected {expected}, got {result}")
    assert not failures, "\n".join(failures)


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


def test_advanced_merge_base_requires_full_checks_and_exact_pr_head(
    history: tuple[Path, str],
) -> None:
    repo, base = history
    _ = _git(repo, "switch", "-qc", "topic")
    _ = (repo / "README.md").write_text("synthetic docs change")
    head = _commit(repo)
    _ = _git(repo, "switch", "-q", "main")
    _ = (repo / "docs/clients.md").write_text("synthetic base advance")
    _ = _commit(repo)
    _ = _git(repo, "merge", "--no-ff", "-m", "regenerated candidate", head)
    merge = _git(repo, "rev-parse", "HEAD")
    event = repo.parent / "event.json"
    output = repo.parent / "outputs"

    def route(
        *options: str,
        event_base: str = base,
        event_head: str = head,
        checkout: str = merge,
        draft: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        _ = output.write_text("")
        _ = event.write_text(
            json.dumps(
                {
                    "number": 3,
                    "action": "synchronize",
                    "pull_request": {
                        "base": {"sha": event_base, "ref": "main"},
                        "head": {"sha": event_head},
                        "draft": draft,
                    },
                }
            )
        )
        return subprocess.run(
            ["bash", str(SCRIPT), "route", *options],
            cwd=repo,
            env={
                **os.environ,
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_REF": "refs/pull/3/merge",
                "GITHUB_SHA": checkout,
                "GITHUB_EVENT_PATH": str(event),
                "GITHUB_OUTPUT": str(output),
            },
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )

    for args in [[], ["native"]]:
        result = route(*args)
        assert result.returncode == 0, result.stderr
        assert "base advanced" in result.stderr
        assert "mode=full" in output.read_text().splitlines()
    assert route(draft=True).returncode == 0
    assert "mode=draft" in output.read_text().splitlines()
    assert "draft_scope=full" in output.read_text().splitlines()
    assert route(event_base=head).returncode != 0
    assert route(event_head=base).returncode != 0
    assert route(checkout=head).returncode != 0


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


def _assert_push_routes(
    repo: Path,
    base: str,
    expected: str,
    *,
    context: tuple[str, str] = ("push", "refs/heads/main"),
    changes: dict[str, object] | None = None,
) -> None:
    event, ref = context
    after = _git(repo, "rev-parse", "HEAD")
    overrides = dict(changes or {})
    checkout = str(overrides.pop("GITHUB_SHA", after))
    payload = repo.parent / "push.json"
    _ = payload.write_text(
        json.dumps(
            {
                "before": base,
                "after": after,
                "ref": ref,
                "forced": False,
                "created": False,
                "deleted": False,
                **overrides,
            }
        )
    )
    output = repo.parent / "output"
    for options in [[], ["native"]]:
        _ = output.write_text("")
        _ = subprocess.run(
            ["bash", str(SCRIPT), "route", *options],
            cwd=repo,
            env={
                **os.environ,
                "GITHUB_EVENT_NAME": event,
                "GITHUB_EVENT_PATH": str(payload),
                "GITHUB_REF": ref,
                "GITHUB_SHA": checkout,
                "GITHUB_OUTPUT": str(output),
            },
            check=True,
            timeout=10,
        )
        assert output.read_text().splitlines() == [f"mode={expected}", "policy=release"]


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("README.md", "maintenance"),
        ("AGENTS.md", "maintenance"),
        ("docs/setup.md", "maintenance"),
        ("assets/brand/health-bridge-lockup.svg", "maintenance"),
        *((name, "maintenance") for name in METADATA),
        ("docs/clients.md", "catalog"),
        ("assets/clients/provenance.json", "catalog"),
        ("assets/clients/new.svg", "catalog"),
    ],
)
def test_verified_noncode_main_push_skips_native_and_fuzz(
    history: tuple[Path, str], name: str, expected: str
) -> None:
    repo, base = history
    _ = (repo / name).write_text("synthetic edit")
    _ = _commit(repo)
    _assert_push_routes(repo, base, expected)
    for gate, result in (
        ("native", "skipped"),
        ("fuzz", "skipped"),
        ("python", "success"),
    ):
        assert _scope(repo, "check", gate, "success", expected, result).returncode == 0


@pytest.mark.parametrize(
    "name",
    [
        "src/health_bridge/queries/daily.py",
        "ios/HealthBridgeCompanion/App/ContentView.swift",
        "macos/HealthBridgeMailboxAckPublisher/main.swift",
        "ios/HealthBridgeCompanion/MailboxQA/MailboxQAApp.swift",
        "scripts/public-release-audit.py",
        "tests/guardrails/test_client_catalog.py",
        "tests/guardrails/test_public_language.py",
        *UNCLASSIFIED,
    ],
)
def test_code_and_unknown_main_pushes_keep_both_full_profiles(
    history: tuple[Path, str], name: str
) -> None:
    repo, base = history
    _ = (repo / name).write_text("synthetic edit")
    _ = _commit(repo)
    _assert_push_routes(repo, base, "full")


def test_main_push_uses_the_complete_range(history: tuple[Path, str]) -> None:
    repo, base = history
    _ = (repo / "src/health_bridge/queries/daily.py").write_text("synthetic code")
    code = _commit(repo)
    _ = (repo / "README.md").write_text("synthetic docs")
    _ = _commit(repo)
    _assert_push_routes(repo, code, "maintenance")
    _assert_push_routes(repo, base, "full")
    _ = (repo / "ios/HealthBridgeCompanion/App/ContentView.swift").write_text("edit")
    _ = _commit(repo)
    _assert_push_routes(repo, base, "full")


@pytest.mark.parametrize(
    ("event", "ref"),
    [
        ("push", "refs/heads/other"),
        ("push", "refs/tags/ios-v1.0.0-build.1"),
        ("push", "refs/tags/receiver-v1.0.0"),
        ("schedule", "refs/heads/main"),
        ("workflow_dispatch", "refs/heads/main"),
    ],
)
def test_only_main_push_can_reduce_non_pr_checks(
    history: tuple[Path, str], event: str, ref: str
) -> None:
    repo, base = history
    _ = (repo / "README.md").write_text("synthetic edit")
    _ = _commit(repo)
    _assert_push_routes(repo, base, "full", context=(event, ref))


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("before", None),
        ("before", "0" * 40),
        ("before", "a" * 40),
        ("before", "HEAD~1"),
        ("after", None),
        ("after", "a" * 40),
        ("after", "HEAD"),
        ("GITHUB_SHA", ""),
        ("GITHUB_SHA", "HEAD"),
        ("GITHUB_SHA", "a" * 40),
        ("ref", "refs/tags/receiver-v1.0.0"),
        ("forced", True),
        ("forced", None),
        ("created", True),
        ("deleted", True),
    ],
)
def test_uncertain_main_push_payload_keeps_full_checks(
    history: tuple[Path, str], field: str, value: object
) -> None:
    repo, base = history
    _ = (repo / "README.md").write_text("synthetic edit")
    _ = _commit(repo)
    _assert_push_routes(repo, base, "full", changes={field: value})


def test_empty_and_non_ancestor_main_pushes_keep_full_checks(
    history: tuple[Path, str],
) -> None:
    repo, base = history
    _ = _git(repo, "switch", "-qc", "diverged")
    _ = (repo / "README.md").write_text("other documentation")
    other = _commit(repo)
    _ = _git(repo, "switch", "main")
    _ = _git(repo, "commit", "--allow-empty", "-qm", "empty")
    _assert_push_routes(repo, base, "full")
    _ = (repo / "README.md").write_text("synthetic edit")
    head = _commit(repo)
    _assert_push_routes(repo, head, "full")
    _assert_push_routes(repo, other, "full")


@pytest.mark.parametrize(
    ("paths", "expect_mac"),
    [
        (["docs/maintainer-guide.md"], False),
        (["README.md", "docs/new guide.md"], False),
        ([".coderabbit.yaml"], False),
        (["src/health_bridge/status.py", "tests/new.py", "pyproject.toml"], False),
        (["src/health_bridge/storage/sqlite_rows.py"], False),
        (["src/health_bridge/storage/_database_lock_files.py"], True),
        (["src/health_bridge/storage/_database_locks.py"], True),
        (["src/health_bridge/storage/_database_descriptors.py"], True),
        (["tests/storage/test_sqlite_schema.py"], True),
        (["tests/mailbox/test_importer_darwin.py"], True),
        (["tests/mailbox/importer_support.py"], True),
        (["tests/receiver/delivery_acceptance_support.py"], True),
        (["tests/receiver/test_receiver_source_binding.py"], True),
        (["tests/guardrails/test_ios_app_privacy.py"], False),
        (["tests/guardrails/test_ios_sleep_durability.py"], False),
        (
            [
                "tests/guardrails/test_ios_app_privacy.py",
                "tests/guardrails/test_ios_mailbox_ack_scanner.py",
                "tests/guardrails/test_ios_outbox_delivery_coordinator.py",
                "tests/guardrails/test_ios_unified_sync_coverage.py",
            ],
            False,
        ),
        (
            [
                "tests/guardrails/test_ios_app_privacy.py",
                "tests/receiver/test_receiver_source_binding.py",
            ],
            True,
        ),
        (["tests/guardrails/test_ios_checkpoint_workflows.py"], True),
        (["tests/guardrails/test_ios_release_scope_validation.py"], True),
        (["tests/guardrails/test_ios_unknown.py"], True),
        (["tests/guardrails/test_swift_analysis.py"], True),
        (["tests/guardrails/test_ci_workflows.py"], True),
        (["scripts/ci-scope.sh"], True),
        (["component-versions.json"], True),
        (
            [
                "macos/HealthBridgeMailboxAckPublisher/Tests/NativePairingLocalFakeTests.swift"
            ],
            True,
        ),
        (["README.md", "tests/mailbox/test_importer_darwin.py"], True),
        (["docs/maintainer-guide.md", "scripts/run-checks.sh"], True),
        (["scripts/ci/jobs.py"], True),
        (["tests/guardrails/test_check_runner.py"], True),
        ([".github/workflows/ios.yml"], True),
        (["ios/HealthBridgeCompanion/App/ContentView.swift"], True),
        (["macos/HealthBridgeMailboxAckPublisher/main.swift"], True),
        (["ios/Foo.xcodeproj/project.pbxproj"], True),
        (["fixtures/new.json"], True),
        (["src/health_bridge/contract/batch.py"], True),
        (["docs/reference/batch-v1.md"], True),
        (["docs/reference/delivery-v1.md"], True),
        (["src/health_bridge/queries/test.swift"], True),
    ],
)
def test_native_route_for_merge_candidate(
    history: tuple[Path, str],
    paths: list[str],
    *,
    expect_mac: bool,
) -> None:
    repo, base = history
    _ = _git(repo, "switch", "-qc", "topic")
    for name in paths:
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        _ = path.write_text("synthetic edit")
    head = _commit(repo)
    _ = _git(repo, "switch", "-q", "main")
    _ = _git(repo, "merge", "--no-ff", "-m", "candidate", head)
    event = repo.parent / "event.json"
    output = repo.parent / "outputs"
    _ = event.write_text(
        json.dumps(
            {
                "number": 3,
                "action": "opened",
                "pull_request": {
                    "draft": False,
                    "base": {"sha": base, "ref": "main"},
                    "head": {"sha": head},
                },
            }
        )
    )
    _ = subprocess.run(
        ["bash", str(SCRIPT), "route", "native"],
        cwd=repo,
        env={
            **os.environ,
            "GITHUB_EVENT_NAME": "pull_request",
            "GITHUB_REF": "refs/pull/3/merge",
            "GITHUB_SHA": _git(repo, "rev-parse", "HEAD"),
            "GITHUB_EVENT_PATH": str(event),
            "GITHUB_OUTPUT": str(output),
        },
        check=True,
    )
    mode = output.read_text().splitlines()[0].removeprefix("mode=")
    if not expect_mac:
        assert mode == "maintenance"
    assert (mode in {"full", "native", "combined", "qa", "helper"}) is expect_mac
    assert (
        _scope(
            repo,
            "check",
            "native",
            "success",
            mode,
            "success" if expect_mac else "skipped",
        ).returncode
        == 0
    )
