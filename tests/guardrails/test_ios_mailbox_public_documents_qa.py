import plistlib
import re
import shutil
import subprocess
import sys
from collections import Counter
from pathlib import Path
from typing import cast

import pytest

from tests.guardrails import file_outbox_sources as outbox_sources
from tests.guardrails.viewmodel_sources import STEM, VMSource, vm_paths

IOS_ROOT = Path("ios/HealthBridgeCompanion")
PROJECT = IOS_ROOT / "HealthBridgeCompanion.xcodeproj/project.pbxproj"
PRODUCTION_INFO = IOS_ROOT / "App/Info.plist"
HIDDEN_QA_ROOT = IOS_ROOT / "MailboxQA"
PUBLIC_QA_ROOT = IOS_ROOT / "PublicDocumentsQA"
HIDDEN_TARGET = "HealthBridgeCompanionMailboxQA"
PUBLIC_TARGET = "HealthBridgeCompanionPublicDocumentsQA"
PUBLIC_BUNDLE = "com.example.HealthBridgeCompanion.publicdocuments.mailboxqa"
PUBLIC_CONTAINER = f"iCloud.{PUBLIC_BUNDLE}"
PUBLIC_CONTAINER_TOKEN = "HEALTH_BRIDGE_PUBLIC_DOCUMENTS_CONTAINER"
PUBLIC_DISPLAY_NAME = "HealthBridge Mailbox Public Documents QA"
PUBLIC_SCHEME = "HealthBridgeCompanionPublicDocumentsQA"
PUBLIC_URL_SCHEME = "healthbridgeqa-public-documents"
PUBLIC_OUTBOX_ROOT = "HealthBridgeMailboxPublicDocumentsQA"
BUILD_GUARD = Path("scripts/ios-mailbox-qa-build.sh")
INSTALL_GUARD = Path("scripts/ios-mailbox-qa-install.sh")


def _source_entries(project: str, target_name: str) -> list[tuple[str, str]]:
    target_pattern = "".join(
        (
            rf"/\* {target_name} \*/ = \{{\n\s+isa = PBXNativeTarget;",
            r"(?P<body>.*?)\n\s+\};",
        )
    )
    target = re.search(
        target_pattern,
        project,
        re.DOTALL,
    )
    assert target is not None
    build_phases = re.search(
        r"buildPhases = \((?P<body>.*?)\);",
        target.group("body"),
        re.DOTALL,
    )
    assert build_phases is not None
    source_phase_ids = cast(
        "list[str]",
        re.findall(
            r"([A-F0-9]{24}) /\* [^*]*Sources[^*]* \*/",
            build_phases.group("body"),
        ),
    )
    assert source_phase_ids
    members: list[tuple[str, str]] = []
    for source_phase_id in source_phase_ids:
        phase_pattern = "".join(
            (
                rf"{source_phase_id} /\* [^*]*Sources[^*]* \*/ = ",
                r"\{isa = PBXSourcesBuildPhase;.*?files = \((?P<body>.*?)\); ",
                r"runOnlyForDeploymentPostprocessing",
            )
        )
        phase = re.search(
            phase_pattern,
            project,
            re.DOTALL,
        )
        assert phase is not None
        for entry in phase.group("body").strip().removesuffix(",").split(","):
            # The shipping and hosted test phases have bare Nutrition IDs.
            # Keep them visible so a bare ViewModel ID cannot evade validation.
            if target_name in (
                "HealthBridgeCompanion",
                "HealthBridgeCompanionAppTests",
            ) and re.fullmatch(r"[A-F0-9]{24}", entry.strip()):
                members.append((entry.strip(), ""))
                continue
            member = re.fullmatch(
                r"\s*([A-F0-9]{24}) /\* ([A-Za-z0-9]+\.swift) in Sources \*/\s*",
                entry,
            )
            assert member, entry
            members.append((member[1], member[2]))
    return members


def _source_members(project: str, target_name: str) -> set[str]:
    return {name for _, name in _source_entries(project, target_name) if name}


def _view_model_references(project: str) -> dict[str, str]:
    references: dict[str, str] = {}
    pattern = "".join(
        (
            rf"\s*([A-F0-9]{{24}}) /\* ({STEM}[A-Za-z0-9]*\.swift) \*/ = ",
            r"\{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; ",
            r'path = \2; sourceTree = "<group>"; \};',
        )
    )
    for line in project.splitlines():
        if "isa = PBXFileReference;" not in line or STEM not in line:
            continue
        match = re.fullmatch(pattern, line)
        assert match, line
        assert match[1] not in references
        references[match[1]] = match[2]
    assert Counter(references.values()) == Counter(p.name for p in vm_paths().values())
    return references


