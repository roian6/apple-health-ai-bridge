from __future__ import annotations

import copy
import json
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Final, Literal, cast

import pytest
from scripts.ci import proof as ci_proof
from scripts.ci.jobs import Attempt, EvidenceError, Row, obj, rows
from scripts.ci.reviews import verify_reviews

if TYPE_CHECKING:
    from collections.abc import Callable

REPO: Final = "roian6/apple-health-ai-bridge"
SOURCE: Final = "a" * 40
TREE: Final = "b" * 40
BASE: Final = "c" * 40
HEAD: Final = "d" * 40
MERGE: Final = "e" * 40


def test_exact_release_requires_current_attempt_and_all_shipping_steps() -> None:
    repo = {"full_name": REPO}
    path = ".github/workflows/ios.yml"
    run = {
        "id": 16,
        "run_number": 10,
        "run_attempt": 2,
        "head_sha": SOURCE,
        "head_branch": "main",
        "status": "completed",
        "conclusion": "success",
        "path": path,
        "event": "push",
        "workflow_id": 23,
        "repository": repo,
        "head_repository": repo,
        "created_at": datetime.now(UTC).isoformat(),
    }
    jobs = main_jobs(16, "ios", "full", "release", ref="refs/heads/main")
    data: dict[str, object] = {
        "/git/commits/" + SOURCE: {"sha": SOURCE, "tree": {"sha": TREE}},
        "/actions/workflows/ios.yml": {"id": 23, "path": path, "state": "active"},
        f"/actions/workflows/ios.yml/runs?event=push&head_sha={SOURCE}&per_page=20": {
            "total_count": 1,
            "workflow_runs": [run],
        },
        "/actions/runs/16": run,
        "/actions/runs/16/attempts/2/jobs?per_page=20": {
            "total_count": len(jobs),
            "jobs": jobs,
        },
    }
    proof = ci_proof.release(data.__getitem__, SOURCE, TREE)
    assert "16/attempts/2" in proof
    for field, value in (
        ("run_attempt", 3),
        ("status", "in_progress"),
        ("conclusion", "failure"),
        ("workflow_id", 99),
        ("head_sha", HEAD),
        ("head_branch", "release"),
        ("event", "workflow_dispatch"),
        ("created_at", "2000-01-01T00:00:00Z"),
        ("repository", {"full_name": "elsewhere/repo"}),
    ):
        changed = {**data, "/actions/runs/16": {**run, field: value}}
        with pytest.raises((ValueError, KeyError)):
            _ = ci_proof.release(changed.__getitem__, SOURCE, TREE)
    for index, job in enumerate(jobs):
        for step_index in range(len(rows(job["steps"]))):
            broken = copy.deepcopy(jobs)
            rows(broken[index]["steps"])[step_index]["conclusion"] = "skipped"
            changed = {
                **data,
                "/actions/runs/16/attempts/2/jobs?per_page=20": {
                    "total_count": len(broken),
                    "jobs": broken,
                },
            }
            with pytest.raises(EvidenceError):
                _ = ci_proof.release(changed.__getitem__, SOURCE, TREE)
    with pytest.raises(EvidenceError):
        _ = ci_proof.release(data.__getitem__, SOURCE, HEAD)


