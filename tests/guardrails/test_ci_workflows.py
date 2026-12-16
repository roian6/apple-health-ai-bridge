import os
import re
import subprocess
from pathlib import Path
from typing import Protocol

import pytest
from coverage import Coverage
from pydantic import JsonValue, TypeAdapter
from ruamel.yaml import YAML

from health_bridge.mcp.types import JsonObject, required_list, required_object

PYTHON_WORKFLOW = Path(".github/workflows/python.yml")
IOS_WORKFLOW = Path(".github/workflows/ios.yml")
DEPENDABOT_CONFIG = Path(".github/dependabot.yml")
CHECK_RUNNER = Path("scripts/run-checks.sh")
PINNED_ACTION = re.compile(r"^\s*uses:\s*[^#\s]+@(?P<sha>[0-9a-f]{40})(?:\s+#.*)?$")


class YamlLoader(Protocol):
    def load(self, stream: str) -> JsonValue: ...


def _workflow(path: Path, loader: YamlLoader) -> JsonObject:
    return TypeAdapter(dict[str, JsonValue]).validate_python(
        loader.load(path.read_text())
    )


def test_ci_workflows_use_minimal_permissions_and_immutable_actions() -> None:
    workflows = (PYTHON_WORKFLOW, IOS_WORKFLOW)
    for workflow in workflows:
        text = workflow.read_text()
        assert "permissions:\n  contents: read" in text
        assert "npm" not in text.lower()
        uses_lines = [line for line in text.splitlines() if "uses:" in line]
        assert uses_lines
        assert all(PINNED_ACTION.match(line) for line in uses_lines)


def test_python_ci_runs_all_release_facing_python_gates() -> None:
    text = " ".join(
        (PYTHON_WORKFLOW.read_text() + CHECK_RUNNER.read_text())
        .replace("\\\n", " ")
        .split()
    )
    build_command = " ".join(  # noqa: FLY002
        (
            "uv build --build-constraints .github/release/build-constraints.txt",
            '--require-hashes --out-dir "$output/dist"',
        )
    )
    assert "runs-on: ubuntu-24.04" in text
    for command in (
        "uv sync --all-extras --dev --locked",
        "uv run python scripts/public-release-audit.py --strict",
        "uv run ruff format --check .",
        "uv run ruff check .",
        "uv run basedpyright",
        "uv run bandit -r src -q",
        "uv run pip-audit --local --skip-editable",
        "uv run pytest -q",
        "--cov --cov-config=pyproject.toml",
        "--cov-report=xml:$output/coverage.xml",
        "--cov-report=json:$output/coverage.json",
        'rm -rf -- "$output/dist"',
        build_command,
        'uv run python scripts/package-smoke.py --dist-dir "$output/dist"',
    ):
        assert command in text


def test_python_coverage_measures_all_source_and_child_process_branches() -> None:
    coverage = Coverage(config_file="pyproject.toml")

    assert coverage.get_option("run:branch") is True
    assert coverage.get_option("run:source") == ["src/health_bridge"]
    assert coverage.get_option("run:relative_files") is True
    assert coverage.get_option("run:concurrency") == ["thread", "multiprocessing"]
    assert coverage.get_option("run:patch") == ["subprocess"]
    assert not coverage.get_option("run:omit")
    assert not coverage.get_option("report:omit")


def test_ios_ci_runs_swift_tests_and_unsigned_simulator_build() -> None:
    text = IOS_WORKFLOW.read_text() + CHECK_RUNNER.read_text()
    assert "runs-on: macos-26" in text
    assert "swift test" in text
    assert "xcodebuild -project HealthBridgeCompanion.xcodeproj" in text
    assert "-sdk iphonesimulator" in text
    assert "-sdk iphoneos" in text
    assert "CODE_SIGNING_ALLOWED=NO" in text


def test_dependabot_keeps_security_updates_without_version_prs() -> None:
    text = DEPENDABOT_CONFIG.read_text()

    assert "version: 2" in text
    assert 'package-ecosystem: "pip"' in text
    assert 'package-ecosystem: "github-actions"' in text
    assert text.count('interval: "monthly"') == 2
    assert text.count("open-pull-requests-limit: 0") == 2
    assert "cooldown:" not in text
    assert "groups:" not in text


