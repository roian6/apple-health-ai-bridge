import os
import re
import subprocess
from functools import cache
from pathlib import Path
from typing import Protocol

import pytest
from coverage import Coverage
from pydantic import JsonValue, TypeAdapter
from ruamel.yaml import YAML
from scripts.ci.jobs import NATIVE_WORKERS

from health_bridge.mcp.types import JsonObject, required_list, required_object

PYTHON_WORKFLOW = Path(".github/workflows/python.yml")
IOS_WORKFLOW = Path(".github/workflows/ios.yml")
PYPI_WORKFLOW = Path(".github/workflows/publish-pypi.yml")
DEPENDABOT_CONFIG = Path(".github/dependabot.yml")
CHECK_RUNNER = Path("scripts/run-checks.sh")
PINNED_ACTION = re.compile(r"^\s*uses:\s*[^#\s]+@(?P<sha>[0-9a-f]{40})(?:\s+#.*)?$")


class YamlLoader(Protocol):
    def load(self, stream: str) -> JsonValue: ...


@cache
def _workflow(path: Path) -> JsonObject:
    return _load_workflow(path, YAML(typ="safe"))


def _load_workflow(path: Path, loader: YamlLoader) -> JsonObject:
    return TypeAdapter(dict[str, JsonValue]).validate_python(
        loader.load(path.read_text())
    )


def test_ci_workflows_use_minimal_permissions_and_immutable_actions() -> None:
    workflows = (PYTHON_WORKFLOW, IOS_WORKFLOW, PYPI_WORKFLOW)
    for workflow in workflows:
        text = workflow.read_text()
        if workflow == PYPI_WORKFLOW:
            assert _workflow(workflow)["permissions"] == {}
        else:
            assert "permissions:\n  contents: read" in text
        if workflow == IOS_WORKFLOW:
            assert "npm" not in text.lower()
        uses_lines = [line for line in text.splitlines() if "uses:" in line]
        assert uses_lines
        assert all(PINNED_ACTION.match(line) for line in uses_lines)


@pytest.mark.parametrize(
    ("ref", "allowed"),
    [
        ("refs/tags/receiver-v9.0.0", True),
        ("refs/heads/receiver-v9.0.0", False),
        ("refs/tags/receiver-v9.0.0-rc.1", False),
        ("refs/tags/v9.0.0", False),
        ("refs/tags/receiver-v09.0.0", False),
    ],
)
def test_pypi_dispatch_requires_stable_tag(ref: str, allowed: bool) -> None:
    jobs = required_object(_workflow(PYPI_WORKFLOW)["jobs"])
    steps = required_list(required_object(jobs["verify"])["steps"])
    script = required_object(steps[0])["run"]
    assert isinstance(script, str)
    repository = "roian6/apple-health-ai-bridge"
    result = subprocess.run(
        ["bash", "-c", script],
        env={
            "GITHUB_REPOSITORY": repository,
            "GITHUB_REF": ref,
            "GITHUB_REF_NAME": ref.rsplit("/", 1)[-1],
            "GITHUB_WORKFLOW_REF": f"{repository}/{PYPI_WORKFLOW}@{ref}",
            "GITHUB_SHA": "a" * 40,
            "GITHUB_WORKFLOW_SHA": "a" * 40,
            "RELEASE_ID": "42",
        },
        check=False,
    )
    assert (result.returncode == 0) is allowed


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
        "npm --prefix node-cli ci --ignore-scripts --no-audit --no-fund",
        "npm --prefix node-cli test",
        "uv run python scripts/stage-clack.py",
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


NATIVE_RESULTS = {
    "SHARD_1": "simulator-1",
    "SHARD_2": "simulator-2",
    "CORE": "core",
    "APPS": "apps",
}


