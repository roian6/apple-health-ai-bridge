from __future__ import annotations

from dataclasses import replace
from typing import TYPE_CHECKING

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_policy_fixtures import (
    BASE_TAG,
    TAG,
    ReleaseGraph,
    obj,
    release_graph,
    replace_target,
)
from tests.guardrails.release_version_fixtures import (
    ReleaseTree,
    commit_release_tree,
    git_output,
    write_release_tree,
)
from tests.guardrails.test_release_maintenance_policy import run_source
from tests.guardrails.test_release_receiver_checkpoint import (
    PREFIX,
    publish_checkpoint,
    validate,
    with_checkpoint,
)

if TYPE_CHECKING:
    from pathlib import Path


PYTHON_JOBS = PREFIX + "/actions/runs/90/attempts/1/jobs?per_page=100&page=1"


def split_jobs(payload: dict[str, JsonValue]) -> list[dict[str, JsonValue]]:
    page = obj(payload[PYTHON_JOBS])
    original = page["jobs"]
    assert isinstance(original, list)
    aggregate = obj(original[0])
    worker = aggregate.copy()
    worker.update(id=9001, name="Run Python quality and package checks")
    aggregate["steps"] = [
        {
            "name": "Verify required result",
            "status": "completed",
            "conclusion": "success",
        }
    ]
    scope = aggregate.copy()
    scope.update(id=9002, name="Select Python checks", steps=[])
    fuzz = aggregate.copy()
    fuzz.update(id=9003, name="Coverage-guided input fuzzing", steps=[])
    return [scope, worker, fuzz, aggregate]


def add_failed_builds(graph: ReleaseGraph) -> None:
    repo = graph.repo
    _ = git_output(repo, "checkout", "--detach", f"{graph.target}^")
    for build in ("55", "56"):
        write_release_tree(
            repo, ReleaseTree("1.1.3", BASE_TAG, "ios", "1.1.2", build, "1.0.0")
        )
        commit = commit_release_tree(repo, "failed checkpoint " + build)
        _ = publish_checkpoint(
            graph, f"ios-v1.1.2-build.{build}", commit, run_start=int(build) * 10
        )
        payload = graph.read()
        route = (
            PREFIX
            + f"/actions/workflows/python.yml/runs?head_sha={commit}"
            + "&event=push&per_page=100&page=1"
        )
        runs = obj(payload[route])["workflow_runs"]
        assert isinstance(runs, list)
        obj(runs[0])["conclusion"] = "failure"
        graph.write(payload)
    _ = git_output(repo, "checkout", "--detach", graph.target)


@pytest.fixture
def history(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> ReleaseGraph:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch), build="54")
    payload = graph.read()
    obj(payload[PYTHON_JOBS])["jobs"] = [*split_jobs(payload)]
    graph.write(payload)
    add_failed_builds(graph)
    return graph


def test_receiver_pins_split_checkpoint_below_failed_builds(
    history: ReleaseGraph,
) -> None:
    result = run_source(history)
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert obj(source["compatibility_baseline"])["tag"] == "ios-v1.1.2-build.54"
    assert source["baseline_commit"] == history.base
    checked = validate(history, result.stdout)
    assert checked.returncode == 0, checked.stderr


@pytest.mark.parametrize(
    ("role", "field", "value"),
    [
        (1, "run_id", 92),
        (1, "run_attempt", 2),
        (1, "head_sha", "d" * 40),
        (1, "id", 9000),
        (1, "id", 9002),
        (1, "id", True),
        (1, "conclusion", "failure"),
        (1, "steps", []),
        (1, "name", "Other checks"),
        (3, "run_id", 92),
        (3, "id", 9003),
        (3, "run_attempt", 2),
        (3, "head_sha", "e" * 40),
        (3, "conclusion", "cancelled"),
        (3, "steps", []),
    ],
)
def test_split_proof_binds_both_jobs(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    role: int,
    field: str,
    value: JsonValue,
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    payload = graph.read()
    jobs = split_jobs(payload)
    jobs[role][field] = value
    obj(payload[PYTHON_JOBS])["jobs"] = [*jobs]
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1
    assert "receiver scope" in result.stderr


@pytest.mark.parametrize(
    "case", ["worker", "aggregate", "step", "mixed", "missing", "failed-step"]
)
def test_split_proof_rejects_ambiguous_or_absent_signing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, case: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    payload = graph.read()
    jobs = split_jobs(payload)
    steps = jobs[1]["steps"]
    assert isinstance(steps, list)
    if case in {"worker", "aggregate"}:
        extra = jobs[1 if case == "worker" else 3].copy()
        extra["id"] = 9999
        jobs.append(extra)
    elif case == "step":
        steps.append(steps[0])
    elif case == "mixed":
        jobs[3]["steps"] = steps
    elif case == "missing":
        del jobs[1]
    else:
        obj(steps[0])["conclusion"] = "skipped"
    obj(payload[PYTHON_JOBS])["jobs"] = [*jobs]
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1
    assert "receiver scope" in result.stderr


@pytest.mark.parametrize("build", ["55", "56", "57"])
@pytest.mark.parametrize("coordinated", [False, True])
def test_failed_build_numbers_stay_reserved(
    history: ReleaseGraph, build: str, coordinated: bool
) -> None:
    repo = history.repo
    release = (
        ReleaseTree("1.1.4", TAG, "coordinated", "1.1.3", build, "1.0.0")
        if coordinated
        else ReleaseTree("1.1.3", BASE_TAG, "ios", "1.1.3", build, "1.0.0")
    )
    write_release_tree(repo, release)
    graph = replace_target(history, (history.target,))
    if not coordinated:
        tag = f"ios-v1.1.3-build.{build}"
        _ = git_output(
            repo,
            "-c",
            "user.name=Synthetic",
            "-c",
            "user.email=synthetic",
            "tag",
            "-a",
            tag,
            "-m",
            "proposed app",
        )
        oid = git_output(repo, "rev-parse", tag)
        payload = graph.read()
        record = obj(payload[PREFIX + f"/git/tags/{graph.tag_object}"]).copy()
        record.update(sha=oid, tag=tag)
        payload[PREFIX + f"/git/tags/{oid}"] = record
        payload[PREFIX + f"/git/ref/tags/{tag}"] = {
            "object": {"type": "tag", "sha": oid}
        }
        graph.write(payload)
        graph = replace(graph, tag=tag, tag_object=oid)
    result = run_source(graph)
    if build == "57":
        assert result.returncode == 0, result.stderr
        source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
        assert obj(source["baseline"])["tag"] == (
            BASE_TAG if coordinated else "ios-v1.1.2-build.54"
        )
    else:
        assert result.returncode == 1
        assert "reserved" in result.stderr
