from __future__ import annotations

import json
import shutil
import subprocess
import sys
from dataclasses import replace
from typing import TYPE_CHECKING

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_git_fixtures import synthetic_release_base
from tests.guardrails.release_policy_fixtures import (
    POLICY,
    REPOSITORY,
    TAG,
    ReleaseGraph,
    install_transport,
    obj,
    policy_document,
    release_graph,
    replace_target,
    review_nodes,
    review_pr,
)
from tests.guardrails.release_version_fixtures import (
    ROOT,
    commit_release_tree,
    git_output,
)
from tests.script_runner import run_script

if TYPE_CHECKING:
    from pathlib import Path

PREFIX = f"/repos/{REPOSITORY}"


@pytest.fixture(scope="module")
def graph_template(tmp_path_factory: pytest.TempPathFactory) -> ReleaseGraph:
    with pytest.MonkeyPatch.context() as environment:
        return release_graph(
            tmp_path_factory.mktemp("release-policy-template"), environment
        )


@pytest.fixture
def graph(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, graph_template: ReleaseGraph
) -> ReleaseGraph:
    repo = tmp_path / "repo"
    _ = shutil.copytree(graph_template.repo, repo)
    _ = git_output(repo, "config", "core.hooksPath", str(repo / ".git/hooks"))
    _ = git_output(repo, "remote", "set-url", "origin", str(repo))
    result = replace(graph_template, repo=repo, transport=tmp_path / "transport.json")
    result.write(graph_template.read())
    install_transport(tmp_path, monkeypatch)
    monkeypatch.setenv("SOURCE_TRANSPORT", str(result.transport))
    return result


def run_source(
    graph: ReleaseGraph, *, local_tag: bool = False, process: bool = False
) -> subprocess.CompletedProcess[str]:
    return run_script(
        ROOT / "scripts/release_source_policy.py",
        "--repo",
        str(graph.repo),
        "--tag",
        graph.tag,
        "--commit",
        graph.target,
        "--tag-object",
        graph.tag_object,
        *(["--local-tag"] if local_tag else []),
        process=process,
    )


def publish_policy(graph: ReleaseGraph, raw: str) -> ReleaseGraph:
    _ = git_output(graph.repo, "checkout", "main")
    _ = (graph.repo / POLICY).write_text(raw)
    main = commit_release_tree(graph.repo, "synthetic policy revision")
    _ = git_output(graph.repo, "checkout", "--detach", graph.target)
    payload = graph.read()
    payload[PREFIX + "/branches/main"] = {
        "name": "main",
        "protected": True,
        "commit": {"sha": main},
    }
    graph.write(payload)
    return replace(graph, main=main)


@pytest.mark.parametrize("detached", [False, True])
def test_fixture_ignores_arbitrary_caller_refs(tmp_path: Path, detached: bool) -> None:
    source = tmp_path / "caller"
    _ = synthetic_release_base(source, "release")
    _ = git_output(source, "tag", TAG)
    if detached:
        _ = git_output(source, "checkout", "--detach")
    refs = git_output(source, "show-ref")
    head = git_output(source, "rev-parse", "HEAD")
    branch = git_output(source, "branch", "--show-current")
    isolated = tmp_path / "isolated"
    _ = synthetic_release_base(isolated, "release")
    assert git_output(isolated, "tag", "--list", TAG) == ""
    assert git_output(source, "show-ref") == refs
    assert git_output(source, "rev-parse", "HEAD") == head
    assert git_output(source, "branch", "--show-current") == branch


def test_exact_reviewed_source_resolves_published_baseline(graph: ReleaseGraph) -> None:
    result = run_source(graph, process=True)
    assert result.returncode == 0, result.stderr
    receipt = TypeAdapter(dict[str, JsonValue]).validate_json(result.stdout)
    assert receipt["source_commit"] == graph.target
    assert receipt["baseline_commit"] == graph.base
    assert obj(receipt["baseline"])["release_id"] == 3
    assert receipt["pull_request"] == 42
    assert receipt["check_runs"] == {
        "Python quality and package checks": 1000,
        "Swift tests and unsigned app builds": 1100,
        "Analyze Python": 1200,
    }


