from __future__ import annotations

import copy
from datetime import UTC, datetime
from typing import Final, Literal

import pytest
from scripts.ci import proof as ci_proof
from scripts.ci.jobs import EvidenceError, Row, obj, rows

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
        "head_branch": "release",
        "status": "completed",
        "conclusion": "success",
        "path": path,
        "event": "push",
        "workflow_id": 23,
        "repository": repo,
        "head_repository": repo,
        "created_at": datetime.now(UTC).isoformat(),
    }
    step = {"status": "completed", "conclusion": "success"}
    job = {**step, "run_id": 16, "head_sha": SOURCE}
    jobs: list[Row] = [
        {
            **job,
            "name": "Select native checks",
            "steps": [
                {**step, "name": "Classify changed files"},
            ],
        },
        {
            **job,
            "name": "Swift tests and unsigned app builds",
            "steps": [
                {**step, "name": "Verify required result"},
                {**step, "name": f"CI-v1 refs/heads/release {SOURCE} full 2 release"},
            ],
        },
        {
            **job,
            "name": "Run Swift tests and unsigned app builds",
            "steps": [
                {**step, "name": name}
                for name in (
                    "Analyze production Swift with pinned SwiftLint",
                    "Run selected native checks",
                    "Run Swift package tests",
                    "Build unsigned iPhone simulator app",
                    "Build unsigned generic iPhone app",
                    f"Source-v1 {SOURCE} 2",
                )
            ],
        },
    ]
    data: dict[str, object] = {
        "/git/commits/" + SOURCE: {"sha": SOURCE, "tree": {"sha": TREE}},
        "/actions/workflows/ios.yml": {"id": 23, "path": path, "state": "active"},
        f"/actions/workflows/ios.yml/runs?event=push&head_sha={SOURCE}&per_page=20": {
            "total_count": 1,
            "workflow_runs": [run],
        },
        "/actions/runs/16": run,
        "/actions/runs/16/attempts/2/jobs?per_page=20": {
            "total_count": 3,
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
        ("head_branch", "main"),
        ("event", "workflow_dispatch"),
        ("created_at", "2000-01-01T00:00:00Z"),
        ("repository", {"full_name": "elsewhere/repo"}),
    ):
        changed = {**data, "/actions/runs/16": {**run, field: value}}
        with pytest.raises((ValueError, KeyError)):
            _ = ci_proof.release(changed.__getitem__, SOURCE, TREE)
    for index in range(6):
        broken = copy.deepcopy(jobs)
        rows(broken[2]["steps"])[index]["conclusion"] = "skipped"
        changed = {
            **data,
            "/actions/runs/16/attempts/2/jobs?per_page=20": {
                "total_count": 3,
                "jobs": broken,
            },
        }
        with pytest.raises(EvidenceError):
            _ = ci_proof.release(changed.__getitem__, SOURCE, TREE)
    with pytest.raises(EvidenceError):
        _ = ci_proof.release(data.__getitem__, SOURCE, HEAD)


def main_jobs(run_id: int, workflow: str, mode: str, policy: str) -> list[Row]:
    native = workflow == "ios"
    jobs: list[Row] = []

    def job(name: str, *steps: str, skipped: bool = False) -> None:
        jobs.append(
            {
                "name": name,
                "head_sha": HEAD,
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
        f"CI-v1 refs/pull/7/merge {MERGE} {mode} 2 {policy}",
        *(() if native else ("Verify fuzz result",)),
    )
    if native:
        job(
            "Run Swift tests and unsigned app builds",
            "Analyze production Swift with pinned SwiftLint",
            "Run selected native checks",
            f"Source-v1 {MERGE} 2",
            skipped=mode in {"catalog", "maintenance", "python"},
        )
    else:
        job(
            "Run Python quality and package checks",
            "Scan Git history for credentials",
            "Run selected Python checks",
            f"Source-v1 {MERGE} 2",
        )
        job(
            "Coverage-guided input fuzzing",
            "Replay synthetic seeds and run mutation campaigns",
            f"Source-v1 {MERGE} 2",
            skipped=mode not in {"python", "full", "combined"},
        )
    return jobs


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
        "/pulls/7/reviews?per_page=100": [
            {
                "state": "APPROVED",
                "commit_id": HEAD,
                "user": {"login": "reviewer", "type": "User"},
                "author_association": "MEMBER",
            }
        ],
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
    receipt = ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, mode)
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
            rows(data["/pulls/7/reviews?per_page=100"])[0],
            "commit_id",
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
        _ = ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, "combined")


def test_ready_reuse_requires_as_many_independent_approvals_as_the_active_rule() -> (
    None
):
    data = main_metadata("full", approvals=2)
    reviews = rows(data["/pulls/7/reviews?per_page=100"])
    data["/pulls/7/reviews?per_page=100"] = [reviews[0], reviews[0]]
    with pytest.raises(EvidenceError):
        _ = ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, "full")
    independent = {**reviews[0], "user": {"login": "second-reviewer", "type": "User"}}
    data["/pulls/7/reviews?per_page=100"] = [reviews[0], independent]
    assert ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, "full")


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
    assert ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, "maintenance")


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
    ("login", "expected"),
    [("greptile-apps[bot]", 1), ("coderabbitai[bot]", 1), ("unknown-app[bot]", 0)],
)
def test_only_trusted_review_apps_count_when_they_actually_approve(
    login: str, expected: int
) -> None:
    data = main_metadata("full")
    review = rows(data["/pulls/7/reviews?per_page=100"])[0]
    review["user"] = {"login": login, "type": "Bot"}
    review["author_association"] = "NONE"
    assert ci_proof.approval_count(data.__getitem__, 7, "author", HEAD) == expected


def test_complete_ready_workers_cover_a_narrower_squash_delta() -> None:
    data = main_metadata("full")
    assert ci_proof.main_push(data.__getitem__, SOURCE, TREE, BASE, "maintenance")