def test_ios_workers_are_independent_and_match_release_proof() -> None:
    workflow = _workflow(IOS_WORKFLOW)
    jobs = required_object(workflow["jobs"])
    assert set(jobs) == {"scope", "build-and-test", *NATIVE_RESULTS.values()}
    assert required_object(jobs["scope"])["name"] == "Select native checks"
    assert (
        required_object(required_object(jobs["scope"])["outputs"])["attempt"]
        == "${{ github.run_attempt }}"
    )
    assert workflow["permissions"] == {"contents": "read"}
    prefix = 'bash scripts/run-checks.sh native-builds "$MODE" '
    lanes = {
        "simulator-1": ["shard-1"],
        "simulator-2": ["shard-2"],
        "core": ["helper", "swift"],
        "apps": ["shipping-simulator", "shipping-device", "qa-simulator", "qa-device"],
    }
    assert {str(required_object(jobs[key])["name"]) for key in lanes} == set(
        NATIVE_WORKERS
    )
    for key, expected in lanes.items():
        worker = required_object(jobs[key])
        assert worker["runs-on"] == "macos-26"
        assert worker["needs"] == "scope"
        assert worker["if"] == (
            """contains(fromJSON('["full","native","combined","qa","helper"]'), """
            "needs.scope.outputs.mode)"
        )
        assert "permissions" not in worker
        assert "continue-on-error" not in worker
        assert (
            required_object(worker["env"])["MODE"] == "${{ needs.scope.outputs.mode }}"
        )
        steps = [required_object(step) for step in required_list(worker["steps"])]
        assert all(
            "if" not in step and "continue-on-error" not in step for step in steps
        )
        assert required_object(steps[0]["with"])["persist-credentials"] is False
        assert (
            steps[1]["name"] == "Source-v1 ${{ github.sha }} ${{ github.run_attempt }}"
        )
        assert "GITHUB_SHA" in str(steps[1]["run"])
        assert [
            str(step["run"]).removeprefix(prefix)
            for step in steps
            if str(step.get("run")).startswith(prefix)
        ] == expected
        required = NATIVE_WORKERS[str(worker["name"])]
        assert {str(step["name"]) for step in steps if "id" in step} == required | {
            str(steps[1]["name"])
        }
        outcomes = [
            f"steps.{step['id']}.outcome == 'success'" for step in steps if "id" in step
        ]
        assert required_object(worker["outputs"])["attempt"] == (
            "${{ " + " && ".join(outcomes) + " && github.run_attempt || '' }}"
        )
    text = IOS_WORKFLOW.read_text()
    assert "actions/cache" not in text
    assert "enable-cache: false" in text
    assert "upload-artifact" not in text
    assert "download-artifact" not in text


def test_dependabot_keeps_security_updates_without_version_prs() -> None:
    text = DEPENDABOT_CONFIG.read_text()

    assert "version: 2" in text
    assert 'package-ecosystem: "pip"' in text
    assert 'package-ecosystem: "github-actions"' in text
    assert 'package-ecosystem: "npm"\n    directory: "/node-cli"' in text
    assert text.count('interval: "monthly"') == 3
    assert text.count("open-pull-requests-limit: 0") == 3
    assert "cooldown:" not in text
    assert "groups:" not in text