def test_main_advancement_preserves_candidate(graph: ReleaseGraph) -> None:
    _ = git_output(graph.repo, "checkout", "main")
    _ = (graph.repo / "later.txt").write_text("synthetic later source")
    later = commit_release_tree(graph.repo, "later reviewed source")
    _ = git_output(graph.repo, "checkout", "--detach", graph.target)
    payload = graph.read()
    obj(payload[PREFIX + "/branches/main"])["commit"] = {"sha": later}
    graph.write(payload)
    policy = policy_document()
    policy["revoked_commits"] = ["a" * 40]
    graph = publish_policy(graph, json.dumps(policy))
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["source_commit"] == graph.target


@pytest.mark.parametrize("raw", ["{}", "[]", "invalid JSON", '{"schema_id":"wrong"}'])
def test_candidate_cannot_supply_missing_main_policy(
    graph: ReleaseGraph, raw: str
) -> None:
    graph = publish_policy(graph, raw)
    result = run_source(graph)
    assert result.returncode == 1
    assert "checkout must be clean" not in result.stderr


@pytest.mark.parametrize(
    "field", ["revoked_commits", "revoked_tag_objects", "retired_tags"]
)
def test_explicit_revocation_is_fresh(graph: ReleaseGraph, field: str) -> None:
    assert run_source(graph).returncode == 0
    policy = policy_document()
    policy[field] = (
        [graph.target]
        if field == "revoked_commits"
        else [graph.tag_object]
        if field == "revoked_tag_objects"
        else [
            {
                "tag": TAG,
                "tag_object": graph.tag_object,
                "commit": graph.target,
                "reason": "synthetic retired candidate",
            }
        ]
    )
    graph = publish_policy(graph, json.dumps(policy))
    result = run_source(graph)
    assert result.returncode == 1
    assert "revoked or retired" in result.stderr


@pytest.mark.parametrize(
    ("route", "keys", "value"),
    [
        ("/branches/main", ("protected",), False),
        ("/branches/main", ("name",), "release"),
        ("/branches/main", ("commit", "sha"), "b" * 40),
        ("", ("default_branch",), "other"),
        ("/rulesets/7", ("enforcement",), "evaluate"),
        ("/rulesets/7", ("bypass_actors",), [{"actor_id": 1}]),
        ("/git/ref/tags/" + TAG, ("object", "type"), "commit"),
        ("/git/ref/tags/" + TAG, ("object", "sha"), "b" * 40),
        ("/git/tags/{tag_object}", ("object", "sha"), "b" * 40),
        ("/git/tags/{tag_object}", ("verification", "verified"), False),
        ("/git/tags/{tag_object}", ("tag",), "receiver-v9.9.9"),
        ("/commits/{target}", ("commit", "verification", "verified"), False),
        ("/commits/{target}", ("committer", "login"), "other"),
        ("/commits/{target}", ("sha",), "b" * 40),
        ("/commits/{target}", ("author", "login"), "other"),
        ("/git/tags/{tag_object}", ("tagger", "email"), "other"),
        ("/pulls/42", ("merged",), False),
        ("/pulls/42", ("merge_commit_sha",), "b" * 40),
        ("/pulls/42", ("base", "ref"), "release"),
        ("/pulls/42", ("head", "repo", "full_name"), "other/repository"),
    ],
)
def test_wrong_source_or_governance_holds_before_qualification(
    graph: ReleaseGraph,
    route: str,
    keys: tuple[str, ...],
    value: JsonValue,
) -> None:
    payload = graph.read()
    node = obj(
        payload[PREFIX + route.format(target=graph.target, tag_object=graph.tag_object)]
    )
    for key in keys[:-1]:
        node = obj(node[key])
    node[keys[-1]] = value
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1, result.stdout


