from pathlib import Path
from typing import Literal

import pytest

from tests.guardrails.release_version_fixtures import (
    ReleaseTree,
    commit_release_tree,
    git_output,
    init_release_repo,
    validate_transition,
    write_release_tree,
)


@pytest.mark.parametrize(
    ("scope", "batch"), [("receiver", "1.0.0"), ("coordinated", "1.0.1")]
)
def test_local_transition_rejects_source_drift_with_same_app(
    tmp_path: Path, scope: Literal["receiver", "coordinated"], batch: str
) -> None:
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree("1.1.3", "receiver-v1.1.3", "receiver", "1.1.1", "50", "1.0.0"),
    )
    base = commit_release_tree(repo, "published receiver")
    write_release_tree(
        repo,
        ReleaseTree("1.1.4", "receiver-v1.1.4", scope, "1.1.1", "50", batch),
    )
    _ = (repo / "ios/Changed.swift").write_text("// synthetic source drift\n")
    target = commit_release_tree(repo, "changed source with old version")
    result = validate_transition(
        repo,
        tag="receiver-v1.1.4",
        tag_target=target,
        default_main=target,
        baseline=base,
    )
    assert result.returncode == 1
    assert "iOS source" in result.stderr


@pytest.mark.parametrize("staged", [False, True])
def test_local_transition_rejects_uncommitted_build_bump(
    tmp_path: Path, *, staged: bool
) -> None:
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree("1.1.3", "receiver-v1.1.3", "receiver", "1.1.1", "50", "1.0.0"),
    )
    base = commit_release_tree(repo, "published receiver")
    tag = "receiver-v1.1.4"
    write_release_tree(
        repo, ReleaseTree("1.1.4", tag, "coordinated", "1.1.1", "50", "1.0.1")
    )
    _ = (repo / "ios/Changed.swift").write_text("// synthetic source drift\n")
    target = commit_release_tree(repo, "advance protocol but reuse build 50")

    # All local version surfaces agree, but none can advance the tagged build.
    write_release_tree(
        repo, ReleaseTree("1.1.4", tag, "coordinated", "1.1.1", "51", "1.0.1")
    )
    if staged:
        _ = git_output(repo, "add", ".")
    result = validate_transition(
        repo, tag=tag, tag_target=target, default_main=target, baseline=base
    )
    assert result.returncode == 1
    assert result.stdout == ""
    assert "component versions must match the tag target" in result.stderr


def test_receiver_transition_advances_receiver_only(tmp_path: Path) -> None:
    # Given: a trusted predecessor and a receiver-only candidate.
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.1",
            release_tag="v1.0.1",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "baseline")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "receiver release")

    # When: the CLI validates the pinned target against main and its parent.
    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    # Then: the exact receiver-only transition is accepted.
    assert completed.returncode == 0, completed.stderr


def test_coordinated_scope_accepts_staged_same_receiver_with_new_ios_build(
    tmp_path: Path,
) -> None:
    """A public pre-release tree may already reserve the coordinated version/tag."""
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.1.0",
            release_tag="receiver-v1.1.0",
            release_scope="coordinated",
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "stage coordinated release identity")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.1.0",
            release_tag="receiver-v1.1.0",
            release_scope="coordinated",
            ios_version="1.1.0",
            ios_build="39",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "finalize coordinated release")

    completed = validate_transition(
        repo,
        tag="receiver-v1.1.0",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 0, completed.stderr


def test_same_receiver_version_is_rejected_outside_staged_coordinated_release(
    tmp_path: Path,
) -> None:
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "published receiver release")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    _ = (repo / "README.md").write_text("unrelated change\n", encoding="utf-8")
    candidate = commit_release_tree(repo, "invalid version reuse")

    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 1
    assert "receiver scope must advance Receiver/CLI" in completed.stderr


def test_tag_target_must_equal_trusted_default_main(tmp_path: Path) -> None:
    # Given: a self-consistent release commit that is now behind main.
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.1",
            release_tag="v1.0.1",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "baseline")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    stale_target = commit_release_tree(repo, "stale release")
    _ = (repo / "README.md").write_text("new main state\n", encoding="utf-8")
    default_main = commit_release_tree(repo, "advance main")
    _ = git_output(repo, "checkout", "--detach", stale_target)

    # When: the stale target is compared with the trusted main SHA.
    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=stale_target,
        default_main=default_main,
        baseline=baseline,
    )

    # Then: validation fails before artifact publication.
    assert completed.returncode == 1
    assert "tag target must equal the trusted default-main commit" in completed.stderr


def test_transition_rejects_regressing_component_metadata(tmp_path: Path) -> None:
    # Given: a candidate whose local sources agree while iOS and Batch regress.
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.1",
            release_tag="v1.0.1",
            release_scope="receiver",
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.1.0",
        ),
    )
    baseline = commit_release_tree(repo, "baseline")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="coordinated",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "regressing release")

    # When: transition validation compares the tagged tree with its baseline.
    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    # Then: self-consistent but regressing component metadata is rejected.
    assert completed.returncode == 1
    assert "component versions must not regress from the baseline" in completed.stderr


def test_receiver_scope_preserves_baseline_ios_and_batch(tmp_path: Path) -> None:
    # Given: an explicitly receiver-scoped candidate that also changes iOS.
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.1",
            release_tag="v1.0.1",
            release_scope="receiver",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "baseline")
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope="receiver",
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "invalid receiver release")

    # When: the scoped transition is validated.
    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    # Then: receiver scope cannot hide a simultaneous component update.
    assert completed.returncode == 1
    assert (
        "receiver scope must preserve baseline iOS and Batch Protocol"
        in completed.stderr
    )