def main_jobs(
    run_id: int,
    workflow: str,
    mode: str,
    policy: str,
    *,
    ref: str = "refs/pull/7/merge",
) -> list[Row]:
    source = MERGE if ref.startswith("refs/pull/") else SOURCE
    native = workflow == "ios"
    jobs: list[Row] = []

    def job(name: str, *steps: str, skipped: bool = False) -> None:
        jobs.append(
            {
                "name": name,
                "head_sha": HEAD if ref.startswith("refs/pull/") else source,
                "run_id": run_id,
                "status": "completed",
                "conclusion": "skipped" if skipped else "success",
                "steps": [
                    {"name": step, "status": "completed", "conclusion": "success"}
                    for step in steps
                    if not skipped
                ],
            }
        )

    job(
        "Select native checks" if native else "Select Python checks",
        "Classify changed files",
    )
    job(
        "Swift tests and unsigned app builds"
        if native
        else "Python quality and package checks",
        "Verify required result",
        f"CI-v1 {ref} {source} {mode} 2 {policy}",
        *(() if native else ("Verify fuzz result",)),
    )
    if native:
        skip = mode in {"catalog", "maintenance", "python"}
        marker = f"Source-v1 {source} 2"
        for shard in (1, 2):
            job(
                f"Simulator App Tests — Shard {shard}",
                f"Run simulator app tests shard {shard}",
                marker,
                skipped=skip,
            )
        job(
            "SwiftPM Core + macOS Helper + Darwin Python + SwiftLint",
            "Analyze production Swift with pinned SwiftLint",
            "Set up uv for Darwin tests",
            "Run Darwin storage and importer tests",
            "Test and build unsigned macOS helper",
            "Run Swift package tests",
            marker,
            skipped=skip,
        )
        job(
            "Unsigned Shipping & QA App Builds",
            "Build unsigned iPhone simulator app",
            "Build unsigned generic iPhone app",
            "Build unsigned QA simulator app",
            "Build unsigned QA generic iPhone app",
            marker,
            skipped=skip,
        )
    else:
        job(
            "Run Python quality and package checks",
            "Scan Git history for credentials",
            "Run selected Python checks",
            f"Source-v1 {source} 2",
        )
        job(
            "Coverage-guided input fuzzing",
            "Replay synthetic seeds and run mutation campaigns",
            f"Source-v1 {source} 2",
            skipped=mode not in {"python", "full", "combined"},
        )
    return jobs


@pytest.mark.parametrize("workflow", ["ios", "python"])
@pytest.mark.parametrize("mode", ["maintenance", "catalog"])
def test_green_reduced_main_gate_cannot_qualify_for_release(
    workflow: str, mode: str
) -> None:
    ref = "refs/heads/main"
    run: Row = {
        "run_attempt": 2,
        "head_sha": SOURCE,
        "path": f".github/workflows/{workflow}.yml",
        "event": "push",
    }
    full = main_jobs(16, workflow, "full", "release", ref=ref)
    assert Attempt(run, full).candidate(ref, "full", "release") == SOURCE
    reduced = main_jobs(16, workflow, mode, "release", ref=ref)
    assert reduced[1]["conclusion"] == "success"
    with pytest.raises(EvidenceError):
        _ = Attempt(run, reduced).candidate(ref, mode, "release")
    # Even successful full workers cannot override a reduced gate marker.
    full[1] = reduced[1]
    with pytest.raises(EvidenceError):
        _ = Attempt(run, full).candidate(ref, "full", "release")


@pytest.mark.parametrize(
    "ref",
    ["refs/heads/main", "refs/tags/ios-v1.2.3-build.58", "refs/tags/receiver-v1.3.0"],
)
def test_native_push_requires_each_job_on_the_same_source_and_attempt(ref: str) -> None:
    run: Row = {
        "run_attempt": 2,
        "head_sha": SOURCE,
        "path": ".github/workflows/ios.yml",
        "event": "push",
    }
    jobs = main_jobs(16, "ios", "full", "release", ref=ref)

    def verify(items: list[Row], mode: str = "full") -> str:
        return Attempt(run, items).candidate(ref, mode, "release")

    assert verify(jobs) == SOURCE
    for index, job in enumerate(jobs):
        for replacement in (
            [],
            [job, job],
            [{**job, "conclusion": "skipped"}],
            [{**job, "conclusion": "cancelled"}],
            [{**job, "conclusion": "failure"}],
        ):
            with pytest.raises(EvidenceError):
                _ = verify(jobs[:index] + replacement + jobs[index + 1 :])
        if index >= 2:
            for marker in (f"Source-v1 {SOURCE} 1", f"Source-v1 {HEAD} 2"):
                stale = copy.deepcopy(jobs)
                rows(stale[index]["steps"])[-1]["name"] = marker
                with pytest.raises(EvidenceError):
                    _ = verify(stale)
    for mode in ("maintenance", "native"):
        with pytest.raises(EvidenceError):
            _ = verify(main_jobs(16, "ios", mode, "release", ref=ref), mode)


def reader(data: Row) -> Callable[[str | bytes], object]:
    def read(route: str | bytes) -> object:
        if isinstance(route, bytes):
            assert json.loads(route)["variables"]["number"] == 7
            return {"data": {"repository": {"pullRequest": data["graphql"]}}}
        return data[route]

    return read


