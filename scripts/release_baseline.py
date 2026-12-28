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
)
from release_review import verified_merge_commit
from release_versions import (
    ComponentSnapshot,
    ReleaseError,
    parse_receiver_release_tag,
    read_component_snapshot,
)

if TYPE_CHECKING:
    from collections.abc import Iterator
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


def components_at(repo: Path, commit: str) -> ComponentSnapshot:
    return read_component_snapshot(
        git(repo, "show", f"{commit}:component-versions.json"),
        surface="release component index",
    )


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
    if components_at(repo, commit).receiver_tag != base_tag:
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


def named_steps(job: dict[str, JsonValue], name: str) -> list[dict[str, JsonValue]]:
    steps = job.get("steps")
    if not isinstance(steps, list):
        return []
    return [
        step for step in steps if isinstance(step, dict) and step.get("name") == name
    ]


def passed(record: dict[str, JsonValue]) -> bool:
    return record.get("status") == "completed" and record.get("conclusion") == "success"


def python_tag_proof(
    jobs: list[dict[str, JsonValue]], aggregate: dict[str, JsonValue]
) -> bool:
    workers = [
        job
        for job in jobs
        if job.get("name") == "Run Python quality and package checks"
    ]
    proofs = [
        (job, step)
        for job in jobs
        for step in named_steps(job, "Verify iOS checkpoint tag")
    ]
    job_ids = [job.get("id") for job in jobs]
    if len(proofs) != 1 or job_ids.count(aggregate.get("id")) != 1:
        return False
    signer, step = proofs[0]
    results = named_steps(aggregate, "Verify required result")
    if not workers:
        return signer is aggregate and not results and passed(step)
    return (
        len(workers) == 1
        and signer is workers[0]
        and len(results) == 1
        and passed(results[0])
        and passed(step)
        and passed(signer)
        and job_ids.count(signer.get("id")) == 1
        and signer.get("head_sha") == aggregate.get("head_sha")
        and job_matches_run(
            signer,
            integer(aggregate.get("run_id")),
            integer(aggregate.get("run_attempt")),
        )
    )


def successful_workflow_run(
    repo: Path,
    run: dict[str, JsonValue],
    *,
    context: str,
    commit: str,
    require_signing: bool = False,
) -> bool:
    if not isinstance(run.get("repository"), dict):
        return False
    if (
        not passed(run)
        or object_value(run.get("repository")).get("full_name") != REPOSITORY
    ):
        return False
    run_id, attempt = integer(run.get("id")), integer(run.get("run_attempt"))
    jobs = pages(repo, f"/actions/runs/{run_id}/attempts/{attempt}/jobs", "jobs")
    matching = [job for job in jobs if job.get("name") == context]
    return (
        len(matching) == 1
        and matching[0].get("head_sha") == commit
        and passed(matching[0])
        and job_matches_run(matching[0], run_id, attempt)
        and (not require_signing or python_tag_proof(jobs, matching[0]))
    )


def exact_integer_identity(value: JsonValue, expected: int) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value == expected