def _view_model_builds(project: str, refs: dict[str, str]) -> dict[str, str]:
    builds: dict[str, str] = {}
    pattern = "".join(
        (
            rf"\s*([A-F0-9]{{24}}) /\* ({STEM}[A-Za-z0-9]*\.swift) in Sources \*/ = ",
            r"\{isa = PBXBuildFile; fileRef = ([A-F0-9]{24}) /\* \2 \*/; \};",
        )
    )
    for line in project.splitlines():
        if "isa = PBXBuildFile;" not in line:
            continue
        if STEM not in line and not any(ref in line for ref in refs):
            continue
        match = re.fullmatch(pattern, line)
        assert match, line
        assert match[1] not in builds
        assert refs.get(match[3]) == match[2]
        builds[match[1]] = match[2]
    assert Counter(builds.values()) == Counter(refs.values())
    return builds


def _assert_view_model_membership(project: str) -> None:
    refs = _view_model_references(project)
    builds = _view_model_builds(project, refs)
    definitions = Counter(
        match[1]
        for match in re.finditer(
            r"^\s*([A-F0-9]{24}) (?:/\* [^*]* \*/ )?= \{isa =", project, re.MULTILINE
        )
    )
    assert refs.keys().isdisjoint(builds)
    assert all(definitions[key] == 1 for key in (*refs, *builds))
    group = re.search(r"/\* App \*/ = \{isa = PBXGroup; children = \((.*?)\);", project)
    assert group
    children = [
        entry.strip()
        for entry in group[1].split(",")
        if STEM in entry or any(ref in entry for ref in refs)
    ]
    assert Counter(children) == Counter(
        f"{ref} /* {name} */" for ref, name in refs.items()
    )
    for target in (
        "HealthBridgeCompanion",
        "HealthBridgeCompanionAppTests",
        HIDDEN_TARGET,
        PUBLIC_TARGET,
    ):
        entries = [
            (build, name)
            for build, name in _source_entries(project, target)
            if build in builds or name.startswith(STEM)
        ]
        expected = list(builds.items()) if target == "HealthBridgeCompanion" else []
        assert Counter(entries) == Counter(expected), target


def test_view_model_membership_rejects_malformed_and_misrouted_entries() -> None:
    project = PROJECT.read_text(encoding="utf-8")
    build, name = next(
        iter(_view_model_builds(project, _view_model_references(project)).items())
    )
    member = f"{build} /* {name} in Sources */, "
    assert project.count(member) == 1
    for replacement in (
        "",
        member * 2,
        f"{build}, ",
        member.replace(name, f"{STEM}Extra.swift"),
    ):
        with pytest.raises(AssertionError):
            _assert_view_model_membership(project.replace(member, replacement))
    for target in (HIDDEN_TARGET, PUBLIC_TARGET, "HealthBridgeCompanionAppTests"):
        first, comment = _source_entries(project, target)[0]
        marker = f"{first} /* {comment} in Sources */, "
        assert project.count(marker) == 1
        with pytest.raises(AssertionError):
            _assert_view_model_membership(project.replace(marker, member + marker))


def test_source_phases_do_not_share_build_file_objects() -> None:
    project = PROJECT.read_text(encoding="utf-8")
    phases = cast(
        "list[str]",
        re.findall(
            r"isa = PBXSourcesBuildPhase;.*?files = \((.*?)\);",
            project,
            re.DOTALL,
        ),
    )
    assert phases
    build_files = [
        build_file
        for phase in phases
        for build_file in cast("list[str]", re.findall(r"\b[A-F0-9]{24}\b", phase))
    ]
    assert len(build_files) == len(set(build_files))