GATE_RESULTS = {
    "full": (
        ("success", "full", "success"),
        ("success", "full", "failure"),
        ("success", "full", "cancelled"),
        ("success", "full", "skipped"),
    ),
    "maintenance": (
        ("success", "maintenance", "success"),
        ("success", "maintenance", "failure"),
        ("success", "maintenance", "cancelled"),
        ("success", "maintenance", "skipped"),
    ),
    "component": (
        ("success", "python", "success"),
        ("success", "python", "skipped"),
        ("success", "native", "success"),
        ("success", "native", "skipped"),
        ("success", "combined", "success"),
        ("success", "helper", "success"),
        ("success", "qa", "success"),
    ),
    "invalid": (
        ("failure", "maintenance", "skipped"),
        ("cancelled", "full", "success"),
        ("skipped", "maintenance", "success"),
        ("success", "", "success"),
        ("success", "draft", "success"),
        ("success", "draft", "skipped"),
        ("success", "reused", "skipped"),
    ),
}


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
            "simulator-1",
            "Swift tests and unsigned app builds",
        ),
    ],
)
@pytest.mark.parametrize("family", GATE_RESULTS)
def test_required_gate_executes_actual_dependency_result_contract(
    gate_case: tuple[Path, str, str, str],
    family: str,
) -> None:
    # Given: the parsed required job and concrete scheduler dependency results.
    path, gate_id, worker_id, context = gate_case
    jobs = required_object(_workflow(path)["jobs"])
    gate = required_object(jobs[gate_id])
    assert gate["name"] == context
    assert gate["if"] == "always()"
    workers = NATIVE_RESULTS if path == IOS_WORKFLOW else {"WORKER_RESULT": worker_id}
    dependencies = ["scope", *workers.values()]
    if path == PYTHON_WORKFLOW:
        dependencies.extend(["fuzz", "clack"])
    assert gate["needs"] == dependencies
    steps = [required_object(step) for step in required_list(gate["steps"])]
    cancelled = next(step for step in steps if step.get("if") == "cancelled()")
    assert cancelled["run"] == "exit 1"
    step = steps[-1]
    expected_env = {
        "SCOPE_RESULT": "${{ needs.scope.result }}",
        "MODE": "${{ needs.scope.outputs.mode }}",
        **{key: f"${{{{ needs.{job}.result }}}}" for key, job in workers.items()},
    }
    if path == IOS_WORKFLOW:
        expected_env["SCOPE_ATTEMPT"] = "${{ needs.scope.outputs.attempt }}"
        expected_env["ATTEMPTS"] = ":".join(
            f"${{{{ needs.{job}.outputs.attempt }}}}" for job in workers.values()
        )
    assert step["env"] == expected_env
    command = step["run"]
    assert isinstance(command, str)
    failures: list[str] = []
    for case in GATE_RESULTS[family]:
        result = _run_gate(command, workers, case)
        expected = _gate_should_pass(path, case)
        if (result.returncode == 0) != expected:
            failures.append(f"{path} {case} expected pass={expected}, got {result}")
    assert not failures, "\n".join(failures)


def _run_gate(
    command: str, workers: dict[str, str], case: tuple[str, str, str]
) -> subprocess.CompletedProcess[str]:
    scope_result, mode, worker_result = case
    return subprocess.run(
        ["/bin/bash", "-euc", command],
        env={
            **os.environ,
            "SCOPE_RESULT": scope_result,
            "MODE": mode,
            **dict.fromkeys(workers, worker_result),
            "GITHUB_EVENT_NAME": "pull_request",
            "GITHUB_RUN_ATTEMPT": "2",
            "SCOPE_ATTEMPT": "2",
            "ATTEMPTS": "2:2:2:2" if worker_result == "success" else ":::",
        },
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )


