from pathlib import Path

import pytest

from tests.guardrails.release_cli import run_release_tool
from tests.guardrails.release_version_fixtures import (
    ReleaseTree,
    commit_release_tree,
    init_release_repo,
    validate_transition,
    write_release_tree,
)


@pytest.mark.parametrize(
    ("wording", "accepted"),
    [
        pytest.param(
            "<script>(proposed)</script>", False, id="provisional-script-body"
        ),
        pytest.param("<style>(proposed)</style>", False, id="provisional-style-body"),
        pytest.param("<script>final release</script>", True, id="final-script-body"),
        pytest.param("<style>final release</style>", True, id="final-style-body"),
        pytest.param(
            "Fix text\n**Draft release**: details", False, id="later-colon-label"
        ),
        pytest.param("Fix text\n**Draft release**", False, id="later-terminal-label"),
        *[
            pytest.param(
                f"Fix text\n{label}\n{suffix}",
                False,
                id=f"wrapped-label-suffix-{style}-{kind}",
            )
            for style, label in [
                ("strong", "**Draft release**"),
                ("em", "*release draft*"),
            ]
            for kind, suffix in [
                ("colon", ": details"),
                ("version-colon", "v9.0.1: details"),
                ("em-dash", "— details"),
                ("pipe", "| details"),
                ("spaced-hyphen", r"\- details"),
                ("terminal-version", "9.0.1"),
            ]
        ],
        pytest.param(
            "Fix text  \n**Draft release**  \ndetails", False, id="hard-break-label"
        ),
        pytest.param("- Release **draft**", False, id="leading-suffix-emphasis"),
        pytest.param("# Release draft - 9.0.1", False, id="spaced-hyphen-heading"),
        pytest.param("## Draft release v9.0.1", False, id="versioned-heading"),
        pytest.param(
            "## Draft release v9", False, id="single-component-version-heading"
        ),
        pytest.param("# Release draft 9", False, id="plain-single-version-heading"),
        *[
            pytest.param(
                f"Fix an error when opening a{before}{span}{after}in GitHub.",
                True,
                id=f"{style}-label-in-prose{wrap}",
            )
            for style, span in [
                ("strong", "**draft release**"),
                ("em", "*release draft*"),
            ]
            for wrap, before, after in [
                ("", " ", " "),
                ("-wrap-before", "\n", " "),
                ("-wrap-after", " ", "\n"),
                ("-wrap-both", "\n", "\n"),
            ]
        ],
        pytest.param(
            "Fix: release draft-mode editor no longer crashes.",
            True,
            id="hyphenated-prose",
        ),
        pytest.param(
            "Draft release notes are ready for review.", True, id="release-notes-prose"
        ),
        pytest.param(
            "- [x] **Draft release** installation follows.",
            False,
            id="emphasized-label-after-task-marker",
        ),
        pytest.param(
            "The draft  \nproposes a matching Companion build.",
            False,
            id="draft-proposes-across-hard-break",
        ),
        pytest.param(
            "Fix: release draft  \neditor no longer crashes.",
            True,
            id="final-prose-across-hard-break",
        ),
        *[
            pytest.param(
                f"- **Draft{inside}release**{after}installation follows.",
                False,
                id=f"emphasized-label-before-inline-continuation{wrap}",
            )
            for wrap, inside, after in [
                ("", " ", " "),
                ("-wrap-inside", "\n  ", " "),
                ("-wrap-after", " ", "\n  "),
                ("-wrap-both", "\n  ", "\n  "),
            ]
        ],
        pytest.param("- [ ] Draft release", False, id="unchecked-task-label"),
        pytest.param("- [x] Draft release", False, id="checked-task-label"),
        pytest.param(
            "> 1. **Draft release**\n>    Installation follows.",
            False,
            id="quoted-provisional-list",
        ),
        pytest.param(
            "> 1. **Draft release**\n>    installation follows.",
            False,
            id="styled-label-with-lowercase-continuation",
        ),
        pytest.param(
            "> 1. **Draft release** <em>\n>    installation follows.</em>",
            False,
            id="local-label-before-separate-continuing-emphasis",
        ),
        pytest.param(
            (
                '\n[g]: /ok\n "hello\n| Status | Version |\n| --- | --- |\n'
                '| (proposed) | final |\nend"'
            ),
            False,
            id="table-interrupts-reference-title",
        ),
        pytest.param(
            "- Release draft\n  editor no longer crashes.",
            True,
            id="wrapped-final-list-prose",
        ),
        pytest.param(
            "- Release draft\n  Editor for GitHub no longer crashes.",
            True,
            id="wrapped-prose-with-uppercase-continuation",
        ),
        pytest.param(
            "- **Release draft\n  editor** no longer crashes.",
            True,
            id="continuous-emphasis-across-prose-wrap",
        ),
        pytest.param(
            "- **Release *draft*\n  editor** no longer crashes.",
            True,
            id="nested-word-in-continuously-emphasized-prose",
        ),
        pytest.param(
            "\n| Status | Notes |\n| --- | --- |\n| Draft release | editor fixes |",
            False,
            id="distinct-visible-table-cells",
        ),
        pytest.param(
            '<div title="final">Dr<em>aft</em>: Coordinated release</div>',
            False,
            id="visible-html-body",
        ),
        pytest.param("(pro~~pos~~ed)", False, id="visible-strikethrough"),
        ("**Coordinated release draft**", False),
        ("1. Draft release", False),
        ("1. **Draft release**\n   Installation follows.", False),
        ("- Release **draft**\n  Installation follows.", False),
        ("1. Fix: release draft\n   editor no longer crashes.", True),
        ("12) **Release draft**", False),
        ("- 1. Dr&#97;ft release", False),
        ("* Draft release", False),
        ("Fix: release draft editor no longer crashes.", True),
        ("Fix: release draft\neditor no longer crashes.", True),
        ("1. Fix: release draft editor no longer crashes.", True),
        ("Fix: release draft", False),
        ("## Upcoming coordinated release draft", False),
        ("The draft proposes a matching Companion build.", False),
        ("Compatible iOS Companion: `9.0.1 (8)` (proposed)", False),
        ("**Draft: Coordinated release.**", False),
        ("Compatible iOS Companion: `9.0.1 (8)`\n\n(proposed)", False),
        ("## __PrOpOsEd__", False),
        ("(pro**pos**ed)", False),
        ("## Dra&#102;t: Coordinated release", False),
        ("### Coordinated release — proposal", False),
        ("The dr<!-- split -->aft pro<em>pos</em>es a separate build.", False),
        (
            (
                '## <!-- [guide](https://example.invalid/ " -->'
                'Draft: Coordinated release<!-- ") -->'
            ),
            False,
        ),
        ("## <!-- [guide]( -->Dra&#102;t: Coordinated release<!-- ) -->", False),
        (r"\(p**ro**posed\)", False),
        ("[Coordinated release dra**ft**](https://example.invalid/final)", False),
        ("Fix a crash when reopening a saved draft.", True),
        ("Fix an error when opening a release draft in GitHub.", True),
        ("Fix an error when opening a draft release in GitHub.", True),
        ("Fix a crash when reopening a saved draft.\n\n## Release assets", True),
        ("[Upgrade guide](https://example.invalid/(proposed)/draft)", True),
        ("[Upgrade guide](\n  https://example.invalid/(proposed)\n)", True),
        ("[Upgrade <em>guide</em>](\nhttps://example.invalid/(proposed))", True),
        ("[Broken link](\n\nhttps://example.invalid/(proposed))", False),
        ('[Broken link](\n\n"(proposed)")', False),
        (r"\<!-- (proposed) -->", False),
        ("[Not a link]<!-- boundary -->(https://example.invalid/(proposed))", False),
        ("[Setup][guide]\n\n[guide]: https://example.invalid/(proposed)", True),
        ("\n[g]:\n  https://example.invalid/(proposed)", True),
        ("## Guides\n[g]:\n  https://example.invalid/(proposed)", True),
        ('\n[g]:\n  https://example.invalid/guide\n  "(proposed)"', True),
        ('\n[g]:\n  https://example.invalid/(proposed) "first\n  second"', True),
        ('\n[g]:\n  /guide\n  "first\n  (proposed)"', True),
        ('\n[g]: /ok\n "hello\n# (proposed)\nend"', False),
        ('\n[g]: /ok\n "hello\n- (proposed)\nend"', False),
        ('\n[g]: /ok\n "hello\n> (proposed)\nend"', False),
        ('\n[g]: /ok\n "hello\n---\n(proposed)\nend"', False),
        ('\n[g]: /ok\n "hello\n~~~\n(proposed)\n~~~\nend"', False),
        ("\n[g]:\n# (proposed)", False),
        ("\n[g]:\n1. (proposed)", False),
        ('\n[g]: /ok\n "hello\n(proposed)\nend"', True),
        ('\n[g]: /ok\n "hello\n<!-- comment -->\n(proposed)\nend"', False),
        ('\n[g]: /ok\n "hello\n<table>\n(proposed)\n</table>\nend"', False),
        ('\n[g]: /ok\n "hello\n    <div>(proposed)</div>\n    end"', True),
        ('\n- [g]: /ok\n  "hello\n    # (proposed)\n  end"', False),
        ('\n- [g]: /ok\n  "hello\n      # (proposed)\n  end"', True),
        ('\n[g]:\n  /ok\n "hello\n    # (proposed)\n    end"', True),
        ('\n[g]:\n  https://example.invalid/(proposed) "first\n\nsecond"', False),
        ("\n- [g]:\n  https://example.invalid/(proposed)", True),
        ('\n[g]:\n  https://example.invalid/guide\n\n"(proposed)"', False),
        ("See the guide\n[g]:\n  https://example.invalid/(proposed)", False),
        ("[Guide][g]\n\n[g]:\n  <https://example.invalid/(proposed)>", True),
        ("[(pro**pos**ed)][g]\n\n[g]:\n  https://example.invalid/guide", False),
        ("\n[g]:\n\n  https://example.invalid/(proposed)", False),
        ("\n[g]:\n  https://example.invalid/(proposed) unexpected text", False),
        ("[(pro**pos**ed)][guide]\n\n[guide]: https://example.invalid/", False),
        ("[Open [setup] guide](https://example.invalid/(proposed))", True),
        ('<a title="(proposed)" href="/draft">Upgrade guide</a>', True),
        ("<!-- Draft: Coordinated release -->Final release.", True),
        ("The redrafted setup guide is available.", True),
        ("The separate App Store build is waiting for review.", True),
    ],
)
def test_selected_candidate_notes_require_final_wording(
    tmp_path: Path, wording: str, accepted: bool
) -> None:
    tag = "receiver-v9.0.1"
    write_release_tree(
        tmp_path, ReleaseTree("9.0.1", tag, "coordinated", "9.0.1", "8", "1.0.0")
    )
    directory = tmp_path / ".github/release"
    _ = (directory / "notes-receiver-v9.0.0.md").write_text("Coordinated release draft")
    selected = directory / f"notes-{tag}.md"
    _ = selected.write_text(selected.read_text() + wording + "\n")

    result = run_release_tool("validate", "--repo", str(tmp_path), "--tag", tag)
    if accepted:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode == 1
        assert "provisional" in result.stderr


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