@pytest.mark.parametrize(
    "gate_case",
    [
        (
            PYTHON_WORKFLOW,
            "checks",
            "python-checks",
            "Python quality and package checks",
        ),
        (
            IOS_WORKFLOW,
            "build-and-test",
            "native-checks",
            "Swift tests and unsigned app builds",
        ),
    ],
)
@pytest.mark.parametrize(
    "result_case",
    [
        ("success", "full", "success"),
        ("success", "full", "failure"),
        ("success", "full", "cancelled"),
        ("success", "full", "skipped"),
        ("success", "maintenance", "success"),
        ("success", "maintenance", "failure"),
        ("success", "maintenance", "cancelled"),
        ("success", "maintenance", "skipped"),
        ("failure", "maintenance", "skipped"),
        ("cancelled", "full", "success"),
        ("skipped", "maintenance", "success"),
        ("success", "python", "success"),
        ("success", "python", "skipped"),
        ("success", "native", "success"),
        ("success", "native", "skipped"),
        ("success", "", "success"),
        ("success", "draft", "success"),
        ("success", "draft", "skipped"),
        ("success", "reused", "skipped"),
        ("success", "combined", "success"),
        ("success", "helper", "success"),
        ("success", "qa", "success"),
    ],
)
def test_required_gate_executes_actual_dependency_result_contract(
    gate_case: tuple[Path, str, str, str],
    result_case: tuple[str, str, str],
) -> None:
    # Given: the parsed required job and concrete scheduler dependency results.
    path, gate_id, worker_id, context = gate_case
    scope_result, mode, worker_result = result_case
    jobs = required_object(_workflow(path, YAML(typ="safe"))["jobs"])
    gate = required_object(jobs[gate_id])
    assert gate["name"] == context
    assert gate["if"] == "always()"
    dependencies = ["scope", worker_id]
    if path == PYTHON_WORKFLOW:
        dependencies.append("fuzz")
    assert gate["needs"] == dependencies
    steps = [required_object(step) for step in required_list(gate["steps"])]
    cancelled = next(step for step in steps if step.get("if") == "cancelled()")
    assert cancelled["run"] == "exit 1"
    step = steps[-1]
    assert step["env"] == {
        "SCOPE_RESULT": "${{ needs.scope.result }}",
        "MODE": "${{ needs.scope.outputs.mode }}",
        "WORKER_RESULT": f"${{{{ needs.{worker_id}.result }}}}",
    }
    command = step["run"]
    assert isinstance(command, str)
    # When: the real workflow command consumes those results.
    result = subprocess.run(
        ["/bin/bash", "-euc", command],
        env={
            **os.environ,
            "SCOPE_RESULT": scope_result,
            "MODE": mode,
            "WORKER_RESULT": worker_result,
        },
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: only the selected successful work, or justified native skip, passes.
    expected_worker = (
        "skipped"
        if path == IOS_WORKFLOW and mode in {"maintenance", "python"}
        else "success"
    )
    expected = (
        scope_result == "success"
        and mode
        in {
            "maintenance",
            "python",
            "native",
            "full",
            "combined",
            "helper",
            "qa",
        }
        and worker_result == expected_worker
    )
    assert (result.returncode == 0) is expected, result.stdout + result.stderr


def test_selection_keeps_full_events_and_uses_the_same_local_runner() -> None:
    # Given: both workflows still receive every PR and all original full events.
    python = _workflow(PYTHON_WORKFLOW, YAML(typ="safe"))
    native = _workflow(IOS_WORKFLOW, YAML(typ="safe"))
    for workflow in (python, native):
        events = required_object(workflow["on"])
        assert required_object(events["pull_request"])["types"] == [
            "opened",
            "reopened",
            "synchronize",
            "edited",
            "ready_for_review",
            "converted_to_draft",
        ]
        assert events["workflow_dispatch"] is None
        push = required_object(events["push"])
        assert push["branches"] == ["main"]
        assert push["tags"] == ["ios-v*", "receiver-v*"]
    # When: inspect which runnable workers and test steps consume the classifier.
    native_jobs = required_object(native["jobs"])
    scope_steps = required_list(required_object(native_jobs["scope"])["steps"])
    assert (
        required_object(scope_steps[-1])["run"]
        == "bash scripts/ci-scope.sh route native"
    )
    worker = required_object(native_jobs["native-checks"])
    assert worker["needs"] == "scope"
    assert worker["if"] == (
        """contains(fromJSON('["full","native","combined","qa","helper"]'), """
        "needs.scope.outputs.mode)"
    )
    python_jobs = required_object(python["jobs"])
    checks = required_object(python_jobs["python-checks"])
    assert checks["needs"] == "scope"
    steps = [required_object(step) for step in required_list(checks["steps"])]
    selected = next(
        step for step in steps if step.get("name") == "Run selected Python checks"
    )
    # Then: CI executes the shared runner using the actual classifier output.
    assert "if" not in selected
    assert selected["run"] == 'bash scripts/run-checks.sh python "$MODE"'
    assert required_object(selected["env"])["MODE"] == "${{ needs.scope.outputs.mode }}"
    native_steps = [required_object(step) for step in required_list(worker["steps"])]
    darwin = next(
        step
        for step in native_steps
        if step.get("name") == "Run Darwin storage and importer tests"
    )
    assert "if" not in darwin
    assert "continue-on-error" not in darwin
    command = str(darwin["run"])
    assert "uv run pytest -q tests/mailbox/test_importer_darwin.py" in command
    assert (
        "tests/storage/test_sqlite_schema.py::test_case_and_unicode_aliases_cannot_bypass_darwin_stable_lock"
        in command
    )
    selected_native = next(
        step
        for step in native_steps
        if step.get("name") == "Run all simulator app tests and selected native checks"
    )
    assert selected_native["run"] == 'bash scripts/run-checks.sh native-builds "$MODE"'
    assert required_object(selected_native["env"])["MODE"] == (
        "${{ needs.scope.outputs.mode }}"
    )


@pytest.mark.parametrize("available", [False, True])
def test_receiver_candidate_reuses_or_runs_native_at_pinned_checkout(
    tmp_path: Path,
    available: bool,
) -> None:
    release = _workflow(Path(".github/workflows/release.yml"), YAML(typ="safe"))
    native = required_object(required_object(release["jobs"])["ios"])
    assert native["runs-on"] == "macos-26"
    steps = [required_object(step) for step in required_list(native["steps"])]
    assert not any(
        str(step.get("uses", "")).startswith("actions/setup-python@")
        and step.get("continue-on-error") is not True
        for step in steps
    ), "Optional native evidence must not make Python setup a prerequisite for Xcode"
    lookup = next(step for step in steps if step.get("id") == "native")
    source = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    tree = subprocess.check_output(
        ["git", "rev-parse", "HEAD^{tree}"], text=True
    ).strip()
    proof = tmp_path / "python3"
    _ = proof.write_text(
        """#!/bin/sh
test "$1 $2 $3" = "-m scripts.ci.proof release" || exit 2
test "$4 $5" = "$PINNED_TARGET_COMMIT_SHA $TREE" || exit 2
test "$AVAILABLE" = yes || exit 1
echo fixture-run/attempts/2
"""
    )
    proof.chmod(0o755)
    output, summary = tmp_path / "output", tmp_path / "summary"
    command = lookup["run"]
    assert isinstance(command, str)
    _ = subprocess.run(
        ["bash", "-ec", command],
        env={
            **os.environ,
            "GITHUB_OUTPUT": str(output),
            "GITHUB_STEP_SUMMARY": str(summary),
            "PATH": f"{tmp_path}:{os.environ['PATH']}",
            "PINNED_TARGET_COMMIT_SHA": source,
            "AVAILABLE": "yes" if available else "no",
            "TREE": tree,
        },
        check=True,
    )
    assert output.read_text().strip() == f"qualified={str(available).lower()}"
    if available:
        assert tree in summary.read_text()
        assert "fixture-run/attempts/2" in summary.read_text()
    fallback = next(
        step for step in steps if "all simulator app tests" in str(step.get("name"))
    )
    assert fallback["if"] == "steps.native.outputs.qualified != 'true'"
    assert fallback["working-directory"] == "."
    assert fallback["run"] == "bash scripts/run-checks.sh native full"