def opinions(data: Row) -> Row:
    return obj(obj(data["graphql"])["latestOpinionatedReviews"])


def main_metadata(mode: str, approvals: int = 1) -> dict[str, object]:
    timestamp = datetime.now(UTC).isoformat()
    repo = {"full_name": REPO}
    base = {"ref": "main", "repo": repo}
    pr = {
        "number": 7,
        "merged": True,
        "merged_at": timestamp,
        "draft": False,
        "state": "closed",
        "merge_commit_sha": SOURCE,
        "base": base,
        "user": {"login": "author"},
        "head": {"sha": HEAD, "ref": "topic", "repo": repo},
    }
    rules = [
        {
            "type": "pull_request",
            "parameters": {
                "require_last_push_approval": True,
                "dismiss_stale_reviews_on_push": True,
                "required_review_thread_resolution": True,
                "required_approving_review_count": approvals,
            },
        },
        {
            "type": "required_status_checks",
            "parameters": {
                "strict_required_status_checks_policy": True,
                "required_status_checks": [
                    {"context": name, "integration_id": 15368}
                    for name in (
                        "Analyze Python",
                        "Swift tests and unsigned app builds",
                        "Python quality and package checks",
                    )
                ],
            },
        },
    ]
    data: dict[str, object] = {
        "/rules/branches/main?per_page=100": rules,
        "/pulls/7": pr,
        f"/commits/{SOURCE}/pulls?per_page=100": [pr],
        "graphql": {
            "author": {"databaseId": 1},
            "headRefOid": HEAD,
            "mergeCommit": {"oid": SOURCE},
            "mergedAt": timestamp,
            "reviewDecision": "APPROVED",
            "reviewThreads": {"nodes": [], "pageInfo": {"hasNextPage": False}},
            "latestOpinionatedReviews": {
                "nodes": [
                    {
                        "state": "APPROVED",
                        "submittedAt": timestamp,
                        "commit": {"oid": HEAD},
                        "author": {
                            "login": "reviewer",
                            "__typename": "User",
                            "databaseId": 2,
                        },
                        "authorCanPushToRepository": True,
                    }
                ],
                "pageInfo": {"hasNextPage": False},
            },
        },
        "/git/commits/" + MERGE: {
            "sha": MERGE,
            "tree": {"sha": TREE},
            "parents": [{"sha": BASE}, {"sha": HEAD}],
        },
    }
    policy = ci_proof.review_policy(data.__getitem__).digest
    for run_id, workflow in enumerate(("python", "ios"), 1):
        path = f".github/workflows/{workflow}.yml"
        run: Row = {
            "id": run_id,
            "run_number": 5,
            "run_attempt": 2,
            "head_branch": "topic",
            "head_sha": HEAD,
            "status": "completed",
            "conclusion": "success",
            "event": "pull_request",
            "repository": repo,
            "head_repository": repo,
            "workflow_id": run_id + 10,
            "path": path,
            "created_at": timestamp,
            "updated_at": timestamp,
        }
        data[f"/actions/workflows/{workflow}.yml"] = {
            "id": run_id + 10,
            "path": path,
            "state": "active",
        }
        data[
            f"/actions/workflows/{workflow}.yml/runs?event=pull_request&head_sha={HEAD}&per_page=20"
        ] = {
            "total_count": 1,
            "workflow_runs": [run],
        }
        data[f"/actions/runs/{run_id}"] = run
        jobs = main_jobs(run_id, workflow, mode, policy)
        data[f"/actions/runs/{run_id}/attempts/2/jobs?per_page=20"] = {
            "total_count": len(jobs),
            "jobs": jobs,
        }
    return data


@pytest.mark.parametrize(
    "mode",
    ["catalog", "maintenance", "python", "native", "helper", "qa", "combined", "full"],
)
def test_ready_workers_cover_the_selected_merge_tree(mode: str) -> None:
    data = main_metadata(mode)
    receipt = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, mode)
    assert "1/attempts/2" in receipt
    assert "2/attempts/2" in receipt


