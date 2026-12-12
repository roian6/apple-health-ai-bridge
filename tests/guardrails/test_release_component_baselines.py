from __future__ import annotations

import copy
import importlib
import json
import os
import subprocess
import sys
from dataclasses import replace
from typing import TYPE_CHECKING, Protocol, cast

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_policy_fixtures import (
    REPOSITORY,
    TAG,
    ReleaseGraph,
    obj,
    policy_document,
    release_graph,
    replace_target,
)
from tests.guardrails.release_version_fixtures import (
    ROOT,
    ReleaseTree,
    commit_release_tree,
    git_output,
    write_release_tree,
)
from tests.guardrails.test_release_maintenance_policy import publish_policy, run_source

if TYPE_CHECKING:
    from collections.abc import Callable
    from pathlib import Path


class ReleaseBaselineModule(Protocol):
    pages: Callable[[Path, str, str | None], list[dict[str, JsonValue]]]

    def checkpoint_passed(
        self, repo: Path, tag: str, tag_object: str, commit: str
    ) -> bool: ...


PREFIX = f"/repos/{REPOSITORY}"
LEGACY_IOS_TAG = "ios-v1.1.1-build.50"
LEGACY_IOS_TAG_OBJECT = "15983035a95d3424f3fa32d356be71a227b49b72"
LEGACY_IOS_COMMIT = "a33218e3f4186a8cee140eb7fb7b1727959008cd"


def public_tagger_is_trusted(**identity: str) -> bool:
    completed = subprocess.run(
        [
            sys.executable,
            "-c",
            str.join(
                "",
                (
                    "import json,sys; ",
                    "from release_authority import public_tagger_is_trusted; ",
                    "print(json.dumps(public_tagger_is_trusted(**json.load(sys.stdin))))",
                ),
            ),
        ],
        input=json.dumps(identity),
        cwd=ROOT,
        env=os.environ | {"PYTHONPATH": str(ROOT / "scripts")},
        capture_output=True,
        text=True,
        check=False,
    )
    assert completed.returncode == 0, completed.stderr
    return TypeAdapter(bool).validate_json(completed.stdout)


def test_exact_legacy_ios_checkpoint_tagger_remains_trusted() -> None:
    assert public_tagger_is_trusted(
        tag=LEGACY_IOS_TAG,
        tag_object=LEGACY_IOS_TAG_OBJECT,
        commit=LEGACY_IOS_COMMIT,
        name="roian6",
        email="23256775+roian6" + "@users.noreply.github.com",
    )


@pytest.mark.parametrize(
    ("tag", "tag_object", "commit", "name", "email"),
    [
        (
            "ios-v1.1.1-build.51",
            LEGACY_IOS_TAG_OBJECT,
            LEGACY_IOS_COMMIT,
            "roian6",
            "23256775+roian6" + "@users.noreply.github.com",
        ),
        (
            LEGACY_IOS_TAG,
            "0" * 40,
            LEGACY_IOS_COMMIT,
            "roian6",
            "23256775+roian6" + "@users.noreply.github.com",
        ),
        (
            LEGACY_IOS_TAG,
            LEGACY_IOS_TAG_OBJECT,
            "0" * 40,
            "roian6",
            "23256775+roian6" + "@users.noreply.github.com",
        ),
        (
            LEGACY_IOS_TAG,
            LEGACY_IOS_TAG_OBJECT,
            LEGACY_IOS_COMMIT,
            "other-maintainer",
            "23256775+roian6" + "@users.noreply.github.com",
        ),
        (
            LEGACY_IOS_TAG,
            LEGACY_IOS_TAG_OBJECT,
            LEGACY_IOS_COMMIT,
            "roian6",
            "other.invalid",
        ),
    ],
)
def test_legacy_ios_checkpoint_tagger_exception_rejects_near_misses(
    tag: str, tag_object: str, commit: str, name: str, email: str
) -> None:
    assert not public_tagger_is_trusted(
        tag=tag,
        tag_object=tag_object,
        commit=commit,
        name=name,
        email=email,
    )


