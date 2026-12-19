from __future__ import annotations

import importlib.util
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from typing import TYPE_CHECKING, Protocol, cast
from xml.etree import ElementTree as ET

import pytest

from tests.guardrails.mailbox_publication_guard import SwiftLexer, swift_block_end
from tests.guardrails.viewmodel_sources import (
    STEM,
    VMSource,
    declaration_bounds,
    vm_paths,
)

if TYPE_CHECKING:
    from collections.abc import Iterable
    from types import ModuleType


INFO_PLIST = Path("ios/HealthBridgeCompanion/App/Info.plist")
ENTITLEMENTS_PLIST = Path(
    "ios/HealthBridgeCompanion/App/HealthBridgeCompanion.entitlements"
)
PRIVACY_MANIFEST = Path("ios/HealthBridgeCompanion/App/PrivacyInfo.xcprivacy")
XCODE_PROJECT = Path(
    "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
)
HEALTHKIT_CATALOG = Path(
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/HealthKitReadTypeCatalog.swift"
)
IOS_SWIFT_SOURCES = tuple(Path("ios/HealthBridgeCompanion").rglob("*.swift"))
TERMINAL_TRANSITION_HELPER = (
    "internal func performTerminalConnectionTransitionWhileHoldingRequestGate<Result>("
)


class PublicReleaseAuditModule(Protocol):
    LOCAL_DENYLIST_FILES: tuple[Path, ...]
    STRICT_DEFINITION_FILES: set[str]
    PUBLIC_SURFACE_FILES: set[str]

    def scan_markers(self, paths: list[Path]) -> list[str]: ...

    def scan_strict_blockers(self, paths: Iterable[Path]) -> list[str]: ...

    def git_tracked_files(self) -> list[Path]: ...


def _load_public_release_audit() -> ModuleType:
    spec = importlib.util.spec_from_file_location(
        "public_release_audit_test",
        "scripts/public-release-audit.py",
    )
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["public_release_audit_test"] = module
    spec.loader.exec_module(module)
    return module


def _parse_plist_value(element: ET.Element) -> object:
    if element.tag == "true":
        return True
    if element.tag == "false":
        return False
    if element.tag == "string":
        return element.text or ""
    if element.tag == "dict":
        return _parse_plist_dict(element)
    if element.tag == "array":
        return [_parse_plist_value(child) for child in element]
    return element.text or ""


def _parse_plist_dict(dict_element: ET.Element) -> dict[str, object]:
    children = list(dict_element)
    parsed: dict[str, object] = {}
    index = 0
    while index < len(children):
        key_element = children[index]
        value_element = children[index + 1]
        assert key_element.tag == "key"
        parsed[key_element.text or ""] = _parse_plist_value(value_element)
        index += 2
    return parsed


def _info_plist() -> dict[str, object]:
    return _parse_plist(INFO_PLIST)


def _privacy_manifest() -> dict[str, object]:
    return _parse_plist(PRIVACY_MANIFEST)


def _parse_plist(path: Path) -> dict[str, object]:
    root = ET.parse(path).getroot()  # noqa: S314 - trusted repo-local plist fixture
    dict_element = root.find("dict")
    assert dict_element is not None
    return _parse_plist_dict(dict_element)


def _string_key_dict(value: object) -> dict[str, object]:
    assert isinstance(value, dict)
    raw = cast("dict[object, object]", value)
    parsed: dict[str, object] = {}
    for key, item in raw.items():
        assert isinstance(key, str)
        parsed[key] = item
    return parsed


def _activity_basics_literal(policy: str) -> str:
    match = re.search(
        r"activityBasicsTypeCodes:\s*\[String\]\s*=\s*\[(.*?)\]",
        policy,
        flags=re.DOTALL,
    )
    assert match is not None
    return match.group(1)


def test_public_release_guardrails_do_not_embed_private_literal_shapes() -> None:
    guardrail_paths = (
        Path("scripts/public-release-audit.py"),
        Path("tests/guardrails/test_ios_app_privacy.py"),
    )
    guardrail_text = "\n".join(path.read_text() for path in guardrail_paths)
    forbidden_patterns = (
        re.compile(r"\b100\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"),
        re.compile(r"\b[0-9A-F]{8}-[0-9A-F]{16}\b"),
        re.compile(r"\b\d{1,3},\d{3}\b"),
    )
    offenders = [
        pattern.pattern
        for pattern in forbidden_patterns
        if pattern.search(guardrail_text)
    ]
    assert offenders == []


def test_release_criteria_requires_pinned_all_history_gitleaks_gate() -> None:
    criteria = Path(".github/release/criteria.md").read_text()
    assert "gitleaks" in criteria.lower()
    assert "--all" in criteria
    assert "both `checks` and `build-and-test`" in criteria.lower()


def test_public_release_audit_supports_gitignored_local_denylist() -> None:
    audit_text = Path("scripts/public-release-audit.py").read_text()
    assert ".public-release-denylist.local" in audit_text


def test_public_release_audit_redacts_local_denylist_hits_in_all_tracked_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Given
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    # Production scans Git-relative names, not the path to a caller's checkout.
    monkeypatch.chdir(tmp_path)
    private_literal = "PRIVATE_VALUE_FOR_LOCAL_DENYLIST_TEST"
    denylist = Path("denylist.local")
    _ = denylist.write_text(f"{private_literal}\n")
    public_doc = Path("README.md")
    _ = public_doc.write_text(f"normal text {private_literal}\n")
    definition_file = Path("scripts/public-release-audit.py")
    definition_file.parent.mkdir()
    _ = definition_file.write_text(f"guardrail text {private_literal}\n")
    audit.LOCAL_DENYLIST_FILES = (denylist,)
    audit.STRICT_DEFINITION_FILES = {definition_file.as_posix()}
    audit.PUBLIC_SURFACE_FILES = {public_doc.as_posix()}

    # When
    blockers = audit.scan_strict_blockers([public_doc, definition_file])
    blocker_text = "\n".join(blockers)

    # Then
    assert len(blockers) == 2
    assert public_doc.as_posix() in blocker_text
    assert definition_file.as_posix() in blocker_text
    assert "local-denylist" in blocker_text
    assert "[REDACTED local denylist match]" in blocker_text
    assert private_literal not in blocker_text


def test_public_release_audit_scans_definition_files_for_global_credentials(
    tmp_path: Path,
) -> None:
    # Given
    definition_file = tmp_path / "scripts" / "public-release-audit.py"
    definition_file.parent.mkdir()
    credential = "hb_" + ("Z" * 40)
    _ = definition_file.write_text(f"accidental tracked value: {credential}\n")
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )
    audit.STRICT_DEFINITION_FILES = {definition_file.as_posix()}

    # When
    blockers = audit.scan_strict_blockers([definition_file])
    blocker_text = "\n".join(blockers)

    # Then
    assert "literal-device-credential" in blocker_text
    assert credential not in blocker_text


def test_public_release_audit_blocks_bare_account_bundle_literals(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )
    monkeypatch.chdir(tmp_path)
    bundle = ".".join(("dev", "private-owner", "bridge"))  # noqa: FLY002
    fixture = Path("provenance.txt")
    _ = fixture.write_text(f"source bundle: {bundle}\n")
    canonical = Path("canonical.txt")
    _ = canonical.write_text("dev.healthbridge.companion\n")
    suffixed = Path("suffixed.txt")
    _ = suffixed.write_text("dev.healthbridge.companion" + ".private\n")

    blockers = audit.scan_strict_blockers([fixture])
    canonical_blockers = audit.scan_strict_blockers([canonical])
    suffixed_blockers = audit.scan_strict_blockers([suffixed])
    blocker_text = "\n".join(blockers)

    assert "non-neutral-bundle-literal" in blocker_text
    assert bundle not in blocker_text
    assert canonical_blockers == []
    assert any("non-neutral-bundle-literal" in item for item in suffixed_blockers)


def test_public_release_audit_limits_cgnat_detection_to_rfc6598(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )
    monkeypatch.chdir(tmp_path)
    outside = Path("public.txt")
    _ = outside.write_text(
        ".".join(("100", "63", "255", "255"))  # noqa: FLY002
        + "\n"
        + ".".join(("100", "128", "0", "1"))  # noqa: FLY002
        + "\n"
    )
    inside = Path("private.txt")
    _ = inside.write_text(
        ".".join(("100", "64", "0", "1"))  # noqa: FLY002
        + "\n"
        + ".".join(("100", "127", "255", "254"))  # noqa: FLY002
        + "\n"
    )
    definition_outside = Path("scripts/public-release-audit.py")
    definition_outside.parent.mkdir()
    _ = definition_outside.write_text(outside.read_text())
    definition_inside = Path("tests/guardrails/audit-definition.py")
    definition_inside.parent.mkdir(parents=True)
    _ = definition_inside.write_text(inside.read_text())
    audit.STRICT_DEFINITION_FILES = {
        definition_outside.as_posix(),
        definition_inside.as_posix(),
    }

    assert audit.scan_strict_blockers([outside, definition_outside]) == []
    blockers = audit.scan_strict_blockers([inside, definition_inside])
    assert sum("private-receiver-address" in item for item in blockers) == 4


