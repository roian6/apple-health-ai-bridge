"""Pin which CI events can replace running and pending release checks."""

from pathlib import Path
from typing import Final, Protocol

from pydantic import JsonValue, TypeAdapter
from ruamel.yaml import YAML

from health_bridge.mcp.types import JsonObject, required_object

PR: Final = "github.event_name == 'pull_request'"
MAIN_PUSH: Final = "github.event_name == 'push' && github.ref == 'refs/heads/main'"


class YamlLoader(Protocol):
    def load(self, stream: str) -> JsonValue: ...


def _concurrency(filename: str, loader: YamlLoader) -> JsonObject:
    workflow = TypeAdapter(dict[str, JsonValue]).validate_python(
        loader.load(Path(".github/workflows", filename).read_text(encoding="utf-8"))
    )
    return required_object(workflow["concurrency"])


def test_ios_only_supersedes_same_pr_or_initial_main_push_by_ref() -> None:
    # A rerun of an older push must never displace the latest main push.
    replaceable = f"{PR} || ({MAIN_PUSH} && github.run_attempt == '1')"
    # Even with cancellation disabled, a shared group can lose pending tags,
    # dispatches or schedules. Each of these needs its own run ID.
    assert _concurrency("ios.yml", YAML(typ="safe")) == {
        "group": (
            "ios-${{ github.workflow }}-${{ ("
            + replaceable
            + ") && github.ref || github.run_id }}"
        ),
        "cancel-in-progress": "${{ " + replaceable + " }}",
    }


def test_python_preserves_main_by_sha_and_isolates_tag_verification_by_run() -> None:
    assert _concurrency("python.yml", YAML(typ="safe")) == {
        "group": (
            "python-${{ github.workflow }}-${{ "
            f"{PR} && github.ref || {MAIN_PUSH} && github.sha || github.run_id "
            "}}"
        ),
        "cancel-in-progress": "${{ " + PR + " }}",
    }


def test_codeql_preserves_main_by_sha_and_supersedes_prs_by_ref() -> None:
    assert _concurrency("codeql.yml", YAML(typ="safe")) == {
        "group": (
            "${{ github.workflow }}-"
            "${{ github.ref == 'refs/heads/main' && github.sha || github.ref }}"
        ),
        "cancel-in-progress": "${{ github.ref != 'refs/heads/main' }}",
    }