def legacy_checkpoint_evidence() -> dict[str, list[dict[str, JsonValue]]]:
    return {
        "python_runs": [
            {
                "id": 35818524207,
                "event": "push",
                "run_attempt": 1,
                "head_sha": LEGACY_IOS_COMMIT,
                "head_branch": LEGACY_IOS_TAG,
                "path": ".github/workflows/python.yml",
                "status": "completed",
                "conclusion": "failure",
                "repository": {"full_name": REPOSITORY},
            },
            {
                "id": 35695122843,
                "event": "push",
                "run_attempt": 1,
                "head_sha": LEGACY_IOS_COMMIT,
                "head_branch": "main",
                "path": ".github/workflows/python.yml",
                "status": "completed",
                "conclusion": "success",
                "repository": {"full_name": REPOSITORY},
            },
        ],
        "python_tag_jobs": [
            {
                "id": 107045187327,
                "run_id": 35818524207,
                "run_attempt": 1,
                "name": "Python quality and package checks",
                "head_sha": LEGACY_IOS_COMMIT,
                "status": "completed",
                "conclusion": "failure",
                "steps": [
                    {
                        "number": number,
                        "name": name,
                        "status": "completed",
                        "conclusion": conclusion,
                    }
                    for number, name, conclusion in (
                        (1, "Set up job", "success"),
                        (2, "Check out repository", "success"),
                        (3, "Scan Git history for credentials", "success"),
                        (4, "Set up Python", "success"),
                        (5, "Set up uv", "success"),
                        (6, "Install locked dependencies", "success"),
                        (7, "Verify iOS checkpoint tag", "failure"),
                        (8, "Run public release audit", "skipped"),
                        (9, "Check formatting", "skipped"),
                        (10, "Lint", "skipped"),
                        (11, "Type check", "skipped"),
                        (12, "Audit Python source", "skipped"),
                        (13, "Audit installed dependencies", "skipped"),
                        (14, "Test", "skipped"),
                        (15, "Build distributions", "skipped"),
                        (16, "Smoke-test built distributions", "skipped"),
                        (30, "Post Set up uv", "skipped"),
                        (31, "Post Set up Python", "skipped"),
                        (32, "Post Check out repository", "success"),
                        (33, "Complete job", "success"),
                    )
                ],
            }
        ],
        "python_main_jobs": [
            {
                "id": 101,
                "run_id": 35695122843,
                "run_attempt": 1,
                "name": "Python quality and package checks",
                "head_sha": LEGACY_IOS_COMMIT,
                "status": "completed",
                "conclusion": "success",
            }
        ],
        "ios_runs": [
            {
                "id": 35818524106,
                "event": "push",
                "run_attempt": 1,
                "head_sha": LEGACY_IOS_COMMIT,
                "head_branch": LEGACY_IOS_TAG,
                "path": ".github/workflows/ios.yml",
                "status": "completed",
                "conclusion": "success",
                "repository": {"full_name": REPOSITORY},
            }
        ],
        "ios_jobs": [
            {
                "id": 102,
                "run_id": 35818524106,
                "run_attempt": 1,
                "name": "Swift tests and unsigned app builds",
                "head_sha": LEGACY_IOS_COMMIT,
                "status": "completed",
                "conclusion": "success",
            }
        ],
    }