def test_public_release_audit_blocks_account_linked_identifiers_including_definitions(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )
    private_ip = ".".join(("192", "168", "7", "9"))  # noqa: FLY002
    user_path = (
        "/" + "/".join(("Users", "release-owner", "project")) + "/"  # noqa: FLY002
    )
    email = "@".join(("release-owner", "account.invalid"))  # noqa: FLY002
    team = "".join(("A1B2", "C3D4E5"))  # noqa: FLY002
    bundle = ".".join(("dev", "release-owner", "bridge"))  # noqa: FLY002
    definition_file = tmp_path / "scripts" / "public-release-audit.py"
    definition_file.parent.mkdir()
    _ = definition_file.write_text(
        "\n".join(
            (
                private_ip,
                user_path,
                email,
                f"DEVELOPMENT_TEAM = {team};",
                f"PRODUCT_BUNDLE_IDENTIFIER = {bundle};",
            )
        )
    )
    audit.STRICT_DEFINITION_FILES = {definition_file.as_posix()}

    blockers = audit.scan_strict_blockers([definition_file])
    blocker_text = "\n".join(blockers)

    assert "private-rfc1918-address" in blocker_text
    assert "private-user-home-path" in blocker_text
    assert "account-linked-email" in blocker_text
    assert "non-neutral-team-context" in blocker_text
    assert "non-neutral-bundle-literal" in blocker_text
    assert private_ip not in blocker_text
    assert user_path not in blocker_text
    assert email not in blocker_text


def test_public_release_audit_blocks_signing_contexts_and_pairing_credentials(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )
    team = "".join(("A1B2", "C3D4E5"))  # noqa: FLY002
    invitation_code = "-".join(("QWERT", "YUPAS", "DFGHK"))  # noqa: FLY002
    invitation_secret = "hbi_" + ("R" * 43)
    prefixed_live_secret = "hbi_synthetic_secret" + ("R" * 32)
    device_secret = "hb_" + ("S" * 43)
    prefixed_device_secret = "hb_test_secret" + ("S" * 32)
    content = "\n".join(
        (
            f"TEAM_ID={team}",
            f'"team_id": "{team}"',
            f'sourceTeamIdentifier: "{team}"',
            f"Apple Team ID: {team}",
            "<key>com.apple.developer.team-identifier</key>",
            f"<string> {team} </string>",
            f"invitation_code: {invitation_code}",
            f"invitation_secret: {invitation_secret}",
            f"prefixed_invitation_secret: {prefixed_live_secret}",
            f"device_secret: {device_secret}",
            f"prefixed_device_secret: {prefixed_device_secret}",
        )
    )
    ordinary = tmp_path / "private.env"
    _ = ordinary.write_text(content)
    definition = tmp_path / "scripts" / "public-release-audit.py"
    definition.parent.mkdir()
    _ = definition.write_text(content)
    audit.STRICT_DEFINITION_FILES = {definition.as_posix()}

    blockers = audit.scan_strict_blockers((ordinary, definition))
    blocker_text = "\n".join(blockers)

    assert "non-neutral-team-context" in blocker_text
    assert sum("non-neutral-team-context" in item for item in blockers) == 6
    assert "literal-pairing-code" in blocker_text
    assert "literal-invitation-secret" in blocker_text
    assert sum("literal-invitation-secret" in item for item in blockers) == 4
    assert sum("literal-device-credential" in item for item in blockers) == 4
    assert team not in blocker_text
    assert invitation_code not in blocker_text
    assert invitation_secret not in blocker_text
    assert prefixed_live_secret not in blocker_text
    assert device_secret not in blocker_text
    assert prefixed_device_secret not in blocker_text


