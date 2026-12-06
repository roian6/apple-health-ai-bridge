#!/usr/bin/env python3
from __future__ import annotations

import re
from datetime import datetime
from typing import TYPE_CHECKING, ClassVar, Final

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    JsonValue,
    TypeAdapter,
    ValidationError,
)
from release_authority import (
    LEGACY_IOS_CHECKPOINT_TAGGER,
    REPOSITORY,
    Baseline,
    ReleasePolicy,
    git,
    integer,
    object_value,
    pages,
    public_tag,
    string,
)
from release_versions import ReleaseError, parse_receiver_release_tag

if TYPE_CHECKING:
    from pathlib import Path

IOS_TAG: Final = re.compile(r"ios-v([0-9]+)\.([0-9]+)\.([0-9]+)-build\.([1-9][0-9]*)")
LEGACY_IOS_PYTHON_TAG_RUN: Final = (35818524207, 1, 107045187327)
LEGACY_IOS_PYTHON_MAIN_RUN: Final = (35695122843, 1)
LEGACY_IOS_TAG_RUN: Final = (35818524106, 1)
LEGACY_PYTHON_TAG_STEPS: Final = (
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


class ReleaseSummary(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(frozen=True, strict=True)
    id: int = Field(gt=0)
    tag_name: str
    draft: bool
    prerelease: bool
    published_at: str | None


def publication_time(value: JsonValue) -> datetime:
    if not isinstance(value, str):
        message = "published Receiver release requires a publication timestamp"
        raise ReleaseError(message)
    try:
        timestamp = datetime.fromisoformat(value)
    except ValueError as exc:
        message = "invalid Receiver publication timestamp"
        raise ReleaseError(message) from exc
    if timestamp.tzinfo is None:
        message = "publication timestamp requires a timezone"
        raise ReleaseError(message)
    return timestamp


def published_receiver(
    repo: Path,
    *,
    before: tuple[int, int, int] | None = None,
    compatible_tag: str | None = None,
) -> Baseline:
    releases: list[tuple[datetime, tuple[int, int, int], str, int]] = []
    for document in pages(repo, "/releases"):
        release = ReleaseSummary.model_validate(document)
        name = release.tag_name
        if not name.startswith(("receiver-v", "v1.0.")):
            continue
        if release.draft or release.prerelease:
            continue
        if compatible_tag is not None and name != compatible_tag:
            continue
        parsed = parse_receiver_release_tag(name)
        if parsed.is_prerelease:
            continue
        version = parsed.version.as_tuple()
        if before is not None and version >= before:
            continue
        published_time = publication_time(release.published_at)
        releases.append((published_time, version, name, release.id))
    if (
        not releases
        or len({name for _, _, name, _ in releases}) != len(releases)
        or len({identity for _, _, _, identity in releases}) != len(releases)
    ):
        msg = "missing or duplicate published Receiver release identity"
        raise ReleaseError(msg)
    _, version, base_tag, release_id = max(releases)
    if version != max(value[1] for value in releases):
        message = "published stable Receiver versions are not monotonic"
        raise ReleaseError(message)
    oid, commit = public_tag(repo, base_tag)
    components = object_value(
        TypeAdapter[JsonValue](JsonValue).validate_json(
            git(repo, "show", f"{commit}:component-versions.json")
        )
    )
    if components.get("receiver_cli") != {
        "version": str(parse_receiver_release_tag(base_tag).version),
        "release_tag": base_tag,
    }:
        message = "published Receiver tag does not match its source component baseline"
        raise ReleaseError(message)
    return Baseline(tag=base_tag, tag_object=oid, commit=commit, release_id=release_id)


def receiver_baseline(
    repo: Path, tag: str, policy: ReleasePolicy, *, published: bool = False
) -> Baseline:
    candidate = parse_receiver_release_tag(tag).version.as_tuple()
    baseline = published_receiver(
        repo,
        before=candidate if published else None,
    )
    version = parse_receiver_release_tag(baseline.tag).version.as_tuple()
    if version >= candidate:
        msg = "candidate must advance the last published Receiver release"
        raise ReleaseError(msg)
    if candidate[:2] == version[:2]:
        retired = {entry.tag: entry for entry in policy.retired_tags}
        for patch in range(version[2] + 1, candidate[2]):
            skipped = f"receiver-v{version[0]}.{version[1]}.{patch}"
            entry = retired.get(skipped)
            if entry is None or public_tag(repo, skipped) != (
                entry.tag_object,
                entry.commit,
            ):
                msg = "patch gap requires an exact retired unpublished tag record"
                raise ReleaseError(msg)
    return baseline


def ios_compatibility(repo: Path, commit: str) -> Baseline:
    components = object_value(
        TypeAdapter[JsonValue](JsonValue).validate_json(
            git(repo, "show", f"{commit}:component-versions.json")
        )
    )
    receiver = object_value(components.get("receiver_cli"))
    return published_receiver(repo, compatible_tag=string(receiver.get("release_tag")))


def successful_workflow_run(
    repo: Path,
    run: dict[str, JsonValue],
    *,
    context: str,
    commit: str,
    bind_job: bool = False,
) -> bool:
    if bind_job and not isinstance(run.get("repository"), dict):
        return False
    if (
        run.get("status") != "completed"
        or run.get("conclusion") != "success"
        or object_value(run.get("repository")).get("full_name") != REPOSITORY
    ):
        return False
    run_id, attempt = integer(run.get("id")), integer(run.get("run_attempt"))
    jobs = pages(repo, f"/actions/runs/{run_id}/attempts/{attempt}/jobs", "jobs")
    matching = [job for job in jobs if job.get("name") == context]
    return (
        len(matching) == 1
        and matching[0].get("head_sha") == commit
        and matching[0].get("status") == "completed"
        and matching[0].get("conclusion") == "success"
        and (not bind_job or legacy_job_matches_run(matching[0], run_id, attempt))
    )


def exact_integer_identity(value: JsonValue, expected: int) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value == expected


def positive_integer_identity(value: JsonValue) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def legacy_job_matches_run(
    job: dict[str, JsonValue], run_id: int, attempt: int
) -> bool:
    return (
        positive_integer_identity(job.get("id"))
        and exact_integer_identity(job.get("run_id"), run_id)
        and exact_integer_identity(job.get("run_attempt"), attempt)
    )


def legacy_python_steps_match(steps: JsonValue) -> bool:
    if not isinstance(steps, list) or len(steps) != len(LEGACY_PYTHON_TAG_STEPS):
        return False
    return all(
        isinstance(step, dict)
        and exact_integer_identity(step.get("number"), number)
        and step.get("name") == name
        and step.get("status") == "completed"
        and step.get("conclusion") == conclusion
        for step, (number, name, conclusion) in zip(
            steps, LEGACY_PYTHON_TAG_STEPS, strict=True
        )
    )


def legacy_python_checkpoint_passed(
    repo: Path,
    *,
    identity: tuple[str, str, str],
    tag_run: dict[str, JsonValue],
    runs: list[dict[str, JsonValue]],
) -> bool:
    if identity != LEGACY_IOS_CHECKPOINT_TAGGER[:3]:
        return False
    tag, _tag_object, commit = identity
    tag_run_id, tag_attempt, tag_job_id = LEGACY_IOS_PYTHON_TAG_RUN
    if (
        not exact_integer_identity(tag_run.get("id"), tag_run_id)
        or not exact_integer_identity(tag_run.get("run_attempt"), tag_attempt)
        or tag_run.get("head_branch") != tag
        or tag_run.get("head_sha") != commit
        or tag_run.get("path") != ".github/workflows/python.yml"
        or tag_run.get("status") != "completed"
        or tag_run.get("conclusion") != "failure"
        or not isinstance(tag_run.get("repository"), dict)
        or object_value(tag_run.get("repository")).get("full_name") != REPOSITORY
    ):
        return False
    jobs = pages(
        repo,
        f"/actions/runs/{tag_run_id}/attempts/{tag_attempt}/jobs",
        "jobs",
    )
    failed_jobs = [
        job
        for job in jobs
        if exact_integer_identity(job.get("id"), tag_job_id)
        and legacy_job_matches_run(job, tag_run_id, tag_attempt)
        and job.get("name") == "Python quality and package checks"
        and job.get("head_sha") == commit
        and job.get("status") == "completed"
        and job.get("conclusion") == "failure"
    ]
    if len(jobs) != 1 or len(failed_jobs) != 1:
        return False
    if not legacy_python_steps_match(failed_jobs[0].get("steps")):
        return False
    main_run_id, main_attempt = LEGACY_IOS_PYTHON_MAIN_RUN
    main_runs = [
        run
        for run in runs
        if exact_integer_identity(run.get("id"), main_run_id)
        and exact_integer_identity(run.get("run_attempt"), main_attempt)
        and run.get("event") == "push"
        and run.get("head_branch") == "main"
        and run.get("head_sha") == commit
        and run.get("path") == ".github/workflows/python.yml"
    ]
    return len(main_runs) == 1 and successful_workflow_run(
        repo,
        main_runs[0],
        context="Python quality and package checks",
        commit=commit,
        bind_job=True,
    )


def workflow_checkpoint_passed(
    repo: Path, identity: tuple[str, str, str], workflow: str, context: str
) -> bool:
    tag, _, commit = identity
    runs = pages(
        repo,
        f"/actions/workflows/{workflow}/runs?head_sha={commit}&event=push",
        "workflow_runs",
    )
    tag_runs = [
        run
        for run in runs
        if run.get("head_branch") == tag
        and run.get("head_sha") == commit
        and run.get("path") == f".github/workflows/{workflow}"
    ]
    legacy = identity == LEGACY_IOS_CHECKPOINT_TAGGER[:3]
    if not tag_runs or (
        legacy and any(not positive_integer_identity(r.get("id")) for r in tag_runs)
    ):
        return False
    run = max(tag_runs, key=lambda value: integer(value.get("id")))
    if not legacy:
        return successful_workflow_run(repo, run, context=context, commit=commit)
    if (
        run.get("event") != "push"
        or sum(r.get("id") == run["id"] for r in tag_runs) != 1
    ):
        return False
    if workflow == "python.yml":
        return legacy_python_checkpoint_passed(
            repo, identity=identity, tag_run=run, runs=runs
        )
    run_id, attempt = LEGACY_IOS_TAG_RUN
    return (
        exact_integer_identity(run.get("id"), run_id)
        and exact_integer_identity(run.get("run_attempt"), attempt)
        and successful_workflow_run(
            repo, run, context=context, commit=commit, bind_job=True
        )
    )


def checkpoint_passed(repo: Path, tag: str, tag_object: str, commit: str) -> bool:
    identity = (tag, tag_object, commit)
    try:
        return all(
            workflow_checkpoint_passed(repo, identity, workflow, context)
            for workflow, context in (
                ("python.yml", "Python quality and package checks"),
                ("ios.yml", "Swift tests and unsigned app builds"),
            )
        )
    except ValidationError:
        if identity != LEGACY_IOS_CHECKPOINT_TAGGER[:3]:
            raise
        return False


def ios_baseline(repo: Path, tag: str, retired: frozenset[str]) -> Baseline:
    candidate = IOS_TAG.fullmatch(tag)
    if candidate is None:
        msg = "invalid iOS checkpoint tag"
        raise ReleaseError(msg)
    current = tuple(int(part) for part in candidate.groups())
    checkpoints: list[tuple[tuple[int, ...], str]] = []
    for ref in pages(repo, "/git/matching-refs/tags/ios-v"):
        name = ref.get("ref")
        if not isinstance(name, str):
            msg = "invalid iOS checkpoint ref"
            raise ReleaseError(msg)
        name = name.removeprefix("refs/tags/")
        match = IOS_TAG.fullmatch(name)
        if match is not None and name != tag and name not in retired:
            checkpoints.append((tuple(int(part) for part in match.groups()), name))
    for version, previous in sorted(checkpoints, reverse=True):
        oid, commit = public_tag(repo, previous)
        if not checkpoint_passed(repo, previous, oid, commit):
            continue
        if version >= current:
            message = "iOS checkpoint must advance its independent baseline"
            raise ReleaseError(message)
        return Baseline(tag=previous, tag_object=oid, commit=commit, release_id=None)
    message = "no previous verified iOS checkpoint"
    raise ReleaseError(message)


def baseline_ancestry(repo: Path, source: str, baseline: Baseline) -> None:
    _ = git(repo, "merge-base", "--is-ancestor", baseline.commit, source)