@pytest.mark.parametrize(
    "change",
    [
        "ambiguous",
        "draft",
        "unmerged",
        "foreign",
        "old-policy",
        "stale-review",
        "wrong-base",
        "wrong-tree",
        "head-instead-of-merge",
        "skipped-worker",
        "old-worker",
        "aggregate-only",
        "duplicate-step",
        "missing-fuzz",
        "wrong-attempt",
        "wrong-ref",
        "wrong-workload",
        "post-merge",
    ],
)
def test_uncertain_or_incomplete_ready_work_rejects_reuse(change: str) -> None:
    data = main_metadata("combined")
    pr = obj(data["/pulls/7"])
    commit = obj(data["/git/commits/" + MERGE])
    jobs = rows(obj(data["/actions/runs/1/attempts/2/jobs?per_page=20"])["jobs"])
    marker = rows(jobs[1]["steps"])[1]
    name = str(marker["name"])
    mutations: dict[str, tuple[Row, str, object]] = {
        "ambiguous": (data, f"/commits/{SOURCE}/pulls?per_page=100", [pr, pr]),
        "post-merge": (pr, "merged_at", "2000-01-01T00:00:00Z"),
        "draft": (pr, "draft", True),
        "unmerged": (pr, "merged", False),
        "foreign": (obj(pr["head"]), "repo", {"full_name": "foreign/repo"}),
        "old-policy": (
            rows(data["/rules/branches/main?per_page=100"])[0],
            "ruleset_id",
            99,
        ),
        "stale-review": (
            obj(rows(opinions(data)["nodes"])[0]["commit"]),
            "oid",
            BASE,
        ),
        "wrong-base": (rows(commit["parents"])[0], "sha", SOURCE),
        "wrong-tree": (commit, "tree", {"sha": HEAD}),
        "head-instead-of-merge": (marker, "name", name.replace(MERGE, HEAD)),
        "old-worker": (rows(jobs[2]["steps"])[-1], "name", f"Source-v1 {MERGE} 1"),
        "skipped-worker": (jobs[2], "conclusion", "skipped"),
        "duplicate-step": (jobs[2], "steps", rows(jobs[2]["steps"]) * 2),
        "aggregate-only": (jobs[2], "steps", []),
        "missing-fuzz": (jobs[3], "steps", []),
        "wrong-attempt": (marker, "name", name.replace(" 2 ", " 1 ")),
        "wrong-ref": (marker, "name", name.replace("/7/", "/8/")),
        "wrong-workload": (marker, "name", name.replace("combined", "maintenance")),
    }
    item, key, value = mutations[change]
    item[key] = value
    with pytest.raises((EvidenceError, KeyError)):
        _ = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "combined")


def test_ready_reuse_requires_as_many_independent_approvals_as_the_active_rule() -> (
    None
):
    data = main_metadata("full", approvals=2)
    reviews = rows(opinions(data)["nodes"])
    opinions(data)["nodes"] = [reviews[0], reviews[0]]
    with pytest.raises(EvidenceError):
        _ = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")
    independent = {
        **reviews[0],
        "author": {"login": "second-reviewer", "__typename": "User", "databaseId": 3},
    }
    opinions(data)["nodes"] = [reviews[0], independent]
    assert ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")


def test_protected_checks_allow_the_live_unpinned_worker_contexts() -> None:
    data = main_metadata("maintenance")
    checks = obj(rows(data["/rules/branches/main?per_page=100"])[1]["parameters"])
    for check in rows(checks["required_status_checks"]):
        if check["context"] != "Analyze Python":
            del check["integration_id"]

    # The branch policy may leave these two required names unpinned. The proof
    # still accepts only their successful GitHub Actions jobs, not status posts.
    digest = ci_proof.review_policy(data.__getitem__).digest
    for run_id, workflow in enumerate(("python", "ios"), 1):
        attempt = obj(data[f"/actions/runs/{run_id}/attempts/2/jobs?per_page=20"])
        attempt["jobs"] = main_jobs(run_id, workflow, "maintenance", digest)
    assert ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "maintenance")


