from __future__ import annotations

import hashlib
import json
import os
import ssl
import sys
from contextlib import closing
from dataclasses import dataclass
from datetime import datetime
from http import HTTPStatus
from http.client import HTTPException, HTTPSConnection
from typing import TYPE_CHECKING, Final, cast

from scripts.ci.jobs import (
    REPO,
    Attempt,
    EvidenceError,
    SourceRun,
    integer,
    obj,
    one,
    require,
    rows,
    sha,
)

if TYPE_CHECKING:
    from scripts.ci.jobs import Reader

ACTIONS_APP: Final = 15368
MAX_BYTES: Final = 512 * 1024
TRUSTED_REVIEW_APPS: Final = frozenset({"coderabbitai[bot]", "greptile-apps[bot]"})


def github(route: str) -> object:
    with closing(
        HTTPSConnection(
            "api.github.com", timeout=5, context=ssl.create_default_context()
        )
    ) as conn:
        conn.request(
            "GET",
            f"/repos/{REPO}{route}",
            headers={
                "Authorization": "Bearer " + os.environ["GH_TOKEN"],
                "Accept": "application/vnd.github+json",
                "User-Agent": "bridge-ci-proof",
            },
        )
        response = conn.getresponse()
        require(
            response.status == HTTPStatus.OK
            and 'rel="next"' not in (response.getheader("Link") or "")
        )
        data = response.read(MAX_BYTES + 1)
        require(len(data) <= MAX_BYTES)
        return cast("object", json.loads(data))


@dataclass(frozen=True)
class ReviewPolicy:
    digest: str
    approvals: int


def review_policy(read: Reader) -> ReviewPolicy:
    rules = rows(read("/rules/branches/main?per_page=100"))
    review = obj(one([r for r in rules if r["type"] == "pull_request"])["parameters"])
    approvals = integer(review["required_approving_review_count"])
    require(
        all(
            review.get(flag) is True
            for flag in (
                "require_last_push_approval",
                "dismiss_stale_reviews_on_push",
                "required_review_thread_resolution",
            )
        )
    )
    checks = obj(
        one([r for r in rules if r["type"] == "required_status_checks"])["parameters"]
    )
    entries = rows(checks["required_status_checks"])
    by_name = {str(check["context"]): check for check in entries}
    workers = {
        "Swift tests and unsigned app builds",
        "Python quality and package checks",
    }
    # The worker contexts may be unpinned in protection. SourceRun/Attempt
    # separately require real successful jobs in the matching Actions workflow.
    require(
        checks.get("strict_required_status_checks_policy") is True
        and len(entries) == len(by_name)
        and (workers | {"Analyze Python"}) <= by_name.keys()
        and by_name["Analyze Python"].get("integration_id") == ACTIONS_APP
        and all(
            by_name[name].get("integration_id", ACTIONS_APP) == ACTIONS_APP
            for name in workers
        )
    )
    normalized = sorted(json.dumps(rule, sort_keys=True) for rule in rules)
    return ReviewPolicy(
        hashlib.sha256(json.dumps(normalized).encode()).hexdigest(), approvals
    )


def approval_count(read: Reader, number: int, author: str, head: str) -> int:
    latest: dict[str, tuple[object, object, object, object]] = {}
    for review in rows(read(f"/pulls/{number}/reviews?per_page=100")):
        state = review["state"]
        if state in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED"):
            user = obj(review["user"])
            latest[str(user["login"])] = (
                state,
                review["commit_id"],
                user["type"],
                review["author_association"],
            )
    require(all(state != "CHANGES_REQUESTED" for state, *_ in latest.values()))
    return sum(
        login != author
        and state == "APPROVED"
        and commit == head
        and (
            (login in TRUSTED_REVIEW_APPS and kind == "Bot")
            or (kind == "User" and association in ("OWNER", "MEMBER", "COLLABORATOR"))
        )
        for login, (state, commit, kind, association) in latest.items()
    )


def main_push(read: Reader, after: str, tree: str, before: str, mode: str) -> str:
    require(
        mode
        in {
            "full",
            "python",
            "native",
            "helper",
            "qa",
            "combined",
            "maintenance",
            "catalog",
        }
    )
    matches = [
        pr
        for pr in rows(read(f"/commits/{after}/pulls?per_page=100"))
        if pr["merge_commit_sha"] == after and obj(pr["base"])["ref"] == "main"
    ]
    number = integer(one(matches)["number"])
    pr = obj(read(f"/pulls/{number}"))
    base, head = obj(pr["base"]), obj(pr["head"])
    require(
        pr["number"] == number
        and pr["merged"] is True
        and pr["state"] == "closed"
        and pr["draft"] is False
        and pr["merge_commit_sha"] == after
        and base["ref"] == "main"
        and obj(base["repo"])["full_name"] == REPO
        and obj(head["repo"])["full_name"] == REPO
    )
    head_sha = sha(head["sha"])
    policy = review_policy(read)
    require(
        approval_count(read, number, str(obj(pr["user"])["login"]), head_sha)
        >= policy.approvals
    )
    links: list[str] = []
    commits: set[str] = set()
    for workflow in ("python", "ios"):
        source = SourceRun(workflow, "pull_request", head_sha, str(head["ref"]))
        attempt = Attempt.load(read, source)
        require(
            datetime.fromisoformat(str(attempt.run["updated_at"]))
            <= datetime.fromisoformat(str(pr["merged_at"]))
        )
        commits.add(attempt.candidate(f"refs/pull/{number}/merge", mode, policy.digest))
        links.append(attempt.link)
    require(len(commits) == 1)
    candidate = commits.pop()
    commit = obj(read(f"/git/commits/{candidate}"))
    require(
        commit["sha"] == candidate
        and obj(commit["tree"])["sha"] == tree
        and [p["sha"] for p in rows(commit["parents"])] == [before, head_sha]
    )
    return " ".join(links)


def release(read: Reader, source: str, tree: str) -> str:
    commit = obj(read(f"/git/commits/{source}"))
    require(commit["sha"] == source and obj(commit["tree"])["sha"] == tree)
    attempt = Attempt.load(read, SourceRun("ios", "push", source, "release"))
    require(attempt.candidate("refs/heads/release", "full", "release") == source)
    return attempt.link


def command(args: list[str]) -> str:
    require(os.environ["GITHUB_REPOSITORY"] == REPO)
    match args:
        case ["policy"]:
            return review_policy(github).digest
        case ["release", source, tree]:
            return release(github, sha(source), sha(tree))
        case ["main", after, tree, before, mode]:
            return main_push(github, sha(after), sha(tree), sha(before), mode)
        case _:
            raise EvidenceError


if __name__ == "__main__":
    try:
        result = command(sys.argv[1:])
    except (KeyError, ValueError, TypeError, OSError, HTTPException, RecursionError):
        sys.exit("Source evidence unavailable or inconsistent")
    _ = sys.stdout.write(result + "\n")
