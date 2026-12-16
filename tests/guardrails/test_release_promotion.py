import subprocess
import sys
from pathlib import Path

from tests.guardrails.release_git_fixtures import synthetic_release_base
from tests.guardrails.release_version_fixtures import (
    ROOT,
    commit_release_tree,
    git_output,
)


def test_hotfix_squashes_onto_main_without_moving_the_shipped_tag(
    tmp_path: Path,
) -> None:
    repo = tmp_path / "repo"
    base = synthetic_release_base(repo, "main")
    _ = git_output(repo, "checkout", "-b", "release/patch")
    _ = (repo / "hotfix.txt").write_text("synthetic repair")
    _ = commit_release_tree(repo, "reviewed hotfix")
    _ = git_output(repo, "checkout", "main")
    _ = git_output(repo, "merge", "--squash", "release/patch")
    source = commit_release_tree(repo, "squash reviewed hotfix")
    assert git_output(repo, "show", "-s", "--format=%P", source) == base
    assert git_output(repo, "rev-parse", "receiver-v1.1.3^{commit}") == base
    assert (repo / "hotfix.txt").read_text() == "synthetic repair"


def test_only_exact_pre_trunk_receiver_uses_main_ancestry() -> None:
    # No checkout history or remote refs are needed for this policy test.
    program = """
from pathlib import Path
from unittest.mock import patch
from release_authority import Baseline
from release_baseline import baseline_ancestry

published = Baseline(
    tag="receiver-v1.3.0",
    tag_object="f1f7e42d7fcdf07de96d4870ab34c4daac7636c2",
    commit="c19b725f30a85503c8ca04e7172756c03ed7a14a",
    release_id=480513951,
)
main = "fe96f3bda2b3c0745e58816b8cb49425c9b4886a"
source = "b" * 40
for change in ({}, {"tag": "receiver-v1.3.1"}, {"tag_object": "a"*40},
               {"commit": "c"*40}, {"release_id": 123}):
    baseline = published.model_copy(update=change)
    with patch("release_baseline.git") as git:
        baseline_ancestry(Path.cwd(), source, baseline)
        git.assert_called_once_with(
            Path.cwd(), "merge-base", "--is-ancestor",
            baseline.commit if change else main, source,
        )
"""
    _ = subprocess.run(
        [sys.executable, "-c", program],
        cwd=ROOT / "scripts",
        check=True,
        timeout=10,
    )