@pytest.mark.parametrize(
    ("actor", "can_push", "accepted"),
    [
        (("review-app", "Bot", 42), True, True),
        (("another-app", "Bot", 73), True, True),
        (("reviewer", "User", 2), True, True),
        (("author", "User", 1), True, False),
        (("author-app", "Bot", 1), True, False),
        (("reviewer", "User", 2), False, False),
        (("review-app", "Bot", 42), False, False),
        (("review-app[BoT]", "User", 3), True, False),
        (("other", "Organization", 4), True, False),
        ((" ", "Bot", 5), True, False),
        (("review-app", "Bot", 0), True, False),
    ],
)
def test_independent_approval_on_its_own(
    graph: ReleaseGraph,
    actor: tuple[str, str, int],
    can_push: bool,
    accepted: bool,
) -> None:
    payload = graph.read()
    review = obj(review_nodes(payload)[0])
    login, kind, identity = actor
    review["author"] = {"login": login, "__typename": kind, "databaseId": identity}
    review["authorCanPushToRepository"] = can_push
    graph.write(payload)
    result = run_source(graph)
    assert (result.returncode == 0) is accepted, result.stderr


@pytest.mark.parametrize(
    "state", ["COMMENTED", "DISMISSED", "CHANGES_REQUESTED", "SKIPPED", "PENDING"]
)
def test_review_skip_is_never_approval(graph: ReleaseGraph, state: str) -> None:
    payload = graph.read()
    obj(review_nodes(payload)[0])["state"] = state
    graph.write(payload)
    assert run_source(graph).returncode == 1


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("reviewDecision", "REVIEW_REQUIRED"),
        ("reviewDecision", "CHANGES_REQUESTED"),
        ("reviewDecision", None),
        ("headRefOid", "a" * 40),
        ("mergeCommit", {"oid": "b" * 40}),
        ("mergedAt", "2025-01-01T00:00:00Z"),
    ],
)
def test_github_must_accept_last_push_on_the_same_merge(
    graph: ReleaseGraph, field: str, value: JsonValue
) -> None:
    payload = graph.read()
    review_pr(payload)[field] = value
    graph.write(payload)
    assert run_source(graph).returncode == 1


@pytest.mark.parametrize(
    "change", ["stale", "empty", "errors", "missing-page", "changes", "stale-extra"]
)
def test_incomplete_or_conflicting_review_proof(
    graph: ReleaseGraph, change: str
) -> None:
    payload = graph.read()
    reviews = review_nodes(payload)
    review = obj(reviews[0])
    if change == "stale":
        review["commit"] = {"oid": graph.base}
    elif change == "empty":
        reviews.clear()
    elif change == "errors":
        obj(payload["graphql"])["errors"] = [{"message": "partial data"}]
    elif change == "missing-page":
        obj(review_pr(payload)["latestOpinionatedReviews"])["pageInfo"] = {
            "hasNextPage": True
        }
    else:
        reviews.append(
            {
                **review,
                "state": "CHANGES_REQUESTED" if change == "changes" else "APPROVED",
                "commit": {
                    "oid": graph.base if change == "stale-extra" else graph.target
                },
                "author": {"login": "other", "__typename": "Bot", "databaseId": 45},
            }
        )
    graph.write(payload)
    assert run_source(graph).returncode == 1


@pytest.mark.parametrize(
    "flag",
    [
        "require_last_push_approval",
        "dismiss_stale_reviews_on_push",
        "required_review_thread_resolution",
    ],
)
def test_aggregate_approval_requires_active_review_protection(
    graph: ReleaseGraph, flag: str
) -> None:
    payload = graph.read()
    rules = payload[PREFIX + "/rules/branches/main?per_page=100&page=1"]
    assert isinstance(rules, list)
    review_rule = next(
        obj(rule) for rule in rules if obj(rule)["type"] == "pull_request"
    )
    obj(review_rule["parameters"])[flag] = False
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1
    assert "release review protection is incomplete" in result.stderr


