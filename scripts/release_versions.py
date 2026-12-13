from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Final, Literal

from pydantic import JsonValue, TypeAdapter, ValidationError

STABLE_VERSION_PATTERN: Final = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"
)
LEGACY_RECEIVER_TAG_VERSIONS: Final = frozenset({"1.0.0", "1.0.1"})


class ReleaseError(ValueError):
    """Expected release-input failure safe to print to CI logs."""


@dataclass(frozen=True, order=True, slots=True)
class SemanticVersion:
    major: int
    minor: int
    patch: int

    def as_tuple(self) -> tuple[int, int, int]:
        return self.major, self.minor, self.patch

    def __str__(self) -> str:
        return f"{self.major}.{self.minor}.{self.patch}"


@dataclass(frozen=True, slots=True)
class ParsedReleaseTag:
    tag: str
    version: SemanticVersion

    @property
    def is_prerelease(self) -> bool:
        return self.version.major == 0


def parse_semantic_version(value: str, *, surface: str) -> SemanticVersion:
    match = STABLE_VERSION_PATTERN.fullmatch(value)
    if match is None:
        message = f"{surface} must be a stable semantic version"
        raise ReleaseError(message)
    major, minor, patch = match.groups()
    return SemanticVersion(int(major), int(minor), int(patch))


def canonical_receiver_tag(version: str) -> str:
    parsed = parse_semantic_version(version, surface="Receiver/CLI version")
    if version in LEGACY_RECEIVER_TAG_VERSIONS:
        return f"v{parsed}"
    return f"receiver-v{parsed}"


def parse_receiver_release_tag(tag: str) -> ParsedReleaseTag:
    if tag.startswith("receiver-v"):
        version_text = tag.removeprefix("receiver-v")
    elif tag.startswith("v"):
        version_text = tag.removeprefix("v")
    else:
        message = "Receiver/CLI release tag is not canonical"
        raise ReleaseError(message)
    try:
        version = parse_semantic_version(
            version_text,
            surface="Receiver/CLI release tag",
        )
    except ReleaseError as exc:
        message = "Receiver/CLI release tag is not canonical"
        raise ReleaseError(message) from exc
    if canonical_receiver_tag(str(version)) != tag:
        message = "Receiver/CLI release tag is not canonical"
        raise ReleaseError(message)
    return ParsedReleaseTag(tag=tag, version=version)


ReleaseScope = Literal["receiver", "ios", "coordinated"]


@dataclass(frozen=True, slots=True)
class ComponentSnapshot:
    release_scope: ReleaseScope
    receiver_version: str
    receiver_tag: str
    ios_version: str
    ios_build: int
    batch_version: str
    batch_schema_id: str

    @property
    def ios_tag(self) -> str:
        return f"ios-v{self.ios_version}-build.{self.ios_build}"


def _required_component_string(
    mapping: dict[str, JsonValue],
    key: str,
    surface: str,
) -> str:
    value = mapping.get(key)
    if not isinstance(value, str):
        message = f"{surface} component values must be strings"
        raise ReleaseError(message)
    return value


def read_component_snapshot(raw: str, *, surface: str) -> ComponentSnapshot:
    try:
        payload = TypeAdapter[JsonValue](JsonValue).validate_json(raw)
    except ValidationError as exc:
        message = f"{surface} is invalid JSON"
        raise ReleaseError(message) from exc
    if not isinstance(payload, dict):
        message = f"{surface} must be an object"
        raise ReleaseError(message)
    if "release_scope" not in payload:
        message = "component version index release_scope must be explicit"
        raise ReleaseError(message)
    expected_keys = {
        "batch_protocol",
        "ios_companion",
        "receiver_cli",
        "release_scope",
        "schema_id",
    }
    batch = payload.get("batch_protocol")
    ios = payload.get("ios_companion")
    receiver = payload.get("receiver_cli")
    scope = payload.get("release_scope")
    if (
        set(payload) != expected_keys
        or payload.get("schema_id") != "health_bridge.component_versions.v1"
        or not isinstance(batch, dict)
        or set(batch) != {"schema_id", "version"}
        or not isinstance(ios, dict)
        or set(ios) != {"build", "marketing_version"}
        or not isinstance(receiver, dict)
        or set(receiver) != {"release_tag", "version"}
    ):
        message = f"{surface} schema is not exact"
        raise ReleaseError(message)
    match scope:
        case "receiver" | "ios" | "coordinated":
            release_scope: ReleaseScope = scope
        case _:
            message = "component version index release_scope must be explicit"
            raise ReleaseError(message)
    batch_schema_id = _required_component_string(batch, "schema_id", surface)
    batch_version = _required_component_string(batch, "version", surface)
    ios_build = _required_component_string(ios, "build", surface)
    ios_version = _required_component_string(ios, "marketing_version", surface)
    receiver_tag = _required_component_string(receiver, "release_tag", surface)
    receiver_version = _required_component_string(receiver, "version", surface)
    _ = parse_semantic_version(
        receiver_version,
        surface=f"{surface} Receiver/CLI version",
    )
    _ = parse_semantic_version(
        ios_version,
        surface=f"{surface} iOS Companion version",
    )
    _ = parse_semantic_version(
        batch_version,
        surface=f"{surface} Batch Protocol version",
    )
    if not re.fullmatch(r"[1-9][0-9]*", ios_build):
        message = f"{surface} iOS build must be a positive integer"
        raise ReleaseError(message)
    expected_tag = canonical_receiver_tag(receiver_version)
    if receiver_tag != expected_tag:
        message = f"{surface} Receiver/CLI tag must be {expected_tag}"
        raise ReleaseError(message)
    return ComponentSnapshot(
        release_scope=release_scope,
        receiver_version=receiver_version,
        receiver_tag=receiver_tag,
        ios_version=ios_version,
        ios_build=int(ios_build),
        batch_version=batch_version,
        batch_schema_id=batch_schema_id,
    )