def checkpoint_passed_with_evidence(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    evidence: dict[str, list[dict[str, JsonValue]]],
    *,
    identity: tuple[str, str, str] = (
        LEGACY_IOS_TAG,
        LEGACY_IOS_TAG_OBJECT,
        LEGACY_IOS_COMMIT,
    ),
) -> bool:
    tag, tag_object, commit = identity
    scripts = str(ROOT / "scripts")
    inserted = scripts not in sys.path
    if inserted:
        sys.path.insert(0, scripts)
    try:
        baseline = cast(
            "ReleaseBaselineModule",
            cast("object", importlib.import_module("release_baseline")),
        )
    finally:
        if inserted:
            sys.path.remove(scripts)

    def fake_pages(_repo: Path, route: str, key: str) -> list[dict[str, JsonValue]]:
        assert key in {"workflow_runs", "jobs"}
        if "/workflows/python.yml/runs?" in route:
            return evidence["python_runs"]
        if route in {
            "/actions/runs/35818524207/attempts/1/jobs",
            "/actions/runs/35818524208/attempts/1/jobs",
            "/actions/runs/35818524207/attempts/2/jobs",
        }:
            return evidence["python_tag_jobs"]
        if "/runs/35695122843/attempts/1/jobs" in route:
            return evidence["python_main_jobs"]
        if "/workflows/ios.yml/runs?" in route:
            return evidence["ios_runs"]
        if "/runs/35818524106/attempts/1/jobs" in route:
            return evidence["ios_jobs"]
        raise AssertionError(route)

    monkeypatch.setattr(baseline, "pages", fake_pages)
    return bool(baseline.checkpoint_passed(tmp_path, tag, tag_object, commit))


def test_exact_legacy_ios_checkpoint_accepts_bound_ci_evidence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert checkpoint_passed_with_evidence(
        tmp_path, monkeypatch, legacy_checkpoint_evidence()
    )


@pytest.mark.parametrize(
    ("mutation", "value"),
    [
        ("tag_object", "0" * 40),
        ("python_tag_run_id", 35818524208),
        ("python_tag_job_id", 107045187328),
        ("python_failed_step", "Run public release audit"),
        ("python_extra_failed_job", "Unexpected extra job"),
        ("python_main_run_id", 35695122844),
        ("python_main_conclusion", "failure"),
        ("ios_conclusion", "failure"),
    ],
)
def test_legacy_ios_checkpoint_ci_exception_rejects_near_misses(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    mutation: str,
    value: str | int,
) -> None:
    evidence = copy.deepcopy(legacy_checkpoint_evidence())
    tag_object = LEGACY_IOS_TAG_OBJECT
    if mutation == "tag_object":
        assert isinstance(value, str)
        tag_object = value
    elif mutation == "python_tag_run_id":
        obj(evidence["python_runs"][0])["id"] = value
    elif mutation == "python_tag_job_id":
        obj(evidence["python_tag_jobs"][0])["id"] = value
    elif mutation == "python_failed_step":
        tag_job = obj(evidence["python_tag_jobs"][0])
        steps = tag_job["steps"]
        assert isinstance(steps, list)
        obj(steps[6])["name"] = value

    elif mutation == "python_extra_failed_job":
        evidence["python_tag_jobs"].append(
            {
                "id": 107045187329,
                "name": value,
                "head_sha": LEGACY_IOS_COMMIT,
                "status": "completed",
                "conclusion": "failure",
            }
        )
    elif mutation == "python_main_run_id":
        obj(evidence["python_runs"][1])["id"] = value
    elif mutation == "python_main_conclusion":
        obj(evidence["python_runs"][1])["conclusion"] = value
    elif mutation == "ios_conclusion":
        obj(evidence["ios_runs"][0])["conclusion"] = value
    else:
        raise AssertionError(mutation)
    assert not checkpoint_passed_with_evidence(
        tmp_path,
        monkeypatch,
        evidence,
        identity=(LEGACY_IOS_TAG, tag_object, LEGACY_IOS_COMMIT),
    )