def test_public_documents_build_and_install_guards_use_exact_lane_tuple() -> None:
    build = BUILD_GUARD.read_text(encoding="utf-8")
    install = INSTALL_GUARD.read_text(encoding="utf-8")

    for guard in (build, install):
        for required in (
            "HEALTH_BRIDGE_QA_SCHEME_NAME",
            "HEALTH_BRIDGE_QA_TARGET_NAME",
            "HEALTH_BRIDGE_QA_URL_SCHEME",
            PUBLIC_SCHEME,
            PUBLIC_TARGET,
            PUBLIC_URL_SCHEME,
            PUBLIC_OUTBOX_ROOT,
        ):
            assert required in guard
        assert (
            '"$scheme|$target_name|$url_scheme|$HEALTH_BRIDGE_QA_OUTBOX_ROOT"' in guard
        )

    assert '"HEALTH_BRIDGE_QA_SCHEME_NAME=$scheme"' in build
    assert '"HEALTH_BRIDGE_QA_TARGET_NAME=$target_name"' in build
    assert "HEALTH_BRIDGE_QA_PROVISIONING_PROFILE_SPECIFIER" in build
    assert 'code_sign_style="${HEALTH_BRIDGE_QA_CODE_SIGN_STYLE:-Automatic}"' in build
    assert '"CODE_SIGN_STYLE=$code_sign_style"' in build
    assert '"PROVISIONING_PROFILE_SPECIFIER=$profile_specifier"' in build
    assert 'test "$code_sign_style" = "Manual"' in build
    assert 'test -n "$profile_specifier"' in build
    assert 'qa_app="$archive_path/Products/Applications/$target_name.app"' in build
    assert 'test "$embedded_scheme" = "$url_scheme"' in install
    for guard in (build, install):
        assert '--scheme-name "$scheme"' in guard
        assert '--target-name "$target_name"' in guard


def test_public_documents_target_has_exact_distinct_qa_identities() -> None:
    project = PROJECT.read_text(encoding="utf-8")

    # When: the public-documents QA sibling target is inspected.
    # Then: every app-owned identity is exact, neutral, and distinct.
    assert project.count(f"PRODUCT_BUNDLE_IDENTIFIER = {PUBLIC_BUNDLE};") == 2
    container_setting_prefix = "HEALTH_BRIDGE_QA_ICLOUD_CONTAINER_IDENTIFIER = "
    container_setting = (
        f'{container_setting_prefix}"iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)";'
    )
    assert container_setting in project
    preprocessor_setting_prefix = "INFOPLIST_PREPROCESSOR_DEFINITIONS = "
    public_container_definition_prefix = '"HEALTH_BRIDGE_PUBLIC_DOCUMENTS_CONTAINER='
    public_container_definition_suffix = (
        '$(HEALTH_BRIDGE_QA_ICLOUD_CONTAINER_IDENTIFIER)";'
    )
    public_container_definition = (
        f"{public_container_definition_prefix}{public_container_definition_suffix}"
    )
    preprocessor_setting = f"{preprocessor_setting_prefix}{public_container_definition}"
    assert project.count(preprocessor_setting) == 2
    assert (
        project.count(
            "HEALTH_BRIDGE_QA_OUTBOX_ROOT = HealthBridgeMailboxPublicDocumentsQA;"
        )
        == 2
    )
    assert (
        f"PRODUCT_BUNDLE_IDENTIFIER = {PUBLIC_BUNDLE};"
        not in project[: project.index(f"/* {PUBLIC_TARGET} */")]
    )
    assert PUBLIC_BUNDLE != "com.example.HealthBridgeCompanion.mailboxqa"
    assert PUBLIC_CONTAINER != "iCloud.com.example.HealthBridgeCompanion.mailboxqa"


def test_production_seal_target_guard_accepts_public_lane_and_rejects_mixed_lane() -> (
    None
):
    command = [
        sys.executable,
        "scripts/production-identity-seal.py",
        "assert-target",
        "--project",
        str(PROJECT),
        "--scheme-name",
        PUBLIC_SCHEME,
        "--target-name",
        PUBLIC_TARGET,
    ]
    public = subprocess.run(command, check=False, capture_output=True, text=True)
    assert public.returncode == 0, public.stdout + public.stderr

    mixed = subprocess.run(
        [*command[:-1], HIDDEN_TARGET],
        check=False,
        capture_output=True,
        text=True,
    )
    assert mixed.returncode != 0