@pytest.mark.parametrize("missing", ["linear", "squash", "actions"])
def test_release_requires_strict_main_rules(graph: ReleaseGraph, missing: str) -> None:
    payload = graph.read()
    rules = payload[PREFIX + "/rules/branches/main?per_page=100&page=1"]
    assert isinstance(rules, list)
    by_type = {str(obj(rule)["type"]): obj(rule) for rule in rules}
    if missing == "linear":
        rules.remove(by_type["required_linear_history"])
    elif missing == "squash":
        obj(by_type["pull_request"]["parameters"])["allowed_merge_methods"] = [
            "squash",
            "merge",
        ]
    else:
        checks = obj(by_type["required_status_checks"]["parameters"])[
            "required_status_checks"
        ]
        assert isinstance(checks, list)
        del obj(checks[0])["integration_id"]
    graph.write(payload)
    assert run_source(graph).returncode == 1


@pytest.mark.parametrize("second", ["duplicate", "independent"])
def test_count_distinct_reviewers_under_stricter_rules(
    graph: ReleaseGraph, second: str
) -> None:
    payload = graph.read()
    rules = payload[PREFIX + "/rules/branches/main?per_page=100&page=1"]
    assert isinstance(rules, list)
    review_rule = next(
        obj(rule) for rule in rules if obj(rule)["type"] == "pull_request"
    )
    obj(review_rule["parameters"])["required_approving_review_count"] = 2
    reviews = review_nodes(payload)
    extra = obj(reviews[0]).copy()
    if second == "independent":
        extra["author"] = {"login": "reviewer", "__typename": "User", "databaseId": 2}
    reviews.append(extra)
    graph.write(payload)
    assert (run_source(graph).returncode == 0) is (second == "independent")


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("conclusion", "failure"),
        ("conclusion", "cancelled"),
        ("conclusion", "skipped"),
        ("status", "in_progress"),
        ("head_sha", "b" * 40),
        ("head_branch", "release"),
        ("path", ".github/workflows/other.yml"),
        ("event", "pull_request"),
    ],
)
@pytest.mark.parametrize("workflow", ["python.yml", "ios.yml"])
def test_checks_bind_successful_main_push_execution(
    graph: ReleaseGraph, field: str, value: str, workflow: str
) -> None:
    payload = graph.read()
    route = (
        PREFIX
        + f"/actions/workflows/{workflow}/runs?head_sha={graph.target}"
        + "&event=push&per_page=100&page=1"
    )
    runs = obj(payload[route])["workflow_runs"]
    assert isinstance(runs, list)
    obj(runs[0])[field] = value
    graph.write(payload)
    assert run_source(graph).returncode == 1


@pytest.mark.parametrize("run_id", [10, 11], ids=["python", "ios"])
@pytest.mark.parametrize(
    "change", ["maintenance", "catalog", "missing", "duplicate", "skipped", "stale"]
)
def test_signed_source_requires_full_main_gate_evidence(
    graph: ReleaseGraph, run_id: int, change: str
) -> None:
    payload = graph.read()
    route = PREFIX + f"/actions/runs/{run_id}/attempts/1/jobs?per_page=100&page=1"
    jobs = obj(payload[route])["jobs"]
    assert isinstance(jobs, list)
    steps = obj(jobs[0])["steps"]
    assert isinstance(steps, list)
    marker = obj(steps[0])
    if change == "missing":
        steps.clear()
    elif change == "duplicate":
        steps.append(marker.copy())
    elif change == "skipped":
        marker["conclusion"] = "skipped"
    elif change == "stale":
        marker["name"] = f"CI-v1 refs/heads/main {graph.target} full 2 release"
    else:
        marker["name"] = f"CI-v1 refs/heads/main {graph.target} {change} 1 release"
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1
    assert "release requires full main push evidence" in result.stderr


@pytest.mark.parametrize(
    "state", ["draft", "prerelease", "missing-publication", "duplicate"]
)
def test_baseline_requires_unique_published_stable_release(
    graph: ReleaseGraph, state: str
) -> None:
    payload = graph.read()
    releases = payload[PREFIX + "/releases?per_page=100&page=1"]
    assert isinstance(releases, list)
    release = obj(releases[0])
    if state == "duplicate":
        releases.append(release)
    elif state == "missing-publication":
        release["published_at"] = None
    else:
        release[state] = True
    graph.write(payload)
    assert run_source(graph).returncode == 1