def test_public_release_audit_reads_utf16_team_plists_without_false_positive(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    team = "".join(("A1B2", "C3D4E5"))  # noqa: FLY002
    signing_plist = tmp_path / "signing.plist"
    signing_xml = plistlib.dumps(
        {"com.apple.developer.team-identifier": team},
        fmt=plistlib.FMT_XML,
    ).decode("utf-8")
    _ = signing_plist.write_bytes(
        signing_xml.replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16")
    )
    unrelated_plist = tmp_path / "unrelated.plist"
    _ = unrelated_plist.write_bytes(
        plistlib.dumps({"BuildNumber": "ABCDEFGHIJ"}, fmt=plistlib.FMT_XML)
    )

    blockers = audit.scan_strict_blockers((signing_plist, unrelated_plist))

    assert sum("non-neutral-team-plist" in item for item in blockers) == 1
    assert all(str(unrelated_plist) not in item for item in blockers)
    assert team not in "\n".join(blockers)


def test_public_release_audit_allows_only_exact_complete_fixture_tokens(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    allowed = "hbi_synthetic_first_mapping_rollback_secret"
    exact = tmp_path / "exact.txt"
    _ = exact.write_text(allowed)
    bypasses = tmp_path / "bypasses.txt"
    _ = bypasses.write_text(
        "\n".join(
            (
                "hb_test" + ("A" * 40),
                "HB_" + ("N" * 43),
                allowed.upper(),
                allowed[:-1] + allowed[-1].upper(),
                allowed + "A",
                allowed + "_suffix",
                allowed + "-suffix",
            )
        )
    )

    assert not any(
        "literal-invitation-secret" in item
        for item in audit.scan_strict_blockers([exact])
    )
    blockers = audit.scan_strict_blockers([bypasses])
    assert sum("literal-invitation-secret" in item for item in blockers) == 5
    assert sum("literal-device-credential" in item for item in blockers) == 2

    allowed_lowercase_code = tmp_path / "allowed-lowercase-code.txt"
    _ = allowed_lowercase_code.write_text("abcde-fghjk-mnpqr")
    unknown_lowercase_code = tmp_path / "unknown-lowercase-code.txt"
    _ = unknown_lowercase_code.write_text(
        "".join(("zzzzz", "-yyyyy", "-xxxxx"))  # noqa: FLY002
    )
    assert not any(
        "literal-pairing-code" in item
        for item in audit.scan_strict_blockers([allowed_lowercase_code])
    )
    assert (
        sum(
            "literal-pairing-code" in item
            for item in audit.scan_strict_blockers([unknown_lowercase_code])
        )
        == 1
    )


def test_public_release_audit_blocks_team_id_context_matrix_and_utf16(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    team = "".join(("a1b2", "c3d4e5"))  # noqa: FLY002
    contexts = tmp_path / "contexts.txt"
    _ = contexts.write_text(
        "\n".join(
            (
                f"Apple Developer Team ID is {team}",
                f'developmentTeam: "{team}"',
                f'"teamIdentifier":\n"{team}"',
                f"DEVELOPMENT_TEAM[sdk=iphoneos*] = {team}",
            )
        )
    )
    little = tmp_path / "little.txt"
    _ = little.write_bytes(f"team_id={team}".encode("utf-16-le"))
    big = tmp_path / "big.txt"
    _ = big.write_bytes(f"team-id: {team}".encode("utf-16-be"))

    blockers = audit.scan_strict_blockers([contexts, little, big])
    assert sum("non-neutral-team-context" in item for item in blockers) == 6
    assert team not in "\n".join(blockers)


def test_public_release_audit_parses_binary_plists_and_fails_closed(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    team = "".join(("A1B2", "C3D4E5"))  # noqa: FLY002
    invitation_secret = "hbi_" + ("V" * 43)
    private_address = ".".join(("192", "168", "42", "9"))  # noqa: FLY002
    account_email = "@".join(("release-owner", "account.invalid"))  # noqa: FLY002
    denylisted = "PRIVATE_BINARY_PLIST_SENTINEL"
    denylist_path = tmp_path / ".public-release-denylist.local"
    _ = denylist_path.write_text(denylisted)
    audit.LOCAL_DENYLIST_FILES = (denylist_path,)
    signing = tmp_path / "signing.plist"
    _ = signing.write_bytes(
        plistlib.dumps(
            {
                "TeamIdentifier": team,
                "application-identifier": f"{team}.com.example.Companion",
                "ApplicationIdentifierPrefix": [f"{team}."],
                "keychain-access-groups": [f"{team}.com.example.shared"],
                "invitation": invitation_secret,
                "receiver": private_address,
                "owner": account_email,
                "private-note": denylisted,
            },
            fmt=plistlib.FMT_BINARY,
        )
    )
    unrelated = tmp_path / "unrelated.plist"
    _ = unrelated.write_bytes(
        plistlib.dumps({"BuildNumber": team}, fmt=plistlib.FMT_BINARY)
    )
    malformed = tmp_path / "malformed.plist"
    _ = malformed.write_bytes(b"bplist00-not-valid")
    unsupported = tmp_path / "unsupported.txt"
    _ = unsupported.write_bytes(b"\x80\x81\x82")

    blockers = audit.scan_strict_blockers([signing, unrelated, malformed, unsupported])
    assert sum("non-neutral-team-plist" in item for item in blockers) == 1
    assert sum("non-neutral-application-identifier" in item for item in blockers) == 1
    assert sum("non-neutral-team-prefix-plist" in item for item in blockers) == 1
    assert sum("literal-invitation-secret" in item for item in blockers) == 1
    assert sum("private-rfc1918-address" in item for item in blockers) == 1
    assert sum("account-linked-email" in item for item in blockers) == 1
    assert sum("local-denylist:" in item for item in blockers) == 1
    assert sum("unparseable-plist" in item for item in blockers) == 1
    assert sum("unsupported-tracked-text-encoding" in item for item in blockers) == 1
    assert all(str(unrelated) not in item for item in blockers)


def test_public_release_audit_scans_and_redacts_tracked_filenames(
    tmp_path: Path,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    credential = "hb_" + ("N" * 43)
    tracked = tmp_path / f"backup-{credential}.txt"
    _ = tracked.write_text("")
    uppercase_credential = "HB_" + ("P" * 43)
    uppercase_tracked = tmp_path / f"backup-{uppercase_credential}.txt"
    _ = uppercase_tracked.write_text("")

    blockers = audit.scan_strict_blockers([tracked, uppercase_tracked])
    blocker_text = "\n".join(blockers)

    assert sum("filename-literal-device-credential" in item for item in blockers) == 2
    assert credential not in blocker_text
    assert tracked.name not in blocker_text
    assert uppercase_credential not in blocker_text
    assert uppercase_tracked.name not in blocker_text
    assert "[REDACTED tracked path]" in blocker_text


def test_public_release_audit_handles_newline_in_tracked_filename(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    _ = subprocess.run(["git", "init", "-q"], cwd=tmp_path, check=True)
    tracked = tmp_path / "odd\nname.txt"
    _ = tracked.write_text("hb_" + ("Z" * 43))
    _ = subprocess.run(["git", "add", "--", tracked.name], cwd=tmp_path, check=True)
    monkeypatch.chdir(tmp_path)

    tracked_files = audit.git_tracked_files()
    blockers = audit.scan_strict_blockers(tracked_files)

    assert tracked_files == [Path(tracked.name)]
    assert any("literal-device-credential" in item for item in blockers)
    blocker_text = "\n".join(blockers)
    assert tracked.name not in blocker_text
    assert "odd\\nname.txt" in blocker_text


def test_public_release_audit_does_not_echo_marker_or_strict_context_values(
    tmp_path: Path,
) -> None:
    # Given
    secret_like_context = "PRIVATE_CONTEXT_VALUE_FOR_AUDIT_OUTPUT"
    private_address = ".".join(("100", "70", "1", "2"))  # noqa: FLY002
    marker_doc = tmp_path / "marker.md"
    _ = marker_doc.write_text(f"bearer_token {secret_like_context}\n")
    strict_doc = tmp_path / "strict.md"
    _ = strict_doc.write_text(
        f"private receiver {private_address} {secret_like_context}\n",
    )
    audit = cast(
        "PublicReleaseAuditModule",
        cast("object", _load_public_release_audit()),
    )

    # When
    marker_hits = audit.scan_markers([marker_doc])
    blockers = audit.scan_strict_blockers([strict_doc])
    output_text = "\n".join((*marker_hits, *blockers))

    # Then
    assert marker_hits != []
    assert blockers != []
    assert "[REDACTED" in output_text
    assert secret_like_context not in output_text
    assert private_address not in output_text


def test_public_release_audit_rejects_non_neutral_xcode_signing_identity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Given
    audit = cast(
        "PublicReleaseAuditModule", cast("object", _load_public_release_audit())
    )
    monkeypatch.chdir(tmp_path)
    neutral_project = Path("neutral.pbxproj")
    _ = neutral_project.write_text(
        "{}\n{}\n{}\n{}\n".format(
            'DEVELOPMENT_TEAM = "";',
            "DEVELOPMENT_TEAM = <your-apple-developer-team-id>;",
            "PRODUCT_BUNDLE_IDENTIFIER = com.example.HealthBridgeCompanion;",
            'build_settings=("PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID")',
        ),
    )
    private_project = Path("private.pbxproj")
    team_value = "A" * 10
    bundle_value = ".".join(("dev", "owner", "HealthBridgeCompanion"))  # noqa: FLY002
    private_lines = [
        f"DEVELOPMENT_TEAM = {team_value};",
        f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_value};",
    ]
    _ = private_project.write_text("\n".join(private_lines) + "\n")
    # When
    neutral_blockers = audit.scan_strict_blockers([neutral_project])
    private_blockers = audit.scan_strict_blockers([private_project])
    blocker_text = "\n".join(private_blockers)

    # Then
    assert neutral_blockers == []
    assert len(private_blockers) == 4
    assert "non-neutral-development-team" in blocker_text
    assert "non-neutral-bundle-identifier" in blocker_text
    assert "non-neutral-bundle-literal" in blocker_text
    assert team_value not in blocker_text
    assert bundle_value not in blocker_text


def test_ios_companion_does_not_allow_global_arbitrary_network_loads() -> None:
    # Given / When
    ats = _string_key_dict(_info_plist().get("NSAppTransportSecurity", {}))

    # Then
    assert ats.get("NSAllowsArbitraryLoads") is not True
    assert ats.get("NSAllowsLocalNetworking") is True


def test_ios_companion_declares_only_exempt_system_encryption() -> None:
    # Given / When
    plist = _info_plist()

    # Then
    assert plist.get("ITSAppUsesNonExemptEncryption") is False


def test_ios_health_usage_copy_describes_selected_read_only_sync() -> None:
    # Given / When
    plist = _info_plist()
    health_share_copy = str(plist.get("NSHealthShareUsageDescription", "")).lower()
    health_update_copy = str(plist.get("NSHealthUpdateUsageDescription", "")).lower()

    # Then
    assert "selected" in health_share_copy
    assert "read" in health_share_copy
    assert "local" in health_share_copy or "your receiver" in health_share_copy
    assert "NSHealthUpdateUsageDescription" in plist
    assert "does not write" in health_update_copy
    assert "only reads" in health_update_copy


def test_ios_companion_exposes_public_privacy_and_support_links() -> None:
    # Given / When
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()

    # Then
    assert 'Link("Privacy Policy"' in content_view
    assert 'Link("Support"' in content_view
    assert "https://healthbridge.chanhyo.dev/privacy/" in content_view
    assert "https://healthbridge.chanhyo.dev/support/" in content_view


def test_ios_healthkit_access_stays_read_only() -> None:
    # Given / When
    healthkit_catalog = HEALTHKIT_CATALOG.read_text()
    all_swift = "\n".join(path.read_text() for path in IOS_SWIFT_SOURCES)

    # Then
    assert (
        "requestAuthorization(toShare: Set<HKSampleType>(), read: readTypes)"
        in healthkit_catalog
    )
    assert "healthStore.save" not in all_swift
    assert "HKHealthStore().save" not in all_swift
    assert "saveObject" not in all_swift
    assert "deleteObject" not in all_swift


def _assert_view_model_access(source: str) -> None:
    code = SwiftLexer(source).views().structure
    assert not re.search(r"\b(public|open|package)\b", code), "unexpected API exposure"
    assert set(re.findall(r"private\(set\) var (\w+)", code)) == {
        "automaticSyncOwnerIsActive",
        "activityLogMessages",
        "mailboxKeyDiagnosticState",
        "backgroundSyncRequestedEnabled",
        "terminalTransitionRequestIsActive",
        "automaticReadWasLocked",
    }
    for declaration in (
        "private lazy var terminalTransitionRequestCoordinator",
        "private let terminalTransitionRequestCoordinator",
        "private enum ManualSyncLane",
        "private unowned let viewModel",
        "private var committedMailboxBindingID",
        "private func sleepStorageMayNeedRecovery()",
        "internal static func sleepStorageMayNeedRecovery(",
        "internal let generation:",
        "@MainActor\n    internal final class ManualSyncProcessor",
    ):
        assert declaration in code


def test_view_model_keeps_module_and_private_access() -> None:
    source = VMSource().read_text()
    _assert_view_model_access(source)
    exposed = source.replace("internal let generation:", "public let generation:", 1)
    with pytest.raises(AssertionError, match="unexpected API exposure"):
        _assert_view_model_access(exposed)


_CROSS_FILE_SETTERS = (
    "receiverSettingsSaved",
    "hasPendingSleepTransition",
    "hasPendingOutboxDeletion",
    "hasPendingPrivateStorageRecovery",
    "hasTransientPrivateStorageFailure",
    "setupLinkReplacementFailure",
    "hasPendingPairing",
    "pairingFailurePresentation",
    "nutritionNotice",
    "automaticSyncLaneDiagnosticLine",
)


def _unqualified_type_name(spelling: str) -> str:
    return spelling.strip(" ()\t\r\n").rpartition(".")[2].strip()


def _view_model_type_names(sources: Iterable[str]) -> set[str]:
    # Simple aliases can be forward declared or chained across App files.
    alias = re.compile(
        r"\btypealias\s+(\w+)\s*=\s*\(*\s*((?:\w+\s*\.\s*)*\w+)[ \t)]*(?=[;}]|$)",
        re.MULTILINE,
    )
    links = {
        (match[1], _unqualified_type_name(match[2]))
        for source in sources
        if "typealias" in source
        for match in alias.finditer(
            SwiftLexer(source).views().structure.replace("`", "")
        )
    }
    names = {STEM}
    while additions := {name for name, target in links if target in names} - names:
        names.update(additions)
    return names


def _is_view_model_extension(header: str, names: set[str]) -> bool:
    normalized = " ".join(header.replace("`", "").split())
    subject, _, constraints = normalized.partition(" where ")
    if _unqualified_type_name(subject.partition(":")[0]) in names:
        return True
    for requirement in constraints.split(","):
        left, _, right = requirement.replace("==", ":").partition(":")
        if left.strip() == "Self" and any(
            _unqualified_type_name(part) in names for part in right.split("&")
        ):
            return True
        if right.strip() == "Self" and _unqualified_type_name(left) in names:
            return True
    return False


def _assert_read_only_consumer(
    source: str, path: Path, *, type_names: set[str] | None = None
) -> None:
    views = SwiftLexer(source).views()
    consumer = views.executable
    names = rf"(?:{'|'.join(_CROSS_FILE_SETTERS)})\b"
    write = re.compile(rf"\.\s*{names}\s*(?:[-+*/%&|^]?=(?!=))")
    binding = re.compile(rf"(?:[&$\\]\s*[\w?.]*\s*\.\s*|\.\s*\$){names}")
    assert not write.search(consumer), path
    assert not binding.search(consumer), path
    if type_names is None:
        type_names = _view_model_type_names([source])
    extensions = [
        range(match.end(), swift_block_end(views.structure, match.end() - 1))
        for match in re.finditer(r"\bextension\s+([^{}]+)\{", views.structure)
        if _is_view_model_extension(match[1], type_names)
    ]
    # A mutating value-type method also writes through the setter. Permit only
    # reviewed reads in conditions, ternaries, optional bindings and Text.
    for use in re.finditer(rf"\b{names}", consumer):
        prefix = consumer[: use.start()]
        if not re.search(r"\.\s*`?\Z", prefix) and not any(
            use.start() in body for body in extensions
        ):
            continue
        tail = consumer[use.end() :].lstrip()
        if use[0] == "nutritionNotice":
            tail = re.sub(r"^\.\s*isEmpty\b\s*", "", tail)
        if re.match(r"\{|\|\||\?\s", tail):
            continue
        if tail.startswith(","):
            # A tuple assignment can also put a comma after the property.
            assert re.search(r"(?:\bif\s+!?|,\s*!)viewModel\s*\.\s*$", prefix), path
            continue
        assert tail.startswith(")"), (path, use[0])
        assert re.search(r"\bText\s*\(\s*viewModel\s*\.\s*$", prefix), (path, use[0])


def test_cross_file_setters_are_not_used_by_other_app_sources() -> None:
    paths = vm_paths()
    base = paths[""]
    code = SwiftLexer(base.read_text()).views().structure
    for name in _CROSS_FILE_SETTERS:
        assert f"internal var {name}" in code
    sources = {path: path.read_text() for path in base.parent.rglob("*.swift")}
    type_names = _view_model_type_names(sources.values())
    for path in sources.keys() - paths.values():
        _assert_read_only_consumer(sources[path], path, type_names=type_names)


@pytest.mark.parametrize(
    "mutation",
    [
        "viewModel.receiverSettingsSaved.toggle()",
        "viewModel.hasPendingOutboxDeletion.toggle()",
        'viewModel.nutritionNotice.append("x")',
        "viewModel.nutritionNotice /* comment */\n.removeAll()",
        "(viewModel.receiverSettingsSaved).toggle()",
        "(viewModel.receiverSettingsSaved, local) = (false, true)",
        "viewModel.receiverSettingsSaved = false",
        "edit(&viewModel.nutritionNotice)",
        "Toggle(label, isOn: $viewModel.hasPendingPairing)",
    ],
)
def test_cross_file_setter_guard_rejects_mutations(mutation: str) -> None:
    with pytest.raises(AssertionError, match="ContentView"):
        _assert_read_only_consumer(mutation, Path("ContentView.swift"))


@pytest.mark.parametrize(
    "source",
    [
        """
        if let pairingFailurePresentation = viewModel.pairingFailurePresentation {
            InlineNotice(message: pairingFailurePresentation.message)
        }
        """,
        """
        extension HealthBridgeCompanionViewModel {
            func check() { if hasPendingPairing { return } }
        }
        func render() {
            let nutritionNotice = "Ready"
            Text(nutritionNotice)
        }
        """,
    ],
    ids=["renamed-optional-binding", "local-outside-extension"],
)
def test_cross_file_setter_guard_accepts_unrelated_locals(source: str) -> None:
    _assert_read_only_consumer(source, Path("ContentView.swift"))


@pytest.mark.parametrize(
    "mutation",
    [
        "receiverSettingsSaved = false",
        "hasPendingPairing.toggle()",
        'nutritionNotice.append("x")',
    ],
)
def test_cross_file_setter_guard_rejects_implicit_self_mutations(mutation: str) -> None:
    source = f"""
    extension HealthBridgeCompanionViewModel {{
        func update() {{ {mutation} }}
    }}
    """
    with pytest.raises(AssertionError, match="ContentView"):
        _assert_read_only_consumer(source, Path("ContentView.swift"))


@pytest.mark.parametrize(
    "header",
    [
        "typealias CompanionVM = HealthBridgeCompanionViewModel\nextension CompanionVM",
        """
        typealias ScreenModel = CompanionVM
        typealias CompanionVM = HealthBridgeCompanion.HealthBridgeCompanionViewModel
        extension ScreenModel: ObservableObject
        """,
        "extension ObservableObject where Self == HealthBridgeCompanionViewModel",
        "extension Foo where Self: HealthBridgeCompanionViewModel",
        """
        typealias VM = HealthBridgeCompanionViewModel
        extension Foo
        where Element == String,
              Self /* subject */ : VM & ObservableObject
        """,
        """
        extension Foo where Self // same type
            == HealthBridgeCompanion /* module */ . `HealthBridgeCompanionViewModel`
        """,
        "extension Foo where HealthBridgeCompanionViewModel == Self",
        "extension HealthBridgeCompanion.\n /* name */ HealthBridgeCompanionViewModel",
    ],
    ids=[
        "alias",
        "alias-chain",
        "same-type",
        "superclass",
        "alias-composition",
        "qualified-constraint",
        "reversed-equality",
        "qualified-extension",
    ],
)
def test_setter_guard_checks_view_model_extension_headers(header: str) -> None:
    source = f"{header} {{ func update() {{ hasPendingPairing.toggle() }} }}"
    with pytest.raises(AssertionError, match="ContentView"):
        _assert_read_only_consumer(source, Path("ContentView.swift"))


def test_setter_guard_resolves_aliases_across_app_files() -> None:
    names = _view_model_type_names(
        [
            "typealias ScreenModel = CompanionVM",
            "typealias CompanionVM =\n HealthBridgeCompanionViewModel",
        ]
    )
    source = """
    extension Foo where Self == ScreenModel {
        func update() { receiverSettingsSaved = false }
    }
    """
    with pytest.raises(AssertionError, match="ContentView"):
        _assert_read_only_consumer(source, Path("ContentView.swift"), type_names=names)


def test_setter_guard_ignores_unrelated_extension_constraints() -> None:
    source = """
    // typealias Screen = HealthBridgeCompanionViewModel
    extension Screen where Self.Model == HealthBridgeCompanionViewModel {
        func render() {
            let nutritionNotice = "Ready"
            Text(nutritionNotice)
        }
    }
    """
    _assert_read_only_consumer(source, Path("ContentView.swift"))


@pytest.mark.parametrize("owner", vm_paths())
def test_view_model_family_bans_reach_each_file(tmp_path: Path, owner: str) -> None:
    paths = vm_paths()
    for suffix, path in paths.items():
        source = path.read_text()
        if suffix == owner:
            assert source.endswith("}\n")
            source = source[:-2] + "    // trimmedToken.prefix\n}\n"
        _ = (tmp_path / path.name).write_text(source)
    mutant = VMSource(tmp_path / paths[""].name)
    with pytest.raises(AssertionError, match=r"trimmedToken\.prefix"):
        _assert_no_token_prefixes(mutant.read_text())


def test_ios_companion_diagnostics_do_not_render_token_prefixes() -> None:
    _assert_no_token_prefixes(VMSource().read_text())
    for path in vm_paths().values():
        _assert_no_token_prefixes(path.read_text())


def _assert_no_token_prefixes(view_model: str) -> None:
    assert "trimmedToken.prefix" not in view_model
    assert "String(trimmedToken" not in view_model
    assert "bundle.tokenPrefix" not in view_model
    assert "token \\" not in view_model
    assert "receiverDiagnosticsSummary" not in view_model


def test_ios_authorization_uses_explicit_runtime_scope() -> None:
    # Given / When
    policy = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/GenericQuantityCoveragePolicy.swift",
    ).read_text()
    view_model = VMSource().read_text()
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()

    # Then
    assert "activityBasicsTypeCodes" in policy
    for type_code in [
        "basal_energy",
        "distance_walking_running",
        "energy",
        "flights_climbed",
    ]:
        assert f'"{type_code}"' in policy
    for high_sensitivity in ["oxygen_saturation", "body_mass", "vo2_max"]:
        assert f'"{high_sensitivity}"' not in _activity_basics_literal(policy)
    assert "defaultAdditionalTypeCodes" not in view_model
    assert "HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes" in view_model
    assert (
        "GenericQuantityOptInPolicy.activityBasicsTypeCodes.sorted()" not in view_model
    )
    assert "requestStatusForReadAuthorization" not in view_model
    assert all(
        invariant in view_model
        for invariant in (
            "let requestedTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(",
            "forTypeCodes: enabledHealthPermissionTypeCodes",
            "recordCompletedRequest(",
        )
    )
    assert "internal var enabledBroadQuantityTypeCodes" in view_model
    assert "requestReadAuthorization(typeCodes: requestedTypeCodes)" in view_model
    assert "saveSelectedTypeCodes(optionalTypeCodes)" not in view_model
    quantity_sync_call = "typeCodes: supportedForegroundQuantityTypeCodes"
    assert quantity_sync_call in view_model
    assert "GenericQuantityOptInPresentation.optionRows" not in view_model
    assert "setOptionalQuantitySelected" not in view_model
    assert 'Toggle("Include all supported health data"' not in content_view
    assert "ForEach(viewModel.optionalQuantityRows)" not in content_view
    assert "setOptionalQuantitySelected" not in content_view
    assert "optionalQuantitySelectionStore" not in view_model
    assert "Apple Health permission request completed" in view_model
    assert 'statusMessage = "Apple Health permission failed."' in view_model
    assert "Health > profile picture > Privacy > Apps > Health Bridge" in view_model
    assert "Allow Health Access" in content_view
    assert "Opens Apple Health permission sheet" in content_view
    assert "Apple Health only asks for permissions the first time" not in content_view
    assert (
        "Additional health data stays off unless you choose it here."
        not in content_view
    )
    assert "healthPermissionNotice" in view_model
    assert "InlineNotice" in content_view
    assert "Review Permissions" in content_view
    assert "if !viewModel.healthPermissionsRequested" in content_view
    assert "openAppSettingsForHealthPermissions" not in view_model
    assert "UIApplication.openSettingsURLString" not in view_model
    assert "viewModel.healthPermissionScopeSummary" in content_view
    assert r"permission request completed for \(requestedTypeCodes.count)" in view_model
    _assert_runtime_scope_expansion(view_model, policy)


def _assert_runtime_scope_expansion(view_model: str, policy: str) -> None:
    background_sync = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/BackgroundSync.swift",
    ).read_text()
    ux_state = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/CompanionUXState.swift",
    ).read_text()
    healthkit_read_types = Path("docs/supported-health-data.md").read_text()
    review_notes = Path(".github/release/app-review-notes-template.md").read_text()

    assert "QuantityObservationStore" in background_sync
    assert "supportedAutomaticQuantityTypeCodes" in background_sync
    assert "unifiedFullCoverageMigrationPlan" not in policy
    assert "LegacyGenericQuantitySelectionStore" not in policy
    assert "invalidateIfRuntimeCoverageChanged" in ux_state
    assert "completedRuntimeTypeCodes" in ux_state
    invalidation = ux_state.split("public func invalidateIfRuntimeCoverageChanged", 1)[
        1
    ].split("public func recordCompletedRequest", 1)[0]
    assert (
        "userDefaults.removeObject(forKey: Key.completedRuntimeTypeCodes)"
        in invalidation
    )
    completion = ux_state.split("public func recordCompletedRequest", 1)[1].split(
        "private static func normalizedTypeCodes", 1
    )[0]
    assert "forKey: Key.completedRuntimeTypeCodes" in completion
    assert "Key.wasRequested" not in ux_state
    assert "invalidateIfRuntimeCoverageChanged" in view_model
    assert "recordCompletedRequest" in view_model
    assert "HealthKitReadTypeCatalog.availableTypeCodes" in view_model
    assert (
        "HealthBridgeBackgroundSync.supportedAutomaticQuantityTypeCodes" in view_model
    )
    unified_type_set = "HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes"
    assert view_model.count(unified_type_set) >= 2
    assert view_model.count("forTypeCodes: enabledBroadQuantityTypeCodes") >= 2
    assert "includeAllSupportedHealthData" not in view_model
    assert "typeCodes: [typeCode]" in view_model
    assert "automaticQuantityTypeCodes: availableQuantityTypeCodes" in view_model
    for public_copy in (healthkit_read_types, review_notes):
        assert "every runtime-available" in public_copy
        assert "Include all supported health data" not in public_copy
        assert "off-by-default" not in public_copy
    assert "probeWeightHistoryPresence" not in view_model
    permission_block = view_model.split("func requestHealthPermissions() async", 1)[
        1
    ].split(
        "func sendConnectionTestBatch() async",
        1,
    )[0]
    assert "activateAutomaticSyncIfReady()" in permission_block
    assert "startHealthKitBackgroundDeliveryIfNeeded()" not in permission_block


def test_ios_settings_expose_permissions_history_and_diagnostics() -> None:
    # Given / When
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()
    ux_state = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/CompanionUXState.swift"
    ).read_text()
    data_view = Path("ios/HealthBridgeCompanion/App/DataScopeView.swift").read_text()
    diagnostics = Path(
        "ios/HealthBridgeCompanion/App/ActivityDiagnosticsView.swift"
    ).read_text()

    # Then
    assert "DeveloperDiagnosticsView" not in content_view
    assert "ConnectionSettingsView(viewModel: viewModel)" in content_view
    assert "DataScopeView(viewModel: viewModel)" in content_view
    assert "await viewModel.requestHealthPermissions()" in data_view
    assert "viewModel.healthPermissionNotice" in data_view
    assert "viewModel.setHealthHistoryDepthOption($0)" in data_view
    assert "viewModel.healthHistoryDepthRows" in data_view
    assert "Picker(" in data_view
    assert 'DisclosureGroup("Advanced"' in diagnostics
    assert "receiverDiagnosticsSummary" not in content_view
    assert "ActivityDiagnosticsView(viewModel: viewModel)" in content_view
    assert "viewModel.automaticSyncCoverageDetail" in diagnostics
    assert "viewModel.backgroundSyncStatus" not in content_view + diagnostics
    assert "viewModel.automaticSyncLaneDiagnosticLine" in diagnostics
    assert "diagnosticCode(from:" in ux_state
    assert "NSURLErrorDomain -1004" in ux_state or "domain=([^|]+)" in ux_state
    assert "receiverclienterror 0" in ux_state.lower()
    assert "Connection key missing. Reconnect from setup link." in ux_state
    assert "accessibilityHint(subtitle)" in content_view


def test_ios_disconnect_confirms_and_keeps_queued_uploads_visible() -> None:
    # Given / When
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()
    presentation = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/CompanionSyncPresentation.swift"
    ).read_text()

    # Then
    queued_disconnected_condition = (
        "if !canSendConnectionTest && snapshot.pendingOutboxCount > 0"
    )
    generic_disconnected_condition = "if !canSendConnectionTest {"
    assert queued_disconnected_condition in presentation
    assert presentation.index(queued_disconnected_condition) < presentation.index(
        generic_disconnected_condition
    )
    assert "phase = .connectionRequired" in presentation
    assert "Text(viewModel.syncPresentation.title)" in content_view

    settings = Path(
        "ios/HealthBridgeCompanion/App/ConnectionSettingsView.swift"
    ).read_text()
    section = settings.split("private var connectionSection", 1)[1]
    assert 'Button("Disconnect from Server", role: .destructive)' in section
    assert "showDisconnectConfirmation = true" in section
    confirmation = settings.split("isPresented: $showDisconnectConfirmation", 1)[1]
    assert "await viewModel.disconnectReceiver()" in confirmation
    assert "if !viewModel.receiverSettingsSaved" in settings
    assert (
        ".disabled(!viewModel.canRedeemManualPairing || viewModel.isPairing)"
        in settings
    )
    assert (
        ".disabled(!viewModel.canSendConnectionTest || viewModel.isCheckingConnection)"
        in settings
    )
    view_model = VMSource().read_text()
    receiver_client = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text()

    assert "func disconnectReceiver() async" in view_model
    assert "performTerminalConnectionTransitionWhileHoldingRequestGate(" in view_model
    assert "clearReceiverSettings(expectedGeneration:" in receiver_client


