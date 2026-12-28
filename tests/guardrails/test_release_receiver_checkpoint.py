from __future__ import annotations

import json
from dataclasses import replace
from typing import TYPE_CHECKING

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_cli import run_release_tool
from tests.guardrails.release_policy_fixtures import (
    BASE_TAG,
    CHECKS,
    POLICY,
    REPOSITORY,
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
from tests.guardrails.test_release_candidate import download, sign_candidate
from tests.guardrails.test_release_candidate_packet import build_packet
from tests.guardrails.test_release_maintenance_policy import publish_policy, run_source

if TYPE_CHECKING:
    from pathlib import Path
    from subprocess import CompletedProcess

PREFIX = f"/repos/{REPOSITORY}"
REFS = PREFIX + "/git/matching-refs/tags/ios-v?per_page=100&page=1"
APP = "ios-v1.1.2-build.56"


def publish_checkpoint(
    graph: ReleaseGraph, tag: str, commit: str, *, run_start: int = 90
) -> str:
    repo = graph.repo
    _ = git_output(
        repo,
        "-c",
        "user.name=Synthetic",
        "-c",
        "user.email=synthetic",
        "tag",
        "-f",
        "-a",
        tag,
        commit,
        "-m",
        "synthetic " + graph.target,
    )
    oid = git_output(repo, "rev-parse", tag)
    payload = graph.read()
    ref: dict[str, JsonValue] = {"type": "tag", "sha": oid}
    refs = payload[REFS]
    assert isinstance(refs, list)
    name = f"refs/tags/{tag}"
    refs[:] = [entry for entry in refs if obj(entry)["ref"] != name]
    refs.append({"ref": name, "object": ref})
    payload[PREFIX + f"/git/ref/tags/{tag}"] = {"object": ref}
    base_oid = git_output(repo, "rev-parse", BASE_TAG)
    record = obj(payload[PREFIX + f"/git/tags/{base_oid}"]).copy()
    record.update(sha=oid, tag=tag, object={"type": "commit", "sha": commit})
    payload[PREFIX + f"/git/tags/{oid}"] = record
    payload[PREFIX + f"/commits/{commit}"] = obj(
        payload[PREFIX + f"/commits/{graph.target}"]
    ) | {"sha": commit}
    for run_id, (name, workflow) in enumerate(CHECKS.items(), run_start):
        route = (
            PREFIX
            + f"/actions/workflows/{workflow}/runs?head_sha={commit}"
            + "&event=push&per_page=100&page=1"
        )
        payload[route] = {
            "workflow_runs": [
                {
                    "id": run_id,
                    "run_attempt": 1,
                    "event": "push",
                    "head_sha": commit,
                    "head_branch": tag,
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
                    "name": name,
                    "head_sha": commit,
                    "status": "completed",
                    "conclusion": "success",
                }
            ]
        }
    graph.write(payload)
    return oid


def with_checkpoint(
    graph: ReleaseGraph, version: str = "1.1.2", build: str = "56"
) -> ReleaseGraph:
    repo = graph.repo
    _ = git_output(repo, "checkout", "--detach", graph.base)
    _ = git_output(repo, "restore", "--source", graph.target, "--", POLICY)
    write_release_tree(
        repo, ReleaseTree("1.1.3", BASE_TAG, "ios", version, build, "1.0.0")
    )
    _ = (repo / "ios/App.swift").write_text("// verified app\n")
    checkpoint = commit_release_tree(repo, "independent iOS build")
    _ = publish_checkpoint(graph, f"ios-v{version}-build.{build}", checkpoint)
    write_release_tree(
        repo, ReleaseTree("1.1.4", TAG, "receiver", version, build, "1.0.0")
    )
    return replace_target(graph, (checkpoint,))


def validate(graph: ReleaseGraph, source: str) -> CompletedProcess[str]:
    path = graph.transport.parent / "source.json"
    _ = path.write_text(source)
    return run_release_tool(
        "validate",
        "--repo",
        str(graph.repo),
        "--tag",
        graph.tag,
        "--source-receipt",
        str(path),
    )


def add_checkpoint(graph: ReleaseGraph, build: str, kind: str) -> None:
    repo = graph.repo
    _ = git_output(repo, "checkout", "--detach", graph.base)
    _ = git_output(repo, "restore", "--source", graph.target, "--", POLICY)
    version = "1.1.2" if kind in {"receiver", "identity", "scope"} else "1.1.3"
    release = ReleaseTree(
        version,
        f"receiver-v{version}",
        "receiver" if kind == "scope" else "ios",
        "1.1.2",
        "60" if kind == "identity" else build,
        "1.0.1" if kind == "protocol" else "1.0.0",
    )
    write_release_tree(repo, release)
    index = repo / "component-versions.json"
    if kind == "malformed":
        _ = index.write_text("{}")
    elif kind in {"schema", "empty-schema"}:
        schema = "health_bridge.batch.v2" if kind == "schema" else ""
        for path in (index, repo / "fixtures/health_bridge_batch_v1.synthetic.json"):
            _ = path.write_text(
                path.read_text().replace("health_bridge.batch.v1", schema)
            )
    commit = commit_release_tree(repo, "synthetic checkpoint " + build)
    _ = publish_checkpoint(
        graph, f"ios-v1.1.2-build.{build}", commit, run_start=int(build) * 10
    )
    _ = git_output(repo, "checkout", "--detach", graph.target)


@pytest.mark.parametrize("build", ["49", "50"])
@pytest.mark.parametrize("has_match", [True, False])
def test_receiver_skips_higher_marketing_version_without_build_advance(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, build: str, has_match: bool
) -> None:
    graph = release_graph(tmp_path, monkeypatch)
    if has_match:
        graph = with_checkpoint(graph, version="1.1.1", build="54")
    add_checkpoint(graph, build, "compatible")
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert source["baseline_commit"] == graph.base
    pin = source["compatibility_baseline"]
    if has_match:
        assert obj(pin)["tag"] == "ios-v1.1.1-build.54"
    else:
        assert pin is None


@pytest.mark.parametrize("kind", ["receiver", "protocol", "schema"])
@pytest.mark.parametrize("has_match", [True, False])
def test_receiver_ignores_only_unrelated_verified_checkpoints(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, kind: str, has_match: bool
) -> None:
    graph = release_graph(tmp_path, monkeypatch)
    if has_match:
        graph = with_checkpoint(graph, build="54")
        add_checkpoint(graph, "53", "compatible")
    add_checkpoint(graph, "57", kind)
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert source["baseline_commit"] == graph.base
    if has_match:
        pin = obj(source["compatibility_baseline"])
        assert pin["tag"] == "ios-v1.1.2-build.54"
        assert pin["commit"] == git_output(graph.repo, "rev-parse", "HEAD^")
    else:
        assert source["compatibility_baseline"] is None
    checked = validate(graph, result.stdout)
    assert checked.returncode == 0, checked.stderr


@pytest.mark.parametrize(
    "kind", ["malformed", "empty-schema", "identity", "scope", "moved", "unsigned"]
)
def test_invalid_newer_checkpoint_cannot_trigger_fallback(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, kind: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch), build="54")
    add_checkpoint(graph, "57", "receiver" if kind in {"moved", "unsigned"} else kind)
    payload = graph.read()
    if kind == "moved":
        refs = payload[REFS]
        assert isinstance(refs, list)
        obj(obj(refs[-1])["object"])["sha"] = "a" * 40
    elif kind == "unsigned":
        commit = git_output(graph.repo, "rev-parse", "ios-v1.1.2-build.57^{commit}")
        del obj(obj(payload[PREFIX + f"/commits/{commit}"])["commit"])["verification"]
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1, result.stdout
    assert "missing route" not in result.stderr