@pytest.mark.parametrize("change", ["not-strict", "wrong-provider", "codeql-unpinned"])
def test_protected_check_policy_fails_closed_on_drift(
    change: Literal["not-strict", "wrong-provider", "codeql-unpinned"],
) -> None:
    data = main_metadata("full")
    checks = obj(rows(data["/rules/branches/main?per_page=100"])[1]["parameters"])
    required = rows(checks["required_status_checks"])
    match change:
        case "not-strict":
            checks["strict_required_status_checks_policy"] = False
        case "wrong-provider":
            required[1]["integration_id"] = 987
        case "codeql-unpinned":
            del required[0]["integration_id"]
    with pytest.raises(EvidenceError):
        _ = ci_proof.review_policy(data.__getitem__)


@pytest.mark.parametrize(
    "change",
    ["last-push", "rule", "changes", "threads", "permission", "unknown-type", "author"],
)
def test_review_evidence_must_be_independent_before_reuse(change: str) -> None:
    data = main_metadata("full")
    pr = obj(data["graphql"])
    review = rows(opinions(data)["nodes"])[0]
    if change == "last-push":
        pr["reviewDecision"] = "REVIEW_REQUIRED"
    elif change == "rule":
        rule = rows(data["/rules/branches/main?per_page=100"])[0]
        obj(rule["parameters"])["require_last_push_approval"] = False
    elif change == "changes":
        review["state"] = "CHANGES_REQUESTED"
    elif change == "threads":
        obj(pr["reviewThreads"])["nodes"] = [{"isResolved": False}]
    elif change == "permission":
        review["authorCanPushToRepository"] = False
    elif change == "unknown-type":
        obj(review["author"])["__typename"] = "Organization"
    else:
        obj(review["author"])["databaseId"] = 1
    with pytest.raises(EvidenceError):
        _ = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")


def test_independent_app_can_approve_without_a_provider_list() -> None:
    data = main_metadata("full")
    review = rows(opinions(data)["nodes"])[0]
    review["author"] = {"login": "custom-review", "__typename": "Bot", "databaseId": 73}
    assert ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("authorCanPushToRepository", False),
        ("authorCanPushToRepository", None),
        ("authorCanPushToRepository", 1),
        ("commit", {"oid": BASE}),
        ("submittedAt", "2100-01-01T00:00:00Z"),
        ("state", "CHANGES_REQUESTED"),
    ],
)
def test_app_approval_requires_current_authorized_review(
    field: str, value: object
) -> None:
    data = main_metadata("full")
    review = rows(opinions(data)["nodes"])[0]
    obj(review["author"])["__typename"] = "Bot"
    review[field] = value
    with pytest.raises(EvidenceError):
        _ = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("databaseId", 1),
        ("databaseId", True),
        ("databaseId", "2"),
        ("databaseId", -1),
        ("login", ""),
        ("login", None),
        ("login", "bad login"),
    ],
)
def test_app_identity_must_be_valid_and_independent(field: str, value: object) -> None:
    data = main_metadata("full")
    actor = obj(rows(opinions(data)["nodes"])[0]["author"])
    actor["__typename"] = "Bot"
    actor[field] = value
    with pytest.raises(EvidenceError):
        _ = ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "full")


def test_complete_ready_workers_cover_a_narrower_squash_delta() -> None:
    data = main_metadata("full")
    assert ci_proof.main_push(reader(data), SOURCE, TREE, BASE, "maintenance")


@pytest.mark.parametrize("connection", ["reviewThreads", "latestOpinionatedReviews"])
def test_check_later_pages_of_both_review_connections(connection: str) -> None:
    data = main_metadata("full")
    pr = obj(data["graphql"])
    page = obj(pr[connection])
    calls = 0

    def query(payload: bytes) -> object:
        nonlocal calls
        calls += 1
        variables = obj(obj(cast("object", json.loads(payload)))["variables"])
        if calls == 1:
            page["pageInfo"] = {"hasNextPage": True, "endCursor": "next"}
        else:
            assert calls == 2
            is_threads = connection == "reviewThreads"
            assert variables["getThreads"] is is_threads
            assert variables["getReviews"] is not is_threads
            assert variables["threads" if is_threads else "reviews"] == "next"
            page["pageInfo"] = {"hasNextPage": False}
            page["nodes"] = [
                {"isResolved": False} if is_threads else {"state": "CHANGES_REQUESTED"}
            ]
        return {"data": {"repository": {"pullRequest": pr}}}

    with pytest.raises(EvidenceError):
        verify_reviews(query, 7, HEAD, SOURCE, 1)
    assert calls == 2