def test_ios_pairing_errors_allow_retry_and_confirmed_cancellation() -> None:
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()

    presentation = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/CompanionSyncPresentation.swift"
    ).read_text()
    assert presentation.index("if snapshot.statusIsError") < presentation.index(
        "if !canSendConnectionTest {"
    )
    assert "phase = .needsAttention" in presentation
    assert "viewModel.displayStatusMessage" in content_view
    assert "viewModel.pairingInputCorrection" in content_view

    before_setup, _ = content_view.split("if viewModel.setupState == .unpaired {", 1)
    assert re.search(
        r"if viewModel\.hasPendingPairing \{\s*pairingRecoveryCard\s*\}",
        before_setup,
    )
    recovery = content_view.split("private var pairingRecoveryCard:", 1)[1].split(
        "private var manualPairingFields:", 1
    )[0]
    assert "await viewModel.retryPendingPairing()" in recovery
    cancel, confirmation = recovery.split(
        "isPresented: $showPendingPairingCancellationConfirmation", 1
    )
    button = cancel.rsplit("Button(", 1)[1]
    assert "showPendingPairingCancellationConfirmation = true" in button
    assert "role: .destructive" in button
    assert ".disabled(viewModel.isPairing)" in button
    assert "await viewModel.cancelPendingPairing()" in confirmation

    background_uploader = Path(
        "ios/HealthBridgeCompanion/App/BackgroundURLSessionOutboxUploader.swift"
    ).read_text()
    assert "willPerformHTTPRedirection response: HTTPURLResponse" in background_uploader
    redirect = background_uploader.split("willPerformHTTPRedirection", 1)[1].split(
        "func urlSession(", 1
    )[0]
    assert "completionHandler(nil)" in redirect
    assert "completionHandler(request)" not in redirect
    assert "metrics.redirectCount" in background_uploader


