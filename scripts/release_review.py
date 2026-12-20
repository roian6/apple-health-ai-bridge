#!/usr/bin/env python3
from __future__ import annotations

from typing import TYPE_CHECKING, Final

from ci.jobs import EvidenceError, require_full_push
from ci.reviews import verify_reviews
from pydantic import JsonValue, TypeAdapter
from release_authority import (
    REPOSITORY,
    ReleasePolicy,
    array_value,
    command,
    git,
    integer,
    object_value,
    pages,
    repository_api,
    string,
    verified,
)
from release_versions import ReleaseError

if TYPE_CHECKING:
    from pathlib import Path

GITHUB_ACTIONS_APP: Final = 15368


def main_approvals(repo: Path, policy: ReleasePolicy) -> int:
    # trusted_policy already verified and fetched the protected main tip.
    rules = pages(repo, "/rules/branches/main")
    kinds = {string(rule.get("type")) for rule in rules}
    if (
        not {
            "deletion",
            "non_fast_forward",
            "required_linear_history",
            "pull_request",
            "required_status_checks",
        }
        <= kinds
    ):
        msg = "release protection is incomplete"
        raise ReleaseError(msg)
    for rule in rules:
        ruleset_id = integer(rule.get("ruleset_id"))
        ruleset = repository_api(repo, f"/rulesets/{ruleset_id}")
        if ruleset.get("enforcement") != "active" or (
            "bypass_actors" in ruleset and ruleset["bypass_actors"] != []
        ):
            msg = "release ruleset must be active without bypass actors"
            raise ReleaseError(msg)
    reviews = [
        object_value(rule.get("parameters"))
        for rule in rules
        if rule.get("type") == "pull_request"
    ]
    if not any(
        integer(review.get("required_approving_review_count")) >= 1
        and review.get("dismiss_stale_reviews_on_push") is True
        and review.get("require_last_push_approval") is True
        and review.get("required_review_thread_resolution") is True
        and review.get("allowed_merge_methods") == ["squash"]
        for review in reviews
    ):
        msg = "release review protection is incomplete"
        raise ReleaseError(msg)
    checks = [
        object_value(rule.get("parameters"))
        for rule in rules
        if rule.get("type") == "required_status_checks"
    ]
    if not any(
        check.get("strict_required_status_checks_policy") is True
        and set(policy.required_checks)
        <= {
            string(object_value(item).get("context"))
            for item in array_value(check.get("required_status_checks"))
            if object_value(item).get("integration_id") == GITHUB_ACTIONS_APP
        }
        for check in checks
    ):
        msg = "release required checks are not strict GitHub Actions checks"
        raise ReleaseError(msg)
    return max(
        integer(review.get("required_approving_review_count")) for review in reviews
    )


def verified_merge_commit(repo: Path, commit: str) -> None:
    metadata = repository_api(repo, f"/commits/{commit}")
    commit_data = object_value(metadata.get("commit"))
    verified(commit_data.get("verification"))
    committer = object_value(commit_data.get("committer"))
    if (
        metadata.get("sha") != commit
        or object_value(metadata.get("author")).get("login") != "roian6"
        or object_value(metadata.get("committer")).get("login") != "web-flow"
        or object_value(commit_data.get("author")).get("name") != "Chanhyo Jung"
        or committer.get("name") != "GitHub"
        or string(committer.get("email")).partition("@")
        != ("noreply", "@", "github.com")
    ):
        msg = "source must be a GitHub verified maintainer PR merge"
        raise ReleaseError(msg)


def reviewed_merge(repo: Path, commit: str, approvals: int) -> tuple[int, str]:
    verified_merge_commit(repo, commit)
    matches = [
        pr
        for pr in pages(repo, f"/commits/{commit}/pulls")
        if pr.get("merge_commit_sha") == commit
        and object_value(pr.get("base")).get("ref") == "main"
    ]
    if len(matches) != 1:
        msg = "source must identify exactly one main PR merge"
        raise ReleaseError(msg)
    number = integer(matches[0].get("number"))
    pr = repository_api(repo, f"/pulls/{number}")
    head = object_value(pr.get("head"))
    base = object_value(pr.get("base"))
    if (
        pr.get("merged") is not True
        or pr.get("state") != "closed"
        or pr.get("merge_commit_sha") != commit
        or base.get("ref") != "main"
        or object_value(base.get("repo")).get("full_name") != REPOSITORY
        or object_value(head.get("repo")).get("full_name") != REPOSITORY
    ):
        msg = "PR merge receipt does not bind this repository/source"
        raise ReleaseError(msg)
    head_sha = string(head.get("sha"))
    parents = git(repo, "show", "-s", "--format=%P", commit).split()
    if len(parents) != 1 or head.get("ref") == "main":
        msg = "source must be a reviewed squash into main"
        raise ReleaseError(msg)

    def query(payload: bytes) -> JsonValue:
        return TypeAdapter[JsonValue](JsonValue).validate_json(
            command(repo, "gh", "api", "graphql", "--input", "-", data=payload)
        )

    try:
        verify_reviews(query, number, head_sha, commit, approvals)
    except EvidenceError as exc:
        message = str(exc) or "PR requires current-head approval and resolved threads"
        raise ReleaseError(message) from exc
    except (KeyError, TypeError, ValueError) as exc:
        message = "Incomplete GitHub review evidence"
        raise ReleaseError(message) from exc
    return number, head_sha


def exact_checks(repo: Path, commit: str, policy: ReleasePolicy) -> dict[str, int]:
    result: dict[str, int] = {}
    for name, workflow in policy.required_checks.items():
        runs = pages(
            repo,
            f"/actions/workflows/{workflow}/runs?head_sha={commit}&event=push",
            "workflow_runs",
        )
        runs = [run for run in runs if run.get("head_branch") == "main"]
        if not runs:
            msg = f"missing exact-source push checks: {name}"
            raise ReleaseError(msg)
        run = max(runs, key=lambda item: integer(item.get("id")))
        if (
            run.get("head_sha") != commit
            or run.get("head_branch") != "main"
            or run.get("path") != f".github/workflows/{workflow}"
            or run.get("event") != "push"
            or run.get("status") != "completed"
            or run.get("conclusion") != "success"
            or object_value(run.get("repository")).get("full_name") != REPOSITORY
        ):
            msg = f"nonpassing or wrong-source workflow: {name}"
            raise ReleaseError(msg)
        run_id = integer(run.get("id"))
        attempt = integer(run.get("run_attempt"))
        jobs = pages(repo, f"/actions/runs/{run_id}/attempts/{attempt}/jobs", "jobs")
        matches = [job for job in jobs if job.get("name") == name]
        if (
            len(matches) != 1
            or matches[0].get("head_sha") != commit
            or matches[0].get("conclusion") != "success"
            or matches[0].get("status") != "completed"
        ):
            msg = f"required check must pass on exact source: {name}"
            raise ReleaseError(msg)
        if workflow in {"python.yml", "ios.yml"}:
            gate = matches[0]
            try:
                require_full_push(gate.get("steps"), "refs/heads/main", commit, attempt)
            except EvidenceError as exc:
                msg = f"release requires full main push evidence: {name}"
                raise ReleaseError(msg) from exc
        result[name] = integer(matches[0].get("id"))
    return result
