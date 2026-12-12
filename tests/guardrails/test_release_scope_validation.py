from pathlib import Path
from typing import Literal

import pytest

from tests.guardrails.release_cli import run_release_tool
from tests.guardrails.release_version_fixtures import (
    ReleaseTree,
    commit_release_tree,
    init_release_repo,
    validate_transition,
    write_release_tree,
)


@pytest.mark.parametrize("scope", ["receiver", "coordinated"])
def test_release_notes_accept_component_values_without_stock_prose(
    tmp_path: Path, scope: Literal["receiver", "coordinated"]
) -> None:
    tag = "receiver-v1.2.2"
    release = ReleaseTree("1.2.2", tag, scope, "1.2.1", "56", "1.0.0")
    write_release_tree(tmp_path, release)
    notes = tmp_path / f".github/release/notes-{tag}.md"
    _ = notes.write_text(
        "\n".join(
            [
                f"Install @{tag}. Tested with Python (3.12.0).",
                "| App | `1.2.1 (56)` |",
                "| Wire format | `health_bridge.batch.v1 (1.0.0)` |",
            ]
        )
    )
    result = run_release_tool("validate", "--repo", str(tmp_path), "--tag", tag)
    assert result.returncode == 0, result.stderr


def test_generated_summary_tracks_source_and_rejects_drift(tmp_path: Path) -> None:
    tag = "receiver-v1.2.2"
    write_release_tree(
        tmp_path, ReleaseTree("1.2.2", tag, "receiver", "1.2.3", "63", "1.0.0")
    )
    notes = tmp_path / f".github/release/notes-{tag}.md"
    notes.unlink()
    summary = run_release_tool("version-summary", "--repo", str(tmp_path))
    assert summary.returncode == 0, summary.stderr
    assert "1.2.3 (63)" in summary.stdout
    assert "health_bridge.batch.v1 (1.0.0)" in summary.stdout
    assert "release_scope=receiver" in summary.stdout
    assert tag in summary.stdout
    _ = notes.write_text(summary.stdout)
    result = run_release_tool("validate", "--repo", str(tmp_path), "--tag", tag)
    assert result.returncode == 0, result.stderr
    for old, new in (
        ("63", "62"),
        ("1.0.0", "1.0.1"),
        ("release_scope=receiver", "release_scope=coordinated"),
        (tag, "receiver-v1.2.3"),
    ):
        _ = notes.write_text(f"Install @{tag}\n" + summary.stdout.replace(old, new))
        result = run_release_tool("validate", "--repo", str(tmp_path), "--tag", tag)
        assert result.returncode == 1, result.stdout


@pytest.mark.parametrize(
    "extra", ["@receiver-v1.2.20", "`1.2.1 (55)`", "`health_bridge.batch.v1 (1.0.1)`"]
)
def test_conflicting_notes_cannot_hide_behind_correct_values(
    tmp_path: Path, extra: str
) -> None:
    tag = "receiver-v1.2.2"
    write_release_tree(
        tmp_path, ReleaseTree("1.2.2", tag, "receiver", "1.2.1", "56", "1.0.0")
    )
    notes = tmp_path / f".github/release/notes-{tag}.md"
    _ = notes.write_text(notes.read_text() + extra)
    result = run_release_tool("validate", "--repo", str(tmp_path), "--tag", tag)
    assert result.returncode == 1


def test_component_index_requires_explicit_release_scope(tmp_path: Path) -> None:
    repo = init_release_repo(tmp_path)
    write_release_tree(
        repo,
        ReleaseTree(
            receiver_version="1.0.2",
            release_tag="receiver-v1.0.2",
            release_scope=None,
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.0.0",
        ),
    )
    baseline = commit_release_tree(repo, "baseline without scope")

    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=baseline,
        default_main=baseline,
        baseline=baseline,
    )

    assert completed.returncode == 1
    assert "component version index release_scope must be explicit" in completed.stderr


def test_coordinated_scope_accepts_explicit_multi_component_update(
    tmp_path: Path,
) -> None:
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
            receiver_version="1.1.0",
            release_tag="receiver-v1.1.0",
            release_scope="coordinated",
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "coordinated release")

    completed = validate_transition(
        repo,
        tag="receiver-v1.1.0",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 0, completed.stderr


def test_coordinated_scope_requires_an_additional_component_update(
    tmp_path: Path,
) -> None:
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
            release_scope="coordinated",
            ios_version="1.0.0",
            ios_build="15",
            batch_version="1.0.0",
        ),
    )
    candidate = commit_release_tree(repo, "false coordinated release")

    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 1
    assert "coordinated scope must advance iOS or Batch Protocol" in completed.stderr


def test_release_notes_require_exact_batch_compatibility(tmp_path: Path) -> None:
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
            include_batch_compatibility=False,
        ),
    )
    candidate = commit_release_tree(repo, "missing compatibility note")

    completed = validate_transition(
        repo,
        tag="receiver-v1.0.2",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 1
    assert (
        "release notes must state exact compatible Batch Protocol" in completed.stderr
    )


def test_release_notes_scope_marker_matches_component_index(tmp_path: Path) -> None:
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
            receiver_version="1.1.0",
            release_tag="receiver-v1.1.0",
            release_scope="coordinated",
            ios_version="1.1.0",
            ios_build="16",
            batch_version="1.0.0",
            notes_scope="receiver",
        ),
    )
    candidate = commit_release_tree(repo, "mismatched notes")

    completed = validate_transition(
        repo,
        tag="receiver-v1.1.0",
        tag_target=candidate,
        default_main=candidate,
        baseline=baseline,
    )

    assert completed.returncode == 1
    assert "release notes do not match release_scope" in completed.stderr