def test_different_setup_link_is_rejected_before_bootstrap_retry() -> None:
    view_model = VMSource().read_text(encoding="utf-8")
    import_start = view_model.index("func importPairingURL(_ url: URL) async")
    import_end = view_model.index("private func performImportPairingURL", import_start)
    implementation = view_model[import_start:import_end]

    decision = "ReceiverIncomingPairingPolicy.decision"
    rejection = "case .rejectDifferentPending:"
    bootstrap = "await bootstrap()"
    assert decision in implementation
    assert rejection in implementation
    assert implementation.index(rejection) < implementation.index(bootstrap)
    assert "A different pairing is already pending" in implementation


def test_ios_companion_declares_healthkit_background_delivery_capability() -> None:
    # Given / When
    entitlements = _parse_plist(ENTITLEMENTS_PLIST)
    info = _info_plist()

    # Then
    background_modes = info["UIBackgroundModes"]
    permitted_identifiers = info["BGTaskSchedulerPermittedIdentifiers"]
    assert isinstance(background_modes, list)
    assert isinstance(permitted_identifiers, list)
    assert entitlements["com.apple.developer.healthkit"] is True
    assert entitlements["com.apple.developer.healthkit.background-delivery"] is True
    assert "fetch" in background_modes
    assert "processing" in background_modes
    assert "$(PRODUCT_BUNDLE_IDENTIFIER).direct-processing" in permitted_identifiers
    assert "$(PRODUCT_BUNDLE_IDENTIFIER).refresh" in permitted_identifiers