@pytest.mark.parametrize(
    "lane",
    [
        (HIDDEN_TARGET, "A25174000000000000000001"),
        (PUBLIC_TARGET, "A27174000000000000000001"),
    ],
)
@pytest.mark.parametrize(
    "extra_entry",
    [
        "791B6DD3C7F0AD1188DEA17C, ",
        "791B6DD3C7F0AD1188DEA17C /* HealthBridgeCompanionApp.swift in Sources */, ",
        "791B6DD3C7F0AD1188DEA17C /* ReceiverCapabilities.swift in Sources */, ",
        f"3885335D99B91D57A88E2657 /* {STEM}.swift in Sources */, ",
        f"3885335D99B91D57A88E2657 /* {STEM}+Sync.swift in Sources */, ",
    ],
    ids=[
        "uncommented-source",
        "unexpected-member",
        "duplicate-member",
        "view-model",
        "plus-sign",
    ],
)
def test_production_seal_rejects_extra_source_entries(
    tmp_path: Path, lane: tuple[str, str], extra_entry: str
) -> None:
    # Given: a temporary project with real schemes and an extra production source.
    target_name, phase_id = lane
    text = PROJECT.read_text(encoding="utf-8")
    marker = (
        f"{phase_id} /* Sources */ = {{isa = PBXSourcesBuildPhase; "
        "buildActionMask = 2147483647; files = ("
    )
    assert text.count(marker) == 1
    _assert_seal_rejects(
        tmp_path, target_name, text.replace(marker, marker + extra_entry)
    )


@pytest.mark.parametrize("target", [HIDDEN_TARGET, PUBLIC_TARGET])
@pytest.mark.parametrize("source", [path.name for path in vm_paths().values()])
def test_seal_rejects_view_model_build_id_under_qa_comment(
    tmp_path: Path, target: str, source: str
) -> None:
    text = PROJECT.read_text(encoding="utf-8")
    builds = _view_model_builds(text, _view_model_references(text))
    (foreign_id,) = [key for key, name in builds.items() if name == source]
    build, name = _source_entries(text, target)[0]
    entry = f"{build} /* {name} in Sources */,"
    assert text.count(entry) == 1
    mutant = text.replace(entry, entry.replace(build, foreign_id))
    # Every phase comment and the member count still match the approved lane.
    assert [n for _, n in _source_entries(mutant, target)] == [
        n for _, n in _source_entries(text, target)
    ]
    _assert_seal_rejects(tmp_path, target, mutant)


@pytest.mark.parametrize("target", [HIDDEN_TARGET, PUBLIC_TARGET])
@pytest.mark.parametrize("change", ["file-ref", "path", "duplicate", "missing"])
def test_seal_rejects_invalid_qa_source_definition(
    tmp_path: Path, target: str, change: str
) -> None:
    text = PROJECT.read_text(encoding="utf-8")
    (build,) = [
        key for key, name in _source_entries(text, target) if name == "FileOutbox.swift"
    ]
    (definition,) = [
        line for line in text.splitlines() if line.lstrip().startswith(f"{build} ")
    ]
    if change == "file-ref":
        ref = definition.split("fileRef = ")[1].split()[0]
        replacement = definition.replace(ref, next(iter(_view_model_references(text))))
    elif change == "path":
        definition = "path = FileOutbox.swift;"
        replacement = f"path = {STEM}.swift;"
    elif change == "duplicate":
        replacement = f"{definition}\n{definition}"
    else:
        replacement = ""
    assert text.count(definition) == 1
    _assert_seal_rejects(tmp_path, target, text.replace(definition, replacement))


def _assert_seal_rejects(tmp_path: Path, target_name: str, text: str) -> None:
    project = tmp_path / "HealthBridgeCompanion.xcodeproj/project.pbxproj"
    project.parent.mkdir()
    _ = shutil.copytree(
        PROJECT.parent / "xcshareddata", project.parent / "xcshareddata"
    )
    _ = project.write_text(text, encoding="utf-8")

    # When: the real seal CLI validates the mutated target and matching scheme.
    result = subprocess.run(
        [
            sys.executable,
            "scripts/production-identity-seal.py",
            "assert-target",
            "--project",
            str(project),
            "--scheme-name",
            target_name,
            "--target-name",
            target_name,
        ],
        check=False,
        capture_output=True,
        text=True,
        timeout=30,
    )

    # Then: bare IDs, unexpected members, and duplicates cannot bypass the seal.
    assert result.returncode == 1, result.stdout + result.stderr
    assert '"result":"rejected"' in result.stdout