@pytest.mark.parametrize("version", ["1.1.1", "1.1.2"])
def test_receiver_reuses_independent_checkpoint(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, version: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch), version)
    result = run_source(graph, process=True)
    assert result.returncode == 0, result.stderr
    validation = validate(graph, result.stdout)
    assert validation.returncode == 0, validation.stderr
    receipt = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert receipt["baseline_commit"] == graph.base
    assert obj(receipt["baseline"])["release_id"] == 3
    tag = f"ios-v{version}-build.56"
    assert receipt["compatibility_baseline"] == {
        "tag": tag,
        "tag_object": git_output(graph.repo, "rev-parse", tag),
        "commit": git_output(graph.repo, "rev-parse", "HEAD^"),
        "release_id": None,
    }


def test_receiver_rechecks_changed_checkpoint_object(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    previous = git_output(graph.repo, "rev-parse", APP)
    assert (
        publish_checkpoint(graph, APP, git_output(graph.repo, "rev-parse", "HEAD^"))
        != previous
    )
    validation = validate(graph, result.stdout)
    assert validation.returncode == 1
    assert "stale" in validation.stderr


def following_receiver(graph: ReleaseGraph) -> ReleaseGraph:
    """Publish the synthetic candidate and start a new PR retaining its app."""
    previous = graph.read()
    tag = "receiver-v1.1.5"
    index = TypeAdapter(dict[str, JsonValue]).validate_json(
        (graph.repo / "component-versions.json").read_bytes()
    )
    app = obj(index["ios_companion"])
    write_release_tree(
        graph.repo,
        ReleaseTree(
            "1.1.5",
            tag,
            "receiver",
            str(app["marketing_version"]),
            str(app["build"]),
            "1.0.0",
        ),
    )
    following = replace_target(replace(graph, tag=tag), (graph.target,))
    payload = following.read()
    prefix = PREFIX + "/git/ref/tags/"
    payload[prefix + tag] = payload[prefix + TAG]
    obj(payload[PREFIX + f"/git/tags/{following.tag_object}"])["tag"] = tag
    for route in (prefix + TAG, PREFIX + f"/git/tags/{graph.tag_object}"):
        payload[route] = previous[route]
    releases = payload[PREFIX + "/releases?per_page=100&page=1"]
    assert isinstance(releases, list)
    releases.append(
        {
            "id": 4,
            "tag_name": TAG,
            "draft": False,
            "prerelease": False,
            "published_at": "2026-01-02T00:00:00Z",
        }
    )
    following.write(payload)
    return replace(following, base=graph.target)


@pytest.fixture
def retained_app(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> ReleaseGraph:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    _ = (graph.repo / "ios/App.swift").write_text("// unreleased refactor\n")
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    return following_receiver(graph)


def test_unchanged_receiver_chain_can_reuse_its_original_app_tree(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    graph = following_receiver(release_graph(tmp_path, monkeypatch))
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert source["compatibility_baseline"] is None
    assert validate(graph, result.stdout).returncode == 0


@pytest.mark.parametrize("restore", [False, True])
def test_coordinated_reuse_checks_retained_app_source(
    retained_app: ReleaseGraph, *, restore: bool
) -> None:
    graph = retained_app
    if restore:
        _ = git_output(graph.repo, "restore", "--source", APP, "--", "ios")
    write_release_tree(
        graph.repo,
        ReleaseTree("1.1.5", graph.tag, "coordinated", "1.1.2", "56", "1.0.1"),
    )
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    if not restore:
        assert result.returncode == 1
        assert "iOS source tree" in result.stderr
        return
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert obj(source["compatibility_baseline"])["tag"] == APP
    checked = validate(graph, result.stdout)
    assert checked.returncode == 0, checked.stderr


@pytest.mark.parametrize("failure", ["swift", "revoked", "missing"])
def test_retained_app_cannot_fall_back_to_unreleased_tree(
    retained_app: ReleaseGraph, failure: str
) -> None:
    graph = retained_app
    first = run_source(graph)
    assert first.returncode == 0, first.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(first.stdout)
    pin = obj(source["compatibility_baseline"])
    assert pin["tag"] == APP
    if failure == "revoked":
        policy = TypeAdapter(dict[str, JsonValue]).validate_json(
            (graph.repo / POLICY).read_bytes()
        )
        policy["revoked_tag_objects"] = [pin["tag_object"]]
        graph = publish_policy(graph, json.dumps(policy))
    else:
        payload = graph.read()
        if failure == "missing":
            payload[REFS] = []
        else:
            route = (
                f"{PREFIX}/actions/workflows/ios.yml/runs?head_sha={pin['commit']}"
                "&event=push&per_page=100&page=1"
            )
            runs = obj(payload[route])["workflow_runs"]
            assert isinstance(runs, list)
            obj(runs[0])["conclusion"] = "failure"
        graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1, result.stdout
    assert "independent iOS checkpoint" in result.stderr


@pytest.mark.parametrize("drift", [False, True])
@pytest.mark.parametrize("independent", [False, True])
def test_coordinated_protocol_update_preserves_verified_app_tree(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, drift: bool, independent: bool
) -> None:
    graph = release_graph(tmp_path, monkeypatch)
    version, build = "1.1.1", "50"
    if independent:
        graph = with_checkpoint(graph)
        add_checkpoint(graph, "57", "protocol")
        version, build = "1.1.2", "56"
    write_release_tree(
        graph.repo, ReleaseTree("1.1.4", TAG, "coordinated", version, build, "1.0.1")
    )
    if drift:
        _ = (graph.repo / "ios/App.swift").write_text("// changed app\n")
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    if drift:
        assert result.returncode == 1
        assert "iOS source tree" in result.stderr
        return
    assert result.returncode == 0, result.stderr
    validated = validate(graph, result.stdout)
    assert validated.returncode == 0, validated.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert source["baseline_commit"] == graph.base
    if independent:
        assert source["compatibility_baseline"] == {
            "tag": APP,
            "tag_object": git_output(graph.repo, "rev-parse", APP),
            "commit": git_output(graph.repo, "rev-parse", APP + "^{commit}"),
            "release_id": None,
        }
    else:
        assert source["compatibility_baseline"] is None


@pytest.mark.parametrize(
    ("version", "build", "error"),
    [
        ("1.1.1", "50", "reserved build 57"),
        ("1.1.2", "57", "reserved build 57"),
        ("1.1.1", "58", "must advance"),
        ("1.1.2", "58", None),
    ],
)
def test_coordinated_app_change_must_advance_past_reserved_builds(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    version: str,
    build: str,
    error: str | None,
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    add_checkpoint(graph, "57", "receiver")
    write_release_tree(
        graph.repo, ReleaseTree("1.1.4", TAG, "coordinated", version, build, "1.0.1")
    )
    if build == "50":
        (graph.repo / "ios/App.swift").unlink()
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    if error is None:
        assert result.returncode == 0, result.stderr
        assert validate(graph, result.stdout).returncode == 0
    else:
        assert result.returncode == 1
        assert error in result.stderr


@pytest.mark.parametrize("path", ["ios/App.swift", "ios/Tests/Added.swift"])
def test_receiver_pins_verified_app_despite_unreleased_ios_changes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, path: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    repo = graph.repo
    (repo / path).parent.mkdir(exist_ok=True)
    _ = (repo / path).write_text("// unreleased refactor\n")
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert source["source_tree"] == git_output(repo, "rev-parse", "HEAD^{tree}")
    assert obj(source["compatibility_baseline"])["commit"] == git_output(
        repo, "rev-parse", APP + "^{commit}"
    )
    checked = validate(graph, result.stdout)
    assert checked.returncode == 0, checked.stderr


@pytest.mark.parametrize("verified", [False, True])
def test_receiver_drift_requires_proof_even_for_previous_app_identity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, verified: bool
) -> None:
    graph = release_graph(tmp_path, monkeypatch)
    if verified:
        graph = with_checkpoint(graph, version="1.1.1", build="50")
    _ = (graph.repo / "ios/App.swift").write_text("// unreleased refactor\n")
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    if not verified:
        assert result.returncode == 1
        assert "iOS source tree" in result.stderr
        return
    assert result.returncode == 0, result.stderr
    source = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert obj(source["compatibility_baseline"])["tag"] == "ios-v1.1.1-build.50"
    checked = validate(graph, result.stdout)
    assert checked.returncode == 0, checked.stderr


@pytest.mark.parametrize("change", ["downgrade", "new", "protocol", "schema"])
def test_receiver_rejects_unverified_component_changes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, change: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    version, build, batch = {
        "downgrade": ("1.1.1", "50", "1.0.0"),
        "new": ("1.1.2", "57", "1.0.0"),
        "protocol": ("1.1.2", "56", "1.0.1"),
        "schema": ("1.1.2", "56", "1.0.0"),
    }[change]
    write_release_tree(
        graph.repo, ReleaseTree("1.1.4", TAG, "receiver", version, build, batch)
    )
    if change == "downgrade":
        (graph.repo / "ios/App.swift").unlink()
    if change == "schema":
        index = graph.repo / "component-versions.json"
        _ = index.write_text(
            index.read_text().replace(
                "health_bridge.batch.v1", "health_bridge.batch.v2"
            )
        )
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    assert result.returncode == 1, result.stdout
    assert "receiver scope" in result.stderr


@pytest.mark.parametrize(
    "change",
    [
        "missing",
        "cancelled",
        "event",
        "job",
        "unsigned",
        "ref",
        "step",
        "commit",
        "missing-object",
    ],
)
def test_receiver_requires_exact_signed_checkpoint_proof(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, change: str
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    payload = graph.read()
    oid = git_output(graph.repo, "rev-parse", APP)
    commit = git_output(graph.repo, "rev-parse", "HEAD^")
    route = (
        PREFIX
        + f"/actions/workflows/ios.yml/runs?head_sha={commit}"
        + "&event=push&per_page=100&page=1"
    )
    runs = obj(payload[route])["workflow_runs"]
    assert isinstance(runs, list)
    if change == "missing":
        runs.clear()
    elif change == "cancelled":
        obj(runs[0])["conclusion"] = "cancelled"
    elif change == "event":
        obj(runs[0])["event"] = "workflow_dispatch"
    elif change == "job":
        jobs = obj(
            payload[PREFIX + "/actions/runs/91/attempts/1/jobs?per_page=100&page=1"]
        )["jobs"]
        assert isinstance(jobs, list)
        obj(jobs[0])["run_id"] = 90
    elif change == "unsigned":
        del obj(payload[PREFIX + f"/git/tags/{oid}"])["verification"]
    elif change == "step":
        jobs = obj(
            payload[PREFIX + "/actions/runs/90/attempts/1/jobs?per_page=100&page=1"]
        )["jobs"]
        assert isinstance(jobs, list)
        del obj(jobs[0])["steps"]
    elif change == "commit":
        del obj(obj(payload[PREFIX + f"/commits/{commit}"])["commit"])["verification"]
    else:
        refs = payload[REFS]
        assert isinstance(refs, list)
        if change == "missing-object":
            del obj(refs[0])["object"]
        else:
            obj(obj(refs[0])["object"])["sha"] = "a" * 40
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1, result.stdout
    assert "missing route" not in result.stderr


def test_download_rechecks_independent_ios_pin_before_extraction(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    graph = with_checkpoint(release_graph(tmp_path, monkeypatch))
    _ = (graph.repo / "ios/App.swift").write_text("// unreleased refactor\n")
    graph = replace_target(graph, (graph.target,))
    packet = build_packet(tmp_path, sign_candidate(graph))
    graph = packet.graph
    for state in ("original", "moved"):
        if state == "moved":
            _ = publish_checkpoint(
                graph, APP, git_output(graph.repo, "rev-parse", APP + "^{commit}")
            )
        output = tmp_path / state
        result = download(
            graph.repo,
            output,
            tmp_path / f"{state}.json",
            "--local",
            "--tag",
            TAG,
            "--tag-object",
            graph.tag_object,
            environment=packet.environment,
        )
        if state == "original":
            assert result.returncode == 0, result.stderr
            metadata = TypeAdapter(dict[str, JsonValue]).validate_json(
                (output / "release-metadata.json").read_bytes()
            )
            assert metadata["release_scope"] == "receiver"
            assert obj(metadata["ios"])["build"] == "56"
        else:
            assert result.returncode == 1
            assert "stale" in result.stderr
            assert not output.exists()