def test_ios_privacy_discloses_read_scope_without_hidden_defaults_or_tracking() -> None:
    type_catalog = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/HealthKitTypeCatalog.swift"
    ).read_text()
    type_registry = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/HealthTypeRegistry.swift"
    ).read_text()
    read_catalog = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/HealthKitReadTypeCatalog.swift"
    ).read_text()

    public_scope_sources = type_catalog + type_registry + read_catalog
    assert "defaultEnabled" not in public_scope_sources
    assert "default_enabled" not in public_scope_sources
    assert "defaultReadCatalog" not in public_scope_sources
    assert "companionImplementedReadCatalog" not in public_scope_sources
    assert "usesDedicatedSyncLane" in type_catalog
    assert "dedicatedSyncTypeCodes" in type_catalog
    assert "dedicatedSyncTypes" in type_registry
    assert "objectTypes(for healthTypes: [HealthBridgeHealthType] =" not in read_catalog
    assert (
        "requestReadAuthorization(healthTypes: [HealthBridgeHealthType] ="
        not in read_catalog
    )

    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()
    assert 'Link("Privacy Policy", destination: Self.privacyPolicyURL)' in content_view
    assert "NSHealthShareUsageDescription" in _info_plist()
    assert _privacy_manifest().get("NSPrivacyTracking") is False
    diagnostics = Path(
        "ios/HealthBridgeCompanion/App/ActivityDiagnosticsView.swift"
    ).read_text()
    assert "viewModel.activityLogMessages" in diagnostics
    view_model = VMSource().read_text()
    assert "activityLogMessages" in view_model
    signature = "private func syncQuantityMetrics("
    quantity_source = vm_paths()["Quantities"].read_text()
    start, end = declaration_bounds(quantity_source, signature)
    assert "requestReadAuthorization" not in quantity_source[start:end]
    assert "requestReadAuthorization" not in view_model[view_model.index(signature) :]
    assert "Some supported metrics were skipped:" in view_model


def test_ios_privacy_manifest_matches_no_developer_collection_posture() -> None:
    # Given / When
    manifest = _privacy_manifest()
    collected_data = manifest.get("NSPrivacyCollectedDataTypes")

    # Then
    assert manifest.get("NSPrivacyTracking") is False
    assert manifest.get("NSPrivacyTrackingDomains") == []
    assert collected_data == []


def test_ios_bootstrap_fails_closed_for_legacy_private_state() -> None:
    view_model = VMSource().read_text()
    presentation = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/CompanionSyncPresentation.swift"
    ).read_text()

    assert (
        view_model.count(
            "ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error)"
        )
        >= 2
    )
    assert view_model.count("ReceiverOutboxAdmissionPolicy.isReady(") >= 2
    assert (
        "pendingReceiverIdentities: try outbox.pendingItems().map(\\.receiverIdentity)"
        in view_model
    )
    assert "outboxIdentityMigrationReady = false" in view_model
    connection_recovery = "else if initialConnectionStateNeedsRecovery"
    outbox_recovery = "else if !outboxIdentityMigrationSucceeded"
    assert connection_recovery in view_model
    assert view_model.index(connection_recovery) < view_model.index(outbox_recovery)
    assert "must be reset and paired again before any upload" in view_model
    assert (
        "hasPendingPrivateStorageRecovery: hasPendingPrivateStorageRecovery"
        in view_model
    )
    assert presentation.index("if hasPendingPrivateStorageRecovery") < (
        presentation.index("if !canSendConnectionTest")
    )
    assert "phase = .recoveryRequired" in presentation


def test_ios_privacy_manifest_declares_required_reason_api_usage() -> None:
    # Given / When
    manifest = _privacy_manifest()
    accessed_apis = manifest.get("NSPrivacyAccessedAPITypes")

    # Then
    assert isinstance(accessed_apis, list)
    accessed_api_items = cast("list[object]", accessed_apis)
    accessed_by_type = {
        _string_key_dict(item).get("NSPrivacyAccessedAPIType"): _string_key_dict(item)
        for item in accessed_api_items
    }
    assert accessed_by_type["NSPrivacyAccessedAPICategoryUserDefaults"].get(
        "NSPrivacyAccessedAPITypeReasons"
    ) == ["CA92.1"]
    assert accessed_by_type["NSPrivacyAccessedAPICategoryFileTimestamp"].get(
        "NSPrivacyAccessedAPITypeReasons"
    ) == ["C617.1"]


def test_ios_privacy_manifest_is_bundled_in_app_resources() -> None:
    # Given / When
    project = XCODE_PROJECT.read_text()

    # Then
    assert "PrivacyInfo.xcprivacy" in project
    assert "PrivacyInfo.xcprivacy in Resources" in project


def test_ios_companion_is_iphone_only() -> None:
    # Given / When
    plist = _info_plist()
    project = Path(
        "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
    ).read_text()

    # Then
    assert project.count("TARGETED_DEVICE_FAMILY = 1;") == 2
    assert 'TARGETED_DEVICE_FAMILY = "1,2";' not in project
    assert "UISupportedInterfaceOrientations~ipad" not in plist


def test_repository_has_no_password_accepting_keychain_helper() -> None:
    # Given
    removed_helpers = (
        Path("scripts/macos-fix-codesign-keychain.sh"),
        Path("scripts/macos-fix-codesign-keychain.command"),
    )
    scripts_readme = Path("scripts/README.md").read_text()

    # Then
    assert all(not helper.exists() for helper in removed_helpers)
    assert "macos-fix-codesign-keychain" not in scripts_readme
    assert "Keychain Access" in scripts_readme
    assert "Do not paste your macOS password" in scripts_readme

    script_text = "\n".join(
        path.read_text()
        for path in Path("scripts").iterdir()
        if path.suffix in {".command", ".sh"}
    )
    for forbidden_pattern in (
        "KEYCHAIN_PASSWORD",
        "read -rs",
        "security unlock-keychain -p",
        "security set-key-partition-list",
    ):
        assert forbidden_pattern not in script_text