def test_public_documents_info_plist_declares_public_document_scope() -> None:
    # Given: a dedicated plist for the user-visible QA container.
    info_path = PUBLIC_QA_ROOT / "Info.plist"
    info = cast("dict[str, object]", plistlib.loads(info_path.read_bytes()))
    containers = cast(
        "dict[str, object]",
        info["NSUbiquitousContainers"],
    )
    container_key = PUBLIC_CONTAINER_TOKEN
    assert set(containers) == {container_key}
    public_container = cast("dict[str, object]", containers[container_key])
    url_types = cast("list[dict[str, object]]", info["CFBundleURLTypes"])
    url_schemes = cast("list[str]", url_types[0]["CFBundleURLSchemes"])

    # When / Then: the machine-consumed public document scope is exact.
    assert public_container == {
        "NSUbiquitousContainerIsDocumentScopePublic": True,
        "NSUbiquitousContainerName": PUBLIC_DISPLAY_NAME,
        "NSUbiquitousContainerSupportedFolderLevels": "Any",
    }
    assert info["HealthBridgeQAICloudContainerIdentifier"] == (
        "$(HEALTH_BRIDGE_QA_ICLOUD_CONTAINER_IDENTIFIER)"
    )
    assert url_schemes == ["healthbridgeqa-public-documents"]


def test_public_documents_target_reuses_only_hidden_qa_source_closure() -> None:
    # Given: both isolated targets are declared in one project.
    project = PROJECT.read_text(encoding="utf-8")

    # When: their explicit source phases are resolved.
    hidden_members = _source_members(project, "HealthBridgeCompanionMailboxQA")
    public_members = _source_members(project, PUBLIC_TARGET)

    # Then: the public lane reuses the synthetic harness without production code.
    assert public_members == hidden_members
    shipping = _source_members(project, "HealthBridgeCompanion")
    assert {name for name in shipping if name.startswith("FileOutbox")} == {
        path.name for path in (*outbox_sources.SHARED, *outbox_sources.SHIPPING_ONLY)
    }
    assert {
        "FileOutbox.swift",
        "FileOutboxDirect.swift",
        "FileOutboxJournal.swift",
        "FileOutboxMailbox.swift",
        "FileOutboxTypes.swift",
        "MailboxQAHarness.swift",
        "MailboxQASyntheticPayload.swift",
        "MailboxTransport.swift",
    } <= public_members
    assert not any(
        forbidden in member
        for member in public_members
        for forbidden in ("HealthKit", "ReceiverClient", "ViewModel", "Settings")
    )
    assert "HealthBridgeCompanionApp.swift" not in public_members


def test_production_is_public_documents_while_hidden_qa_remains_non_public() -> None:
    # Given: production and the prior hidden mailbox QA lane.
    production = cast("dict[str, object]", plistlib.loads(PRODUCTION_INFO.read_bytes()))
    hidden = (HIDDEN_QA_ROOT / "Info.plist").read_text(encoding="utf-8")
    hidden_entitlements = (
        HIDDEN_QA_ROOT / "HealthBridgeCompanionMailboxQA.entitlements"
    ).read_text(encoding="utf-8")
    project = PROJECT.read_text(encoding="utf-8")

    # When / Then: production alone exposes its app-owned mailbox in Files.
    containers = cast("dict[str, object]", production["NSUbiquitousContainers"])
    assert set(containers) == {"HEALTH_BRIDGE_PRODUCTION_DOCUMENTS_CONTAINER"}
    public_container = cast(
        "dict[str, object]",
        containers["HEALTH_BRIDGE_PRODUCTION_DOCUMENTS_CONTAINER"],
    )
    assert public_container == {
        "NSUbiquitousContainerIsDocumentScopePublic": True,
        "NSUbiquitousContainerName": "HealthBridge Mailbox",
        "NSUbiquitousContainerSupportedFolderLevels": "Any",
    }
    assert project.count("INFOPLIST_PREPROCESS = YES;") >= 4
    production_definition = (
        'INFOPLIST_PREPROCESSOR_DEFINITIONS = "'
        "HEALTH_BRIDGE_PRODUCTION_DOCUMENTS_CONTAINER="
        '$(HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER)";'
    )
    assert project.count(production_definition) == 2
    for content in (hidden, hidden_entitlements):
        assert "NSUbiquitousContainerIsDocumentScopePublic" not in content
        assert "NSUbiquitousContainerSupportedFolderLevels" not in content