def test_legacy_ios_checkpoint_rejects_newer_failed_python_tag_run(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    evidence = legacy_checkpoint_evidence()
    evidence["python_runs"].append(
        {
            "id": 35818524208,
            "run_attempt": 1,
            "head_sha": LEGACY_IOS_COMMIT,
            "head_branch": LEGACY_IOS_TAG,
            "path": ".github/workflows/python.yml",
            "status": "completed",
            "conclusion": "failure",
            "repository": {"full_name": REPOSITORY},
        }
    )
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    "collection", ["python_tag_jobs", "python_main_jobs", "ios_jobs"]
)
@pytest.mark.parametrize("field", ["run_id", "run_attempt"])
@pytest.mark.parametrize("value", [None, True, 2, "1"])
def test_legacy_job_binds_parent(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    collection: str,
    field: str,
    value: JsonValue,
) -> None:
    evidence = legacy_checkpoint_evidence()
    job = evidence[collection][0]
    if value is None:
        del job[field]
    else:
        job[field] = value
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    ("run_id", "attempt"), [(35818524207, 1), (35818524208, 1), (35818524207, 2)]
)
def test_success_cannot_replace_historical_python_failure(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, run_id: int, attempt: int
) -> None:
    evidence = legacy_checkpoint_evidence()
    run = evidence["python_runs"][0]
    success = run | {"id": run_id, "run_attempt": attempt, "conclusion": "success"}
    if run_id == run["id"]:
        evidence["python_runs"][0] = success
    else:
        evidence["python_runs"].append(success)
    evidence["python_tag_jobs"][0].update(
        run_id=run_id, run_attempt=attempt, conclusion="success"
    )
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize("value", [None, True, "35818524207", {}])
def test_malformed_legacy_run_id_is_rejected_cleanly(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, value: JsonValue
) -> None:
    evidence = legacy_checkpoint_evidence()
    evidence["python_runs"][0]["id"] = value
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize("collection", ["python_main_jobs", "ios_jobs"])
@pytest.mark.parametrize("job_id", [None, True, -1])
def test_passing_legacy_job_requires_numeric_identity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, collection: str, job_id: JsonValue
) -> None:
    evidence = legacy_checkpoint_evidence()
    evidence[collection][0]["id"] = job_id
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    ("collection", "index"),
    [("python_runs", 0), ("python_runs", 1), ("ios_runs", 0)],
)
def test_legacy_ios_checkpoint_rejects_boolean_run_attempts(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    collection: str,
    index: int,
) -> None:
    evidence = legacy_checkpoint_evidence()
    obj(evidence[collection][index])["run_attempt"] = True
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    ("collection", "index"),
    [("python_runs", 0), ("python_runs", 1), ("ios_runs", 0)],
)
@pytest.mark.parametrize(
    "event", [None, "workflow_dispatch", "pull_request", {"type": "push"}]
)
def test_legacy_ios_checkpoint_requires_push_event(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    collection: str,
    index: int,
    event: JsonValue,
) -> None:
    evidence = legacy_checkpoint_evidence()
    run = evidence[collection][index]
    if event is None:
        del run["event"]
    else:
        run["event"] = event
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    "mutation",
    ["truncated", "reordered", "duplicate", "extra", "malformed", "missing-steps"],
)
def test_legacy_ios_checkpoint_requires_complete_step_sequence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, mutation: str
) -> None:
    evidence = legacy_checkpoint_evidence()
    job = evidence["python_tag_jobs"][0]
    steps = job["steps"]
    assert isinstance(steps, list)
    match mutation:
        case "truncated":
            job["steps"] = steps[6:7]
        case "reordered":
            steps.reverse()
        case "duplicate":
            steps[1] = steps[0]
        case "extra":
            steps.append(steps[-1])
        case "malformed":
            steps[0] = "Set up job"
        case "missing-steps":
            del job["steps"]
        case _:
            raise AssertionError(mutation)
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("number", True),
        ("number", 1.0),
        ("number", "1"),
        ("number", 2),
        ("name", "Set up jobs"),
        ("status", "in_progress"),
        ("conclusion", "skipped"),
    ],
)
def test_legacy_ios_checkpoint_requires_exact_step_fields(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, field: str, value: JsonValue
) -> None:
    evidence = legacy_checkpoint_evidence()
    steps = evidence["python_tag_jobs"][0]["steps"]
    assert isinstance(steps, list)
    obj(steps[0])[field] = value
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