def test_ios_pairing_v2_stages_before_redeem_and_recovers_pending_state() -> None:
    view_model = VMSource().read_text()
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()
    app = Path(
        "ios/HealthBridgeCompanion/App/HealthBridgeCompanionApp.swift"
    ).read_text()
    receiver_client = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text()
    settings_store = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/FileOutbox.swift"
    ).read_text()

    assert "@Published var isPairing" in view_model
    assert "ReceiverPairingMaterial.decode" in view_model
    assert "invitation: invitation" in view_model
    assert view_model.count("expectedGeneration: expectedGeneration") >= 4
    assert "applyCommittedPairingCredential" in view_model
    assert "func resumePendingPairingIfNeeded() async" in view_model
    assert "func importPairingText() async" in view_model
    assert "func importPairingURL(_ url: URL) async" in view_model

    assert '.accessibilityLabel("Server address")' in content_view
    assert '.accessibilityLabel("Invitation code")' in content_view
    assert "viewModel.redeemManualPairing()" in content_view
    assert 'SecureField("Secret key"' not in content_view
    assert "await viewModel.importPairingText()" in content_view

    assert ".onContinueUserActivity(NSUserActivityTypeBrowsingWeb)" in app
    assert "await viewModel.importPairingURL(url)" in app
    assert "await viewModel.bootstrap()" in app
    assert "await viewModel.resumePendingPairingIfNeeded()" not in app

    assert 'account: "pending-pairing"' in settings_store
    assert 'account: "pairing-installation-id"' in settings_store
    assert 'account: "pairing-cancellation"' in settings_store
    assert "deviceCredential: deviceCredentialGenerator()" in settings_store
    assert "client.redeem(pendingPairing: pending)" in receiver_client
    promotion = receiver_client.index("try settingsStore.save(")
    pending_clear = receiver_client.index("try stateStore.clearPending()", promotion)
    assert promotion < pending_clear


def test_receiver_error_descriptions_never_embed_response_bodies() -> None:
    receiver_client = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text()
    error_start = receiver_client.index("public enum ReceiverClientError")
    error_end = receiver_client.index(
        "public enum ReceiverPairingRedeemError", error_start
    )
    error_body = receiver_client[error_start:error_end]

    assert "case .unsuccessfulStatusCode(let statusCode, _):" in error_body
    assert '"Receiver returned HTTP \\(statusCode)."' in error_body
    assert "bodySnippet" not in error_body

    view_model = VMSource().read_text()
    describe_start = view_model.index(
        "internal func describe(_ error: Error) -> String"
    )
    describe_body = view_model[describe_start:]
    assert "case .unsuccessfulStatusCode(let statusCode, _):" in describe_body
    assert "String(data: responseBody" not in describe_body
    assert "responseBody.trimmingCharacters" not in describe_body
    assert "lastRun.summary" not in view_model
    assert "lastRun.userVisibleSummary" in view_model


def test_ios_pairing_bootstrap_precedes_all_automatic_sync_entrypoints() -> None:
    view_model = VMSource().read_text()
    automatic_sync_runtime = Path(
        "ios/HealthBridgeCompanion/App/AutomaticSyncRuntime.swift"
    ).read_text()
    app = Path(
        "ios/HealthBridgeCompanion/App/HealthBridgeCompanionApp.swift"
    ).read_text()

    background_task = app.index(".backgroundTask(")
    assert "await applicationRuntime.handleBackgroundRefresh()" in app[background_task:]
    handler = automatic_sync_runtime.split("func handleBackgroundRefresh() async", 1)[
        1
    ].split("func runAutomaticSync(", 1)[0]
    assert "bootstrapBeforeRun: true" in handler
    lifecycle = view_model.split("internal func performBackgroundRefreshSync(", 1)[1]
    assert lifecycle.index("await self.bootstrap()") < lifecycle.index(
        "await self.performBackgroundRefreshWork("
    )

    init_start = view_model.index("    init(")
    init_end = view_model.index("    var canSaveReceiverSettings", init_start)
    init_body = view_model[init_start:init_end]
    assert "startHealthKitBackgroundDeliveryIfNeeded()" not in init_body
    assert "schedulePendingBackgroundOutboxUploadsIfAllowed()" not in init_body
    assert "pendingPairingMayExist = true" in init_body

    bootstrap_start = view_model.index("func bootstrap() async")
    bootstrap_end = view_model.index(
        "func resumePendingPairingIfNeeded() async", bootstrap_start
    )
    bootstrap_body = view_model[bootstrap_start:bootstrap_end]
    assert bootstrap_body.index("resumePendingPairingIfNeeded") < bootstrap_body.index(
        "bootstrapCompleted = true"
    )
    assert "guard automaticSyncReady" in view_model
    assert "automaticSyncReady," in view_model

    pairing_material = view_model.split("private func applyPairingMaterial(", 1)[
        1
    ].split("\n    }", 1)[0]
    invitation = pairing_material.split("case .invitation(let invitation):", 1)[1]
    assert (
        invitation.index("hasPendingPairing = true")
        < invitation.index(
            "performTerminalConnectionTransitionWhileHoldingRequestGate("
        )
        < invitation.index("try await self.pairingCoordinator.pair(")
    )
    sync_readiness = view_model.split("internal var automaticSyncReady: Bool", 1)[
        1
    ].split("\n    }", 1)[0]
    enable_prerequisites = view_model.split(
        "internal var automaticSyncEnablePrerequisitesReady: Bool", 1
    )[1].split("\n    }", 1)[0]
    assert "automaticSyncEnablePrerequisitesReady" in sync_readiness
    assert "&& !hasPendingPairing" in enable_prerequisites

    terminal_start = view_model.index(TERMINAL_TRANSITION_HELPER)
    terminal_end = view_model.index(
        "internal func cancelAndAwaitForegroundPayloadTasks()", terminal_start
    )
    terminal_body = view_model[terminal_start:terminal_end]
    close_admission = terminal_body.split("closeAdmission: {", 1)[1].split(
        "cancelAndAwaitPairing:", 1
    )[0]
    assert "automaticSyncRuntime?.stopAdmission()" in close_admission


def test_ios_pairing_cancel_and_repair_stops_inflight_sync_before_deletion() -> None:
    view_model = VMSource().read_text()
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()

    cancel_start = view_model.index("func cancelPendingPairing() async")
    cancel_end = view_model.index("private func finishPairingAttempt", cancel_start)
    cancel_body = view_model[cancel_start:cancel_end]
    fail_closed = cancel_body.index("hasPendingPairing = true")
    barrier = cancel_body.index(
        "performTerminalConnectionTransitionWhileHoldingRequestGate("
    )
    durable_cancel = cancel_body.index("pairingCoordinator.cancelPendingPairing(")
    assert fail_closed < barrier < durable_cancel
    assert "cancelPairingOperation: true" in cancel_body
    assert "await viewModel.cancelPendingPairing()" in content_view

    terminal_start = view_model.index(TERMINAL_TRANSITION_HELPER)
    terminal_end = view_model.index(
        "internal func requireCurrentConnectionGeneration", terminal_start
    )
    terminal_body = view_model[terminal_start:terminal_end]
    assert (
        terminal_body.index("await cancelPairingOperationIfNeeded()")
        < terminal_body.index("transition = try await connectionTerminalBarrier.")
        < terminal_body.index("cancelAndAwaitForegroundPayloads:")
        < terminal_body.index("await self.cancelAndAwaitForegroundPayloadTasks()")
        < terminal_body.index("drainBackgroundPayloads:")
        < terminal_body.index("await self.drainBackgroundPayloadCancellation()")
        < terminal_body.index("commit: {")
        < terminal_body.index("try await commit(expectedGeneration)")
    )

    upload_start = view_model.index("internal func uploadPayloadsWithOutbox(")
    upload_end = view_model.index("internal func uploadPendingOutbox(", upload_start)
    upload_body = view_model[upload_start:upload_end]
    assert "guard !hasPendingPairing, !Task.isCancelled" in upload_body

    scheduler_start = view_model.index("private func startBackgroundOutboxScheduling(")
    scheduler_end = view_model.index(
        "func noteBackgroundRefreshScheduled", scheduler_start
    )
    scheduler_body = view_model[scheduler_start:scheduler_end]
    assert scheduler_body.index("previousTask?.cancel()") < scheduler_body.index(
        "await previousTask.value"
    )
    for requirement in (
        "self.automaticSyncReady",
        "self.backgroundSyncEnabled",
        "scope.generation == expectedGeneration",
        "(try? self.settingsStore.directUploadSnapshot()) == scope",
        "bearerToken: scope.direct.bearerToken",
        "receiverBindingID: scope.binding",
        "!Task.isCancelled",
    ):
        assert requirement in scheduler_body

    receiver_client = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text()
    assert "if error == .invitationInvalid" in receiver_client
    assert "(400..<500).contains" not in receiver_client
    first_cancellation = receiver_client.index("try Task.checkCancellation()")
    promotion = receiver_client.index("try settingsStore.save(")
    assert first_cancellation < promotion


