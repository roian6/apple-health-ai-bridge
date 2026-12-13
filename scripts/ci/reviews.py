"""Review evidence shared by release qualification and main CI reuse."""

from __future__ import annotations

import json
from datetime import datetime
from typing import TYPE_CHECKING, Final

from .jobs import EvidenceError, integer, obj, require, rows, sha

if TYPE_CHECKING:
    from collections.abc import Callable

    from .jobs import Row

# GraphQL Bot logins omit the REST [bot] suffix. Pin both the name and account.
REVIEW_APPS: Final = {"coderabbitai": 136622811, "greptile-apps": 165735046}
QUERY: Final = """
query($number:Int!, $reviews:String, $threads:String,
      $getReviews:Boolean!, $getThreads:Boolean!){
  repository(owner:"roian6", name:"apple-health-ai-bridge"){
    pullRequest(number:$number){
      headRefOid mergeCommit{oid} mergedAt reviewDecision
      author{... on User{databaseId} ... on Bot{databaseId}}
      latestOpinionatedReviews(first:100, after:$reviews) @include(if:$getReviews){
        nodes{
          state submittedAt commit{oid} authorCanPushToRepository
          author{login __typename ... on User{databaseId} ... on Bot{databaseId}}
        }
        pageInfo{hasNextPage endCursor}
      }
      reviewThreads(first:100, after:$threads) @include(if:$getThreads){
        nodes{isResolved} pageInfo{hasNextPage endCursor}
      }
    }
  }
}
"""


def next_page(connection: Row) -> str | None:
    page = obj(connection["pageInfo"])
    if page["hasNextPage"] is False:
        return None
    cursor = page["endCursor"]
    if page["hasNextPage"] is not True or not isinstance(cursor, str) or not cursor:
        raise EvidenceError
    return cursor


def approvers(pr: Row, head: str) -> set[int]:
    author = integer(obj(pr["author"])["databaseId"])
    merged = datetime.fromisoformat(str(pr["mergedAt"]))
    accepted: set[int] = set()
    for review in rows(obj(pr["latestOpinionatedReviews"])["nodes"]):
        require(review["state"] != "CHANGES_REQUESTED")
        if (
            review["state"] != "APPROVED"
            or review["authorCanPushToRepository"] is False
        ):
            continue
        actor = obj(review["author"])
        identity = integer(actor["databaseId"])
        login = actor["login"]
        if not isinstance(login, str) or not login:
            raise EvidenceError
        # GitHub gives an aggregate last-push decision. Reject ambiguous mixtures
        # where an ineligible vote could have supplied the independent approval.
        require(
            review["authorCanPushToRepository"] is True
            and identity != author
            and sha(obj(review["commit"])["oid"]) == head
            and datetime.fromisoformat(str(review["submittedAt"])) <= merged
            and (
                (actor["__typename"] == "Bot" and REVIEW_APPS.get(login) == identity)
                or (
                    actor["__typename"] == "User"
                    and login.casefold() not in REVIEW_APPS
                    and not login.casefold().endswith("[bot]")
                    and identity not in REVIEW_APPS.values()
                )
            )
        )
        accepted.add(identity)
    return accepted


def verify_reviews(
    query: Callable[[bytes], object],
    number: int,
    head: str,
    commit: str,
    approvals: int,
) -> None:
    votes: set[int] = set()
    reviews = threads = None
    for page in range(100):
        variables = {
            "number": number,
            "reviews": reviews,
            "threads": threads,
            "getReviews": page == 0 or reviews is not None,
            "getThreads": page == 0 or threads is not None,
        }
        response = obj(
            query(json.dumps({"query": QUERY, "variables": variables}).encode())
        )
        require("errors" not in response)
        pr = obj(obj(obj(response["data"])["repository"])["pullRequest"])
        # The active rules require someone other than the most recent pusher.
        # Commit authors and committers cannot identify that pusher.
        require(
            pr["reviewDecision"] == "APPROVED"
            and sha(pr["headRefOid"]) == head
            and sha(obj(pr["mergeCommit"])["oid"]) == commit
        )
        if variables["getReviews"]:
            votes.update(approvers(pr, head))
            reviews = next_page(obj(pr["latestOpinionatedReviews"]))
        if variables["getThreads"]:
            connection = obj(pr["reviewThreads"])
            if any(
                node["isResolved"] is not True for node in rows(connection["nodes"])
            ):
                message = "PR has unresolved review threads"
                raise EvidenceError(message)
            threads = next_page(connection)
        if reviews is None and threads is None:
            require(len(votes) >= approvals >= 1)
            return
    raise EvidenceError