def test_unpublished_candidate_tag_and_draft_are_not_baseline(
    graph: ReleaseGraph,
) -> None:
    payload = graph.read()
    releases = payload[PREFIX + "/releases?per_page=100&page=1"]
    assert isinstance(releases, list)
    releases.append(
        {
            "id": 4,
            "tag_name": TAG,
            "draft": True,
            "prerelease": False,
            "published_at": None,
        }
    )
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["baseline_commit"] == graph.base


@pytest.mark.parametrize(
    "shape", ["followup", "reviewed-merge", "unrelated", "unreviewed-merge"]
)
def test_frozen_source_uses_published_baseline_across_reviewed_graphs(
    graph: ReleaseGraph, shape: str
) -> None:
    previous = graph.target
    parents = (
        ()
        if shape == "unrelated"
        else (previous, graph.base)
        if "merge" in shape
        else (previous,)
    )
    graph = replace_target(graph, parents)
    if shape == "reviewed-merge":
        payload = graph.read()
        obj(obj(payload[PREFIX + "/pulls/42"])["head"]).update(
            {"ref": "topic", "sha": graph.base}
        )
        review_pr(payload)["headRefOid"] = graph.base
        obj(review_nodes(payload)[0])["commit"] = {"oid": graph.base}
        graph.write(payload)
    result = run_source(graph)
    accepted = shape == "followup"
    assert (result.returncode == 0) is accepted, result.stderr
    if accepted:
        receipt = graph.transport.parent / "receipt.json"
        _ = receipt.write_text(result.stdout)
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
                str(receipt),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert validation.returncode == 0, validation.stderr
        assert git_output(graph.repo, "rev-parse", "HEAD^1") == previous
        assert json.loads(result.stdout)["baseline_commit"] == graph.base


def test_unresolved_threads_block_even_with_approval(graph: ReleaseGraph) -> None:
    payload = graph.read()
    threads = obj(review_pr(payload)["reviewThreads"])
    threads["nodes"] = [{"isResolved": False}]
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 1
    assert "unresolved review threads" in result.stderr


def test_read_only_ruleset_response_does_not_invent_bypass_readback(
    graph: ReleaseGraph,
) -> None:
    payload = graph.read()
    del obj(payload[PREFIX + "/rulesets/7"])["bypass_actors"]
    graph.write(payload)
    result = run_source(graph)
    assert result.returncode == 0, result.stderr


def test_duplicate_policy_keys_fail_closed(graph: ReleaseGraph) -> None:
    raw = json.dumps(policy_document()).replace(
        '"revoked_commits": []', '"revoked_commits": [], "revoked_commits": []'
    )
    graph = publish_policy(graph, raw)
    result = run_source(graph)
    assert result.returncode == 1
    assert "duplicate trusted policy field" in result.stderr


@pytest.mark.parametrize("mutation", ["ios-source", "ios-version", "batch"])
def test_receiver_only_transition_preserves_component_baseline(
    graph: ReleaseGraph, mutation: str
) -> None:
    original = run_source(graph)
    assert original.returncode == 0, original.stderr
    index = graph.repo / "component-versions.json"
    payload = TypeAdapter(dict[str, JsonValue]).validate_json(index.read_bytes())
    if mutation == "ios-source":
        _ = (graph.repo / "ios/changed.swift").write_text(
            "// synthetic changed source\n"
        )
    elif mutation == "ios-version":
        obj(payload["ios_companion"])["build"] = "51"
    else:
        obj(payload["batch_protocol"])["version"] = "1.1.0"
    _ = index.write_text(json.dumps(payload))
    graph = replace_target(graph, (graph.target,))
    result = run_source(graph)
    assert result.returncode == 1, result.stdout
    frozen = TypeAdapter(dict[str, JsonValue]).validate_json(original.stdout)
    frozen.update(
        source_commit=graph.target,
        source_tree=git_output(graph.repo, "rev-parse", "HEAD^{tree}"),
        tag_object=graph.tag_object,
        reviewed_head=graph.target,
    )
    receipt = graph.transport.parent / "receipt.json"
    _ = receipt.write_text(json.dumps(frozen))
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
            str(receipt),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert validation.returncode == 1