def test_ios_pairing_cancellation_marker_precedes_receiver_deletion() -> None:
    receiver_client = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text()
    marker_begin_start = receiver_client.index("public func beginPendingCancellation(")
    coordinator_cancel_start = receiver_client.index(
        "public func cancelPendingPairing(", marker_begin_start
    )
    marker_begin_body = receiver_client[marker_begin_start:coordinator_cancel_start]
    settings_marker = marker_begin_body.index(
        "settingsStore.beginTerminalCancellationIntent("
    )
    state_marker = marker_begin_body.index("stateStore.beginPendingCancellation(")
    assert settings_marker < state_marker

    finish_start = receiver_client.index(
        "public func finishPendingCancellationIfNeeded(", coordinator_cancel_start
    )
    coordinator_cancel_body = receiver_client[coordinator_cancel_start:finish_start]
    marker_begin = coordinator_cancel_body.index("beginPendingCancellation(")
    finish_call = coordinator_cancel_body.index("finishPendingCancellationIfNeeded(")
    assert marker_begin < finish_call

    finish_end = receiver_client.index("private func complete(", finish_start)
    finish_body = receiver_client[finish_start:finish_end]
    active_clear = finish_body.index("settingsStore.clearReceiverSettings(")
    pending_clear = finish_body.rindex("stateStore.clearPending()")
    marker_clear = finish_body.rindex("finishPendingCancellation()")
    assert active_clear < pending_clear < marker_clear


def test_ios_pairing_waits_for_all_foreground_and_background_upload_paths() -> None:
    view_model = VMSource().read_text()
    background_uploader = Path(
        "ios/HealthBridgeCompanion/App/BackgroundURLSessionOutboxUploader.swift"
    ).read_text()

    resume_start = view_model.index(
        "private func performResumePendingPairingIfNeeded()"
    )
    resume_end = view_model.index("func cancelPendingPairing() async", resume_start)
    resume_body = view_model[resume_start:resume_end]
    assert resume_body.index(
        "performTerminalConnectionTransitionWhileHoldingRequestGate("
    ) < resume_body.index("pairingCoordinator.resumePendingPairing(")

    check_start = view_model.index("func checkConnection() async")
    check_end = view_model.index("func performPrimaryAction() async", check_start)
    check_body = view_model[check_start:check_end]
    assert (
        check_body.index("guard terminalPayloadActionAdmissionIsOpen")
        < check_body.index("await self.performCheckConnection()")
        < check_body.index("trackedSyncTasks[taskID] = task")
        < check_body.index("await task.value")
        < check_body.index("trackedSyncTasks.removeValue(forKey: taskID)")
    )
    assert check_body.index(
        "guard canSendConnectionTest, !Task.isCancelled"
    ) < check_body.index("await checkReceiverHealth()")

    foreground_outbox_start = view_model.index("internal func uploadPendingOutbox(")
    foreground_outbox_end = view_model.index(
        "internal func refreshPendingOutboxCount", foreground_outbox_start
    )
    foreground_outbox_body = view_model[foreground_outbox_start:foreground_outbox_end]
    assert (
        foreground_outbox_body.count("requireCurrentPayloadDeliveryTarget(target)") >= 5
    )
    assert "catch let cancellation as CancellationError" in foreground_outbox_body
    assert "throw cancellation" in foreground_outbox_body
    assert all(
        marker in foreground_outbox_body
        for marker in (
            "let authority = try settingsStore.directUploadSnapshot()",
            "authority.generation == expectedGeneration",
            "authority.binding == target.bindingID",
            "authority.direct.receiverURLString == url.absoluteString",
            "payload, to: url, authority: authority",
            "cursorFinalizer.recordDirectReceiverAcceptance(",
        )
    )

    capture_start = view_model.index("internal func capturePayloadDeliveryTarget()")
    authority_start = view_model.index(
        "internal func currentPayloadDeliveryTarget()", capture_start
    )
    validator_start = view_model.index(
        "internal func requireCurrentPayloadDeliveryTarget(", authority_start
    )
    capture_body = view_model[capture_start:authority_start]
    assert capture_body.index("try Task.checkCancellation()") < capture_body.index(
        "return try currentPayloadDeliveryTarget()"
    )
    authority_body = view_model[authority_start:validator_start]
    assert all(
        marker in authority_body
        for marker in (
            "let generation = settingsStore.receiverSettingsGenerationToken",
            "connectionTerminalBarrier.allowsPostResponseMutation(",
            "capturedGeneration: generation",
            "currentGeneration: settingsStore.receiverSettingsGenerationToken",
            "settingsStore.receiverBindingID",
            "identity.opaqueBinding == bindingID",
            "keys.signingKeyID == identity.deviceSigningKeyID",
            "keys.agreementKeyID == identity.deviceAgreementKeyID",
        )
    )

    validator_end = view_model.index(
        "internal func requireCurrentAcceptedDirectTarget(", validator_start
    )
    validator_body = view_model[validator_start:validator_end]
    generation_check = validator_body.index(
        "try requireCurrentConnectionGeneration(target.generation)"
    )
    target_recapture = validator_body.index("capturePayloadDeliveryTarget() == target")
    assert generation_check < target_recapture

    cancel_upload_start = background_uploader.index("func cancelPendingUploads() async")
    cancel_upload_end = background_uploader.index(
        "func setBackgroundCompletionHandler", cancel_upload_start
    )
    cancel_upload_body = background_uploader[cancel_upload_start:cancel_upload_end]
    assert "if let cancellationFlight" in cancel_upload_body
    assert "return await cancellationFlight.task.value" in cancel_upload_body
    assert cancel_upload_body.index(
        "sessionTasks.forEach { $0.cancel() }"
    ) < cancel_upload_body.index("await cancellationBarrier.wait(")
    assert "eventFinalizationCoordinator.stateSnapshot()" in cancel_upload_body
    assert "waitForEventFinalizationIdle(" in cancel_upload_body
    assert "BackgroundUploadCancellationCertificationPolicy" in cancel_upload_body
    assert "timeout: Self.cancellationCompletionTimeout" in cancel_upload_body
    delegate_completion_start = background_uploader.index(
        "didCompleteWithError error: Error?"
    )
    delegate_completion_body = background_uploader[delegate_completion_start:]
    main_completion_start = delegate_completion_body.index(
        "Task { @MainActor [weak self]"
    )
    main_completion_body = delegate_completion_body[main_completion_start:]
    assert main_completion_body.index(
        "self.finishCompletedUpload("
    ) < main_completion_body.index("await completionBarrier.complete(taskID)")


def test_ios_cold_launch_pairing_url_runs_after_bootstrap_without_losing_new_link() -> (
    None
):
    view_model = VMSource().read_text()

    tracker_start = view_model.index("private func runTrackedPairingOperation(")
    tracker_end = view_model.index(
        "internal func cancelPairingOperationIfNeeded", tracker_start
    )
    tracker_body = view_model[tracker_start:tracker_end]
    assert "let existingKind = pairingOperationKind" in tracker_body
    policy_call = "PairingOperationSequencingPolicy.shouldRunAfterWaiting("
    assert tracker_body.index("await existingTask.value") < tracker_body.index(
        policy_call
    )
    assert "existing: existingKind" in tracker_body
    assert "requested: kind" in tracker_body
    assert (
        "matchesPendingBootstrapInvitation: skipAfterBootstrapRecovery" in tracker_body
    )
    assert "pairingRequestEpoch.isCurrent(capturedPairingRequestEpoch)" in tracker_body
    assert "if let queuedUserTask = pairingTask" in tracker_body
    assert "await queuedUserTask.value" in tracker_body
    assert tracker_body.index(policy_call) < tracker_body.index(
        "let attemptID = UUID()"
    )

    import_start = view_model.index("func importPairingURL(_ url: URL) async")
    import_end = view_model.index("private func performImportPairingURL", import_start)
    import_body = view_model[import_start:import_end]
    pending_match = import_body.index(
        "pairingCoordinator.pendingPairingMatches(invitation)"
    )
    decision = import_body.index("ReceiverIncomingPairingPolicy.decision(")
    reject_different = import_body.index("case .rejectDifferentPending:")
    resume_matching = import_body.index("case .resumeMatchingPending:")
    bootstrap_wait = import_body.index("await bootstrap()", resume_matching)
    tracked_operation = import_body.index("await runTrackedPairingOperation {")
    assert (
        pending_match
        < decision
        < reject_different
        < resume_matching
        < bootstrap_wait
        < tracked_operation
    )
    assert "case .importIncoming:" in import_body
    assert (
        "skipAfterBootstrapRecovery: matchesPendingBootstrapInvitation"
        not in import_body
    )
    assert "await self?.performImportPairingURL(url)" in import_body