def test_legacy_ios_checkpoint_rejects_incomplete_failed_run_steps(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    evidence = legacy_checkpoint_evidence()
    tag_job = obj(evidence["python_tag_jobs"][0])
    steps = tag_job["steps"]
    assert isinstance(steps, list)
    steps.append(
        {
            "name": "Unexpected incomplete step",
            "status": "in_progress",
            "conclusion": None,
        }
    )
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


def test_legacy_ios_checkpoint_pins_the_historical_ios_run(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    evidence = legacy_checkpoint_evidence()
    obj(evidence["ios_runs"][0])["id"] = 35818524107
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize("conclusion", [[], {}], ids=["array", "object"])
def test_legacy_ios_checkpoint_rejects_malformed_step_conclusion(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, conclusion: JsonValue
) -> None:
    evidence = legacy_checkpoint_evidence()
    steps = evidence["python_tag_jobs"][0]["steps"]
    assert isinstance(steps, list)
    obj(steps[0])["conclusion"] = conclusion
    assert not checkpoint_passed_with_evidence(tmp_path, monkeypatch, evidence)


@pytest.mark.parametrize("retirement", ["exact", "missing", "wrong-object"])
def test_generic_patch_gaps_preserve_unpublished_tag_evidence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, retirement: str
) -> None:
    graph = release_graph(tmp_path, monkeypatch)
    previous, original_payload = graph, graph.read()
    new_tag = "receiver-v1.1.6"
    write_release_tree(
        graph.repo, ReleaseTree("1.1.6", new_tag, "receiver", "1.1.1", "50", "1.0.0")
    )
    graph = replace_target(graph, (graph.target,))
    for tag in (new_tag, "receiver-v1.1.5"):
        _ = git_output(
            graph.repo,
            "-c",
            "user.name=Synthetic",
            "-c",
            "user.email=synthetic",
            "tag",
            "-a",
            tag,
            "-m",
            "synthetic candidate",
            graph.target if tag == new_tag else previous.target,
        )
    oid = git_output(graph.repo, "rev-parse", new_tag)
    skipped_oid = git_output(graph.repo, "rev-parse", "receiver-v1.1.5")
    payload = TypeAdapter(dict[str, JsonValue]).validate_json(
        graph.transport.read_text().replace(TAG, new_tag).replace(graph.tag_object, oid)
    )
    payload[PREFIX + f"/git/ref/tags/{TAG}"] = original_payload[
        PREFIX + f"/git/ref/tags/{TAG}"
    ]
    payload[PREFIX + f"/git/tags/{previous.tag_object}"] = original_payload[
        PREFIX + f"/git/tags/{previous.tag_object}"
    ]
    payload[PREFIX + "/git/ref/tags/receiver-v1.1.5"] = {
        "object": {"sha": skipped_oid, "type": "tag"}
    }
    payload[PREFIX + f"/git/tags/{skipped_oid}"] = obj(
        original_payload[PREFIX + f"/git/tags/{previous.tag_object}"]
    ) | {"tag": "receiver-v1.1.5", "sha": skipped_oid}
    releases = payload[PREFIX + "/releases?per_page=100&page=1"]
    assert isinstance(releases, list)
    releases.append(
        {
            "id": 5,
            "tag_name": "receiver-v1.1.5",
            "draft": True,
            "prerelease": False,
            "published_at": None,
        }
    )
    graph.write(payload)
    graph = replace(graph, tag=new_tag, tag_object=oid)
    policy = policy_document()
    records: list[JsonValue] = [
        {
            "tag": TAG,
            "tag_object": previous.tag_object,
            "commit": previous.target,
            "reason": "synthetic failed unpublished candidate",
        },
        {
            "tag": "receiver-v1.1.5",
            "tag_object": skipped_oid,
            "commit": previous.target,
            "reason": "synthetic failed unpublished candidate",
        },
    ]
    if retirement == "missing":
        _ = records.pop()
    elif retirement == "wrong-object":
        obj(records[0])["tag_object"] = "b" * 40
    policy["retired_tags"] = records
    graph = publish_policy(graph, json.dumps(policy))
    result = run_source(graph)
    assert (result.returncode == 0) is (retirement == "exact"), result.stderr
    if retirement == "exact":
        assert json.loads(result.stdout)["baseline_commit"] == previous.base
    else:
        assert "patch gap" in result.stderr


def ios_checkpoint_graph(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> tuple[ReleaseGraph, str]:
    graph = release_graph(tmp_path, monkeypatch)
    published_receiver = graph.target
    old_ios = "ios-v1.1.1-build.50"
    tag = "ios-v1.1.1-build.51"
    _ = git_output(
        graph.repo,
        "-c",
        "user.name=Synthetic",
        "-c",
        "user.email=synthetic",
        "tag",
        "-a",
        old_ios,
        graph.base,
        "-m",
        "synthetic verified iOS checkpoint",
    )
    old_oid = git_output(graph.repo, "rev-parse", old_ios)
    write_release_tree(
        graph.repo, ReleaseTree("1.1.4", TAG, "ios", "1.1.1", "51", "1.0.0")
    )
    graph = replace_target(graph, (graph.target,))
    _ = (graph.repo / "checkpoint-followup.txt").write_text("synthetic CI followup")
    graph = replace_target(graph, (graph.target,))
    _ = git_output(
        graph.repo,
        "-c",
        "user.name=Synthetic",
        "-c",
        "user.email=synthetic",
        "tag",
        "-a",
        tag,
        "-m",
        "synthetic current iOS checkpoint",
    )
    oid = git_output(graph.repo, "rev-parse", tag)
    payload = graph.read()
    template = obj(payload[PREFIX + f"/git/tags/{graph.tag_object}"])
    for name, object_sha, commit in (
        (old_ios, old_oid, graph.base),
        (tag, oid, graph.target),
    ):
        payload[PREFIX + f"/git/ref/tags/{name}"] = {
            "object": {"sha": object_sha, "type": "tag"}
        }
        tag_record = template.copy()
        tag_record["tag"] = name
        tag_record["sha"] = object_sha
        tag_record["object"] = {"sha": commit, "type": "commit"}
        payload[PREFIX + f"/git/tags/{object_sha}"] = tag_record
    _ = git_output(
        graph.repo,
        "-c",
        "user.name=Synthetic",
        "-c",
        "user.email=synthetic",
        "tag",
        "-f",
        "-a",
        TAG,
        published_receiver,
        "-m",
        "synthetic published Receiver",
    )
    receiver_oid = git_output(graph.repo, "rev-parse", TAG)
    payload[PREFIX + f"/git/ref/tags/{TAG}"] = {
        "object": {"sha": receiver_oid, "type": "tag"}
    }
    receiver_record = template.copy()
    receiver_record["tag"] = TAG
    receiver_record["sha"] = receiver_oid
    receiver_record["object"] = {"sha": published_receiver, "type": "commit"}
    payload[PREFIX + f"/git/tags/{receiver_oid}"] = receiver_record
    payload[PREFIX + "/releases?per_page=100&page=1"] = [
        {
            "id": 4,
            "tag_name": TAG,
            "draft": False,
            "prerelease": False,
            "published_at": "2026-02-01T00:00:00Z",
        }
    ]
    payload[PREFIX + "/git/matching-refs/tags/ios-v?per_page=100&page=1"] = [
        {"ref": f"refs/tags/{old_ios}", "object": {"type": "tag", "sha": old_oid}},
        {"ref": f"refs/tags/{tag}", "object": {"type": "tag", "sha": oid}},
    ]
    for run_id, (workflow, context) in enumerate(
        {
            "python.yml": "Python quality and package checks",
            "ios.yml": "Swift tests and unsigned app builds",
        }.items(),
        900,
    ):
        route = (
            PREFIX
            + f"/actions/workflows/{workflow}/runs?head_sha={graph.base}"
            + "&event=push&per_page=100&page=1"
        )
        payload[route] = {
            "workflow_runs": [
                {
                    "id": run_id,
                    "run_attempt": 1,
                    "head_sha": graph.base,
                    "head_branch": old_ios,
                    "event": "push",
                    "path": f".github/workflows/{workflow}",
                    "status": "completed",
                    "conclusion": "success",
                    "repository": {"full_name": REPOSITORY},
                }
            ]
        }
        payload[
            PREFIX + f"/actions/runs/{run_id}/attempts/1/jobs?per_page=100&page=1"
        ] = {
            "jobs": [
                {
                    "name": context,
                    "id": run_id * 100,
                    "run_id": run_id,
                    "run_attempt": 1,
                    "steps": [
                        {
                            "name": "Verify iOS checkpoint tag",
                            "status": "completed",
                            "conclusion": "success",
                        }
                    ],
                    "head_sha": graph.base,
                    "status": "completed",
                    "conclusion": "success",
                }
            ]
        }
    graph.write(payload)
    graph = replace(graph, tag=tag, tag_object=oid)
    return graph, published_receiver


@pytest.mark.parametrize("local_tag", [False, True])
def test_ios_checkpoint_uses_independent_verified_baseline_after_branch_advance(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    local_tag: bool,
) -> None:
    graph, published_receiver = ios_checkpoint_graph(tmp_path, monkeypatch)
    if local_tag:
        key = tmp_path / "synthetic-ios-key"
        _ = subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)],
            capture_output=True,
            check=True,
        )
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
            "-f",
            "-s",
            graph.tag,
            "-m",
            "synthetic local iOS checkpoint",
        )
        graph = replace(
            graph, tag_object=git_output(graph.repo, "rev-parse", graph.tag)
        )
        payload = graph.read()
        payload["/users/roian6/ssh_signing_keys?per_page=100"] = [
            {"key": " ".join(key.with_suffix(".pub").read_text().split()[:2])}
        ]
        del payload[PREFIX + f"/git/ref/tags/{graph.tag}"]
        refs = payload[PREFIX + "/git/matching-refs/tags/ios-v?per_page=100&page=1"]
        assert isinstance(refs, list)
        refs.remove(
            next(ref for ref in refs if obj(ref)["ref"] == f"refs/tags/{graph.tag}")
        )
        graph.write(payload)
    _ = git_output(graph.repo, "checkout", "release")
    _ = (graph.repo / "later.txt").write_text("synthetic later development")
    later = commit_release_tree(graph.repo, "later release branch source")
    _ = git_output(graph.repo, "checkout", "--detach", graph.target)
    payload = graph.read()
    obj(payload[PREFIX + "/branches/release"])["commit"] = {"sha": later}
    graph.write(payload)
    policy = policy_document()
    policy["revoked_commits"] = ["a" * 40]
    graph = publish_policy(graph, json.dumps(policy))
    result = run_source(graph, local_tag=local_tag)
    assert result.returncode == 0, result.stderr
    receipt = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert receipt["baseline_commit"] == graph.base
    assert receipt["remote_tag_verification"] == (
        "pending" if local_tag else "verified"
    )
    assert obj(receipt["compatibility_baseline"])["commit"] == published_receiver
    receipt_file = tmp_path / "ios-source.json"
    _ = receipt_file.write_text(result.stdout)
    validation = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/release_tools.py"),
            "validate",
            "--repo",
            str(graph.repo),
            "--tag",
            graph.tag,
            "--tag-target-commit",
            graph.target,
            "--default-main-commit",
            graph.main,
            "--baseline-commit",
            graph.base,
            "--source-receipt",
            str(receipt_file),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert validation.returncode == 0, validation.stderr