def _gate_should_pass(path: Path, case: tuple[str, str, str]) -> bool:
    scope_result, mode, worker_result = case
    expected_worker = (
        "skipped"
        if path == IOS_WORKFLOW and mode in {"maintenance", "python"}
        else "success"
    )
    return (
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


def test_native_push_gate_rejects_one_bad_worker_or_incomplete_attempt() -> None:
    jobs = required_object(_workflow(IOS_WORKFLOW)["jobs"])
    gate = required_object(jobs["build-and-test"])
    step = required_object(required_list(gate["steps"])[-1])
    assert step["name"] == "Verify required result"
    command = str(step["run"])

    def passed(**changes: str) -> bool:
        env = {
            **os.environ,
            **dict.fromkeys(NATIVE_RESULTS, "success"),
            "SCOPE_RESULT": "success",
            "MODE": "full",
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_RUN_ATTEMPT": "2",
            "SCOPE_ATTEMPT": "2",
            "ATTEMPTS": "2:2:2:2",
            **changes,
        }
        result = subprocess.run(
            ["bash", "-c", command], env=env, check=False, timeout=10
        )
        return result.returncode == 0

    assert passed()
    assert not passed(SCOPE_ATTEMPT="1")
    assert not passed(SCOPE_ATTEMPT="")
    for index, key in enumerate(NATIVE_RESULTS):
        for bad in ("failure", "cancelled", "skipped", ""):
            assert not passed(**{key: bad})
        for stale in ("1", ""):
            attempts = ["2"] * 4
            attempts[index] = stale
            assert not passed(ATTEMPTS=":".join(attempts))
    skipped = dict.fromkeys(NATIVE_RESULTS, "skipped")
    for mode in ("maintenance", "catalog"):
        assert passed(MODE=mode, **skipped)
        assert not passed(MODE=mode, SCOPE_ATTEMPT="1", **skipped)
        assert not passed(MODE=mode, SCOPE_ATTEMPT="", **skipped)
        assert not passed(MODE=mode, GITHUB_REF="refs/tags/ios-v1", **skipped)
        assert not passed(MODE=mode, GITHUB_EVENT_NAME="schedule", **skipped)
        assert not passed(MODE=mode, **{**skipped, "CORE": "failure"})
    assert not passed(MODE="python", **skipped)


def test_selection_keeps_full_events_and_uses_the_same_local_runner() -> None:
    # Given: both workflows still receive every PR and all original full events.
    python = _workflow(PYTHON_WORKFLOW)
    native = _workflow(IOS_WORKFLOW)
    for workflow in (python, native):
        scope = required_object(required_object(workflow["jobs"])["scope"])
        checkout = required_object(required_list(scope["steps"])[0])
        assert required_object(checkout["with"])["fetch-depth"] == 0
        assert required_object(checkout["with"])["persist-credentials"] is False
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
    worker = required_object(native_jobs["core"])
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
    swift = next(step for step in native_steps if step.get("id") == "swift")
    swift_env = required_object(swift["env"])
    assert swift_env["HEALTH_BRIDGE_FIFO_STRESS"] == "1"
    assert swift_env["HEALTH_BRIDGE_REQUIRE_SYSTEM_KEYCHAIN_TESTS"] == "1"


@pytest.mark.parametrize(("passed", "skipped"), [(6, 0), (6, 1), (7, 0)])
def test_darwin_step_rejects_incomplete_pytest_success(
    tmp_path: Path, passed: int, skipped: int
) -> None:
    jobs = required_object(_workflow(IOS_WORKFLOW)["jobs"])
    steps = [
        required_object(step)
        for step in required_list(required_object(jobs["core"])["steps"])
    ]
    step = next(step for step in steps if step.get("id") == "darwin")
    uv = tmp_path / "uv"
    _ = uv.write_text(
        """#!/bin/bash
case "$1 $2" in
  "sync --all-extras") exit 0 ;;
  "run pytest")
    output="${!#}"
    cp "$RUNNER_TEMP/fixture.xml" "${output#--junitxml=}" ;;
  "run python") shift; exec "$@" ;;
  *) exit 2 ;;
esac
"""
    )
    uv.chmod(0o755)
    _ = (tmp_path / "fixture.xml").write_text(
        "<testsuite>"
        + "<testcase/>" * passed
        + "<testcase><skipped/></testcase>" * skipped
        + "</testsuite>"
    )
    result = subprocess.run(
        ["bash", "-ec", str(step["run"])],
        env={
            **os.environ,
            "PATH": f"{tmp_path}:{os.environ['PATH']}",
            "RUNNER_TEMP": str(tmp_path),
        },
        check=False,
        timeout=10,
    )
    assert (result.returncode == 0) is (passed >= 7 and not skipped)


@pytest.mark.parametrize("available", [False, True])
def test_receiver_candidate_reuses_or_runs_native_at_pinned_checkout(
    tmp_path: Path,
    available: bool,
) -> None:
    release = _workflow(Path(".github/workflows/release.yml"))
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


@pytest.mark.parametrize("result", ["success", "failure", "cancelled", "skipped"])
def test_python_aggregate_requires_clack_matrix(result: str) -> None:
    jobs = required_object(_workflow(PYTHON_WORKFLOW)["jobs"])
    worker = required_object(jobs["clack"])
    assert worker["permissions"] == {"contents": "read"}
    assert "continue-on-error" not in worker
    assert "if" not in worker
    steps = required_list(required_object(jobs["checks"])["steps"])
    check = next(
        required_object(s)
        for s in steps
        if required_object(s)["name"] == "Verify Clack result"
    )
    assert check["env"] == {"RESULT": "${{ needs.clack.result }}"}
    assert "if" not in check
    verdict = subprocess.run(
        ["bash", "-ec", str(check["run"])], env={"RESULT": result}, check=False
    )
    assert (verdict.returncode == 0) == (result == "success")