def test_production_runtime_is_wired_without_qa_controls() -> None:
    project = PROJECT.read_text(encoding="utf-8")
    _assert_view_model_membership(project)
    production_members = _source_members(project, "HealthBridgeCompanion")
    production_identity = (
        IOS_ROOT / "Sources/HealthBridgeCompanionCore/HealthBridgeAppIdentity.swift"
    ).read_text(encoding="utf-8")
    runtime = (
        IOS_ROOT / "Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    components = (
        IOS_ROOT / "Sources/HealthBridgeCompanionCore/ProductionMailboxComponents.swift"
    ).read_text(encoding="utf-8")
    production_runtime = runtime + components

    assert "ProductionMailboxDelivery.swift" in production_members
    assert "ProductionMailboxComponents.swift" in production_members
    assert "mailboxKeychainServiceName" in production_identity
    assert "MailboxLocatorV1.resolve" in production_runtime
    assert "OutboxDeliveryCoordinator" in production_runtime
    for forbidden in (
        "HEALTH_BRIDGE_MAILBOX_QA",
        "MailboxQASyntheticPayload",
        "HealthBridgeMailboxPublicDocumentsQA",
        "healthbridgeqa-public-documents",
        ".mailboxqa",
    ):
        assert forbidden not in production_runtime


def test_production_mailbox_ui_is_truthful_about_readiness_and_holds() -> None:
    view_model = VMSource().read_text(encoding="utf-8")
    content = (IOS_ROOT / "App/ConnectionSettingsView.swift").read_text(
        encoding="utf-8"
    )
    presentation = (
        IOS_ROOT / "Sources/HealthBridgeCompanionCore/CompanionSyncPresentation.swift"
    ).read_text(encoding="utf-8")

    assert "Mailbox folder is ready on this iPhone" in view_model
    assert "Receiver delivery has not been verified" in view_model
    assert "Receiver rejected" in view_model
    assert "signed ACK" not in view_model
    paths = vm_paths()
    assert "Receiver delivery has not been verified" in paths["Connection"].read_text()
    for owner in ("Background", "DirectSync"):
        assert "Receiver rejected a secure mailbox item" in paths[owner].read_text()
    for path in paths.values():
        assert "signed ACK" not in path.read_text()
    assert 'viewModel.usesMailboxTransport ? "Check Mailbox Folder"' in content
    mailbox_queue = presentation.index(
        "snapshot.pendingOutboxCount > 0 && usesMailboxTransport"
    )
    direct_queue = presentation.index(
        "else if snapshot.pendingOutboxCount > 0", mailbox_queue
    )
    assert (
        "hasPublishedMailboxItem ? .mailboxConfirmationWaiting : .mailboxQueued"
        in presentation[mailbox_queue:direct_queue]
    )
    assert "phase = .directQueued" in presentation[direct_queue:]


def test_public_documents_entitlements_are_cloud_documents_only() -> None:
    # Given: the new target's dedicated entitlements.
    entitlements = (
        PUBLIC_QA_ROOT / "HealthBridgeCompanionPublicDocumentsQA.entitlements"
    ).read_text(encoding="utf-8")

    # When / Then: only the exact parameterized QA container is exposed.
    assert (
        entitlements.count(
            "<string>$(HEALTH_BRIDGE_QA_ICLOUD_CONTAINER_IDENTIFIER)</string>"
        )
        == 2
    )
    assert "<string>CloudDocuments</string>" in entitlements
    assert "$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)" in entitlements
    assert "com.apple.developer.healthkit" not in entitlements
    assert "CloudKit" not in entitlements


def test_shared_qa_configuration_has_exact_public_documents_profile() -> None:
    # Given: both QA targets compile the shared fail-closed configuration loader.
    configuration = (HIDDEN_QA_ROOT / "MailboxQAConfiguration.swift").read_text(
        encoding="utf-8"
    )

    # When / Then: the new lane's machine-consumed identity profile is exact.
    for required in (
        '".publicdocuments.mailboxqa"',
        '"HealthBridgeMailboxPublicDocumentsQA"',
        '"healthbridgeqa-public-documents"',
        '"HealthBridgeCompanionPublicDocumentsQA"',
    ):
        assert required in configuration
    assert '"HealthBridgeMailboxQA"' in configuration
    assert '"healthbridgeqa"' in configuration
    assert '"HealthBridgeCompanionMailboxQA"' in configuration


def test_shared_qa_invocation_validates_the_configured_url_scheme() -> None:
    invocation = (HIDDEN_QA_ROOT / "MailboxQAInvocation.swift").read_text(
        encoding="utf-8"
    )

    assert 'url.scheme == "healthbridgeqa"' not in invocation
    assert "url.scheme == configuration.urlScheme" in invocation
