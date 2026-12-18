from pathlib import Path
from typing import Final, Protocol

import pytest
from pydantic import JsonValue, TypeAdapter
from ruamel.yaml import YAML

from health_bridge.mcp.types import JsonObject, required_list, required_object

FORM_PATHS: Final = {
    "bug_report": Path(".github/ISSUE_TEMPLATE/bug_report.yml"),
    "feature_request": Path(".github/ISSUE_TEMPLATE/feature_request.yml"),
    "setup_feedback": Path(".github/ISSUE_TEMPLATE/setup_feedback.yml"),
}
FORM_LABELS: Final = {
    "bug_report": "bug",
    "feature_request": "enhancement",
    "setup_feedback": "question",
}


class YamlLoader(Protocol):
    def load(self, stream: str) -> JsonValue: ...


def _load_form(loader: YamlLoader, path: Path) -> JsonObject:
    return TypeAdapter(dict[str, JsonValue]).validate_python(
        loader.load(path.read_text(encoding="utf-8"))
    )


def _fields(form: JsonObject) -> dict[str, JsonObject]:
    fields: dict[str, JsonObject] = {}
    for raw_field in required_list(form["body"]):
        field = required_object(raw_field)
        field_id = field.get("id")
        if isinstance(field_id, str):
            assert field_id not in fields
            fields[field_id] = field
    return fields


@pytest.fixture(scope="module")
def forms() -> dict[str, JsonObject]:
    loader = YAML(typ="safe")
    return {name: _load_form(loader, path) for name, path in FORM_PATHS.items()}


def _check_field(field: JsonObject, kind: str, *, required: bool = True) -> None:
    assert field["type"] == kind
    assert required_object(field["validations"])["required"] is required


def test_issue_forms_require_expected_fields(forms: dict[str, JsonObject]) -> None:
    fields = _fields(forms["setup_feedback"])
    _check_field(fields["flow"], "dropdown")
    _check_field(fields["visible-error"], "textarea", required=False)

    fields = _fields(forms["bug_report"])
    _check_field(fields["reproduction"], "textarea")
    _check_field(fields["version"], "input")

    fields = _fields(forms["feature_request"])
    _check_field(fields["privacy-impact"], "textarea")
    _check_field(fields["app-review-impact"], "dropdown")


@pytest.mark.parametrize(
    ("form_name", "confirmation_id"),
    [
        ("bug_report", "privacy"),
        ("feature_request", "safety"),
        ("setup_feedback", "privacy"),
    ],
)
def test_issue_forms_keep_privacy_confirmations_required(
    forms: dict[str, JsonObject],
    form_name: str,
    confirmation_id: str,
) -> None:
    form = forms[form_name]
    assert not FORM_PATHS[form_name].with_suffix(".md").exists()
    assert form["name"]
    assert form["description"]
    assert form["labels"] == [FORM_LABELS[form_name]]
    field = _fields(form)[confirmation_id]
    assert field["type"] == "checkboxes"
    attributes = required_object(field["attributes"])
    options = [
        required_object(option) for option in required_list(attributes["options"])
    ]
    assert options
    assert all(option["required"] is True for option in options)
    confirmations = " ".join(str(option["label"]) for option in options)
    for warning in (
        "real HealthKit",
        "tokens",
        "receiver databases",
        "outbox payloads",
    ):
        assert warning in confirmations
    if form_name != "feature_request":
        assert "private receiver hosts" in confirmations