def positive_integer_identity(value: JsonValue) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def job_matches_run(job: dict[str, JsonValue], run_id: int, attempt: int) -> bool:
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
        and job_matches_run(job, tag_run_id, tag_attempt)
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
    tag_runs = [run for run in runs if run.get("head_branch") == tag]
    legacy = identity == LEGACY_IOS_CHECKPOINT_TAGGER[:3]
    if not tag_runs or any(
        not positive_integer_identity(r.get("id")) for r in tag_runs
    ):
        return False
    run = max(tag_runs, key=lambda value: integer(value.get("id")))
    if (
        run.get("event") != "push"
        or run.get("head_sha") != commit
        or run.get("path") != f".github/workflows/{workflow}"
        or sum(r.get("id") == run["id"] for r in tag_runs) != 1
    ):
        return False
    if not legacy:
        return successful_workflow_run(
            repo,
            run,
            context=context,
            commit=commit,
            require_signing=workflow == "python.yml",
        )
    if workflow == "python.yml":
        return legacy_python_checkpoint_passed(
            repo, identity=identity, tag_run=run, runs=runs
        )
    run_id, attempt = LEGACY_IOS_TAG_RUN
    return (
        exact_integer_identity(run.get("id"), run_id)
        and exact_integer_identity(run.get("run_attempt"), attempt)
        and successful_workflow_run(repo, run, context=context, commit=commit)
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


def ios_identity(tag: str) -> tuple[int, ...]:
    match = IOS_TAG.fullmatch(tag)
    if match is None:
        message = "invalid iOS checkpoint tag"
        raise ReleaseError(message)
    return tuple(int(part) for part in match.groups())


def checkpoint_refs(repo: Path, policy: ReleasePolicy) -> dict[str, JsonValue]:
    retired = {entry.tag for entry in policy.retired_tags}
    checkpoints: dict[str, JsonValue] = {}
    for ref in pages(repo, "/git/matching-refs/tags/ios-v"):
        name = ref.get("ref")
        if not isinstance(name, str) or not name.startswith("refs/tags/ios-v"):
            msg = "invalid iOS checkpoint ref"
            raise ReleaseError(msg)
        name = name.removeprefix("refs/tags/")
        if name in checkpoints:
            msg = "duplicate iOS checkpoint ref"
            raise ReleaseError(msg)
        if IOS_TAG.fullmatch(name) and name not in retired:
            checkpoints[name] = ref.get("object")
    return checkpoints


def require_new_build(
    build: int, checkpoints: dict[str, JsonValue], policy: ReleasePolicy
) -> None:
    retired = {
        entry.tag for entry in policy.retired_tags if IOS_TAG.fullmatch(entry.tag)
    }
    reserved = max(
        (ios_identity(name)[-1] for name in checkpoints.keys() | retired), default=0
    )
    if build <= reserved:
        message = f"new iOS build must exceed reserved build {reserved}"
        raise ReleaseError(message)


def latest_checkpoint(
    repo: Path,
    policy: ReleasePolicy,
    *,
    exclude: str | None = None,
    after: str | None = None,
    published_app: str | None = None,
) -> Baseline | None:
    checkpoints = checkpoint_refs(repo, policy)
    if exclude is not None:
        _ = checkpoints.pop(exclude, None)
    return select_checkpoint(
        repo, policy, checkpoints, after=after, published_app=published_app
    )


def select_checkpoint(
    repo: Path,
    policy: ReleasePolicy,
    checkpoints: dict[str, JsonValue],
    *,
    after: str | None = None,
    published_app: str | None = None,
) -> Baseline | None:
    verified = verified_checkpoints(
        repo, policy, checkpoints, after=after, published_app=published_app
    )
    return next((pin for pin, _ in verified), None)


def verified_checkpoints(
    repo: Path,
    policy: ReleasePolicy,
    checkpoints: dict[str, JsonValue],
    *,
    after: str | None,
    published_app: str | None,
) -> Iterator[tuple[Baseline, ComponentSnapshot]]:
    for name in sorted(checkpoints, key=ios_identity, reverse=True):
        if after is not None and ios_identity(name) <= ios_identity(after):
            break
        if published_app is not None and name != published_app:
            continue
        oid, commit = public_tag(repo, name)
        listed = object_value(checkpoints[name])
        if listed.get("type") != "tag" or listed.get("sha") != oid:
            msg = "iOS checkpoint tag moved during verification"
            raise ReleaseError(msg)
        if oid in policy.revoked_tag_objects or commit in policy.revoked_commits:
            continue
        if not checkpoint_passed(repo, name, oid, commit):
            continue
        app = components_at(repo, commit)
        if app.ios_tag != name:
            msg = "iOS checkpoint tag differs from its source component index"
            raise ReleaseError(msg)
        yield Baseline(tag=name, tag_object=oid, commit=commit, release_id=None), app


def ios_baseline(
    repo: Path, tag: str, policy: ReleasePolicy, *, local: bool = False
) -> Baseline:
    checkpoints = checkpoint_refs(repo, policy)
    if not local:
        _ = checkpoints.pop(tag, None)
    require_new_build(ios_identity(tag)[-1], checkpoints, policy)
    previous = select_checkpoint(repo, policy, checkpoints)
    if previous is None:
        message = "no previous verified iOS checkpoint"
        raise ReleaseError(message)
    if ios_identity(previous.tag) >= ios_identity(tag):
        message = "iOS checkpoint must advance its independent baseline"
        raise ReleaseError(message)
    return previous


def receiver_compatibility(
    repo: Path,
    receiver: Baseline,
    policy: ReleasePolicy,
    candidate: ComponentSnapshot,
    *,
    published: bool,
) -> Baseline | None:
    previous = components_at(repo, receiver.commit)
    checkpoints = checkpoint_refs(repo, policy)
    # Reverify a retained app pin even when it predates the last Receiver.
    eligible = {
        name: ref
        for name, ref in checkpoints.items()
        if ios_identity(name) > ios_identity(previous.ios_tag)
        or name == previous.ios_tag == candidate.ios_tag
    }
    for checkpoint, app in verified_checkpoints(
        repo,
        policy,
        eligible,
        after=None,
        published_app=candidate.ios_tag if published else None,
    ):
        verified_merge_commit(repo, checkpoint.commit)
        if (
            checkpoint.commit == git(repo, "rev-parse", "HEAD")
            or app.release_scope != "ios"
            or not app.batch_schema_id.strip()
        ):
            message = "invalid independent iOS checkpoint source or components"
            raise ReleaseError(message)
        newer = app.receiver_tag == receiver.tag and app.ios_build > previous.ios_build
        if (
            (newer or app.ios_tag == previous.ios_tag)
            and app.batch_schema_id == previous.batch_schema_id
            and app.batch_version == previous.batch_version
        ):
            break
    else:
        checkpoint, app = None, previous
    reuse = candidate.ios_tag == app.ios_tag
    if candidate.release_scope == "coordinated" and not reuse:
        if not published:
            require_new_build(candidate.ios_build, checkpoints, policy)
        if candidate.ios_build <= app.ios_build or ios_identity(
            candidate.ios_tag
        ) <= ios_identity(app.ios_tag):
            message = "a new coordinated app must advance the verified iOS baseline"
            raise ReleaseError(message)
        return None
    if candidate.release_scope == "receiver" and (
        not reuse
        or candidate.batch_schema_id != previous.batch_schema_id
        or candidate.batch_version != previous.batch_version
    ):
        message = (
            "receiver scope must preserve verified iOS identity and Batch Protocol"
        )
        raise ReleaseError(message)
    if checkpoint is None:
        verify_published_app_tree(repo, receiver, previous)
    elif candidate.release_scope == "coordinated":
        verify_ios_tree(repo, checkpoint.commit)
    return checkpoint


def verify_published_app_tree(
    repo: Path, receiver: Baseline, previous: ComponentSnapshot
) -> None:
    """Trace an unpinned app back to the signed release that shipped its tree."""
    verify_ios_tree(repo, receiver.commit)
    tree = git(repo, "rev-parse", f"{receiver.commit}:ios")
    while previous.release_scope == "receiver":
        version = parse_receiver_release_tag(previous.receiver_tag).version.as_tuple()
        earlier = published_receiver(repo, before=version)
        app = components_at(repo, earlier.commit)
        if (
            app.ios_tag != previous.ios_tag
            or app.batch_schema_id != previous.batch_schema_id
            or app.batch_version != previous.batch_version
            or git(repo, "rev-parse", f"{earlier.commit}:ios") != tree
        ):
            message = (
                "reusing this build requires its verified independent iOS checkpoint"
            )
            raise ReleaseError(message)
        previous = app
    if previous.release_scope != "coordinated":
        message = "published Receiver did not establish the app source"
        raise ReleaseError(message)


def verify_ios_tree(repo: Path, reference: str) -> None:
    if git(repo, "rev-parse", f"{reference}:ios") != git(repo, "rev-parse", "HEAD:ios"):
        message = "reusing this build requires the verified iOS source tree"
        raise ReleaseError(message)


def baseline_ancestry(repo: Path, source: str, baseline: Baseline) -> None:
    # The last pre-trunk Receiver was a merge on a separate history. Pin its
    # entire published identity and require descent from the reconciled main line.
    ancestor = baseline.commit
    if baseline == Baseline(
        tag="receiver-v1.3.0",
        tag_object="f1f7e42d7fcdf07de96d4870ab34c4daac7636c2",
        commit="c19b725f30a85503c8ca04e7172756c03ed7a14a",
        release_id=480513951,
    ):
        ancestor = "fe96f3bda2b3c0745e58816b8cb49425c9b4886a"
    _ = git(repo, "merge-base", "--is-ancestor", ancestor, source)
