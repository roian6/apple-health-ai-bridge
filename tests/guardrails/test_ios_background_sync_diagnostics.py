from __future__ import annotations

import re
from pathlib import Path
from typing import Final

from tests.guardrails.viewmodel_sources import VMSource

ROOT: Final = Path(__file__).parents[2]
DIAGNOSTICS: Final = ROOT / (
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/"
    "AutomaticSyncDiagnostics.swift"
)
DIAGNOSTIC_STORE: Final = ROOT / (
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/"
    "AutomaticSyncDiagnosticStore.swift"
)
BACKGROUND_SYNC: Final = ROOT / (
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/BackgroundSync.swift"
)
VIEW_MODEL: Final = (
    ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
)
CONTENT_VIEW: Final = ROOT / "ios/HealthBridgeCompanion/App/ContentView.swift"
PROJECT: Final = (
    ROOT / "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
)


def test_private_automatic_sync_diagnostic_store_is_bounded_and_recoverable() -> None:
    # Given: the source-only diagnostic milestone.
    assert DIAGNOSTICS.exists(), "automatic-sync diagnostic source is missing"

    # When: the private store contract is inspected.
    assert DIAGNOSTIC_STORE.exists(), "automatic-sync diagnostic store is missing"
    source = DIAGNOSTIC_STORE.read_text(encoding="utf-8")

    # Then: it is bounded, atomic, private, backup-excluded, and fail-open on damage.
    assert "maximumRecordCount = 4" in source
    assert "maximumStorageBytes = 20 * 1024" in source
    assert "legacyReadLimit = 512 * 1024" in source
    assert "snapshot.records.count <= 32" in source
    assert ".suffix(maximumRecordCount)" in source
    assert "recordAccepted" in source
    assert "recordFinal" in source
    assert "record.runID" in source
    assert ".atomic" in source
    assert ".posixPermissions: 0o700" in source
    assert ".posixPermissions: 0o600" in source
    assert ".isExcludedFromBackup = true" in source
    assert ".protectionKey" in source
    assert "completeUntilFirstUserAuthentication" in source
    assert "automatic-sync-diagnostics.json" in source
    assert "diagnostic-write-" in source
    assert "replaceItemAt" in source
    assert "recoveringSnapshot" in source
    assert "pendingSinceBucketByLane" in source
    assert "pendingLaneKeys" in source
    assert "Self.pendingLaneKeys.contains($0.key)" in source
    assert "privacyPreservingPendingKey" not in source
    assert 'return "quantity:' not in source
    assert "[String: Date]" not in source


def test_diagnostic_record_contains_only_bounded_operational_metadata() -> None:
    # Given: the diagnostic record declaration.
    source = DIAGNOSTICS.read_text(encoding="utf-8")
    assert "case unknown" in source
    assert "observed pending" in source
    record = source.split("public struct AutomaticSyncDiagnosticRecord", 1)[1].split(
        "public init", 1
    )[0]

    # When: persisted field names are extracted.
    fields = set(re.findall(r"public let ([A-Za-z][A-Za-z0-9]*):", record))

    # Then: the schema has only the investigation's privacy-safe metadata.
    assert fields == {
        "admissionResult",
        "observerCompletionLatencyBucket",
        "oldestPendingLane",
        "oldestPendingLaneAgeBucket",
        "pendingLaneCount",
        "remainingPendingLaneCount",
        "runID",
        "runOutcome",
        "selectedLane",
        "failure",
        "triggerLane",
        "triggerReason",
        "wakeSource",
    }
    forbidden = {
        "bearer",
        "credential",
        "cursor",
        "endpoint",
        "identifier",
        "payload",
        "sampledate",
        "samplevalue",
        "token",
        "url",
    }
    assert fields.isdisjoint(forbidden)


def test_settings_render_distinct_read_only_automatic_sync_evidence_lines() -> None:
    # Given: the Settings diagnostics destination and its view model.
    content = CONTENT_VIEW.with_name("ActivityDiagnosticsView.swift").read_text(
        encoding="utf-8"
    )
    view_model = VMSource(VIEW_MODEL).read_text(encoding="utf-8")

    # When: the read-only diagnostic labels and values are inspected.
    properties = (
        "automaticSyncRegistrationLine",
        "automaticSyncScheduleLine",
        "directProcessingScheduleLine",
        "automaticSyncWakeLine",
        "automaticSyncRunLine",
        "automaticSyncLaneDiagnosticLine",
    )

    # Then: each evidence class has its own line without removing the current status.
    for property_name in properties:
        assert f"viewModel.{property_name}" in content
        assert f"var {property_name}: String" in view_model
        assert f"viewModel.{property_name} =" not in content
    current_status = content.split('Section("Current status")', 1)[1].split(
        'Section("Recent activity")', 1
    )[0]
    assert "viewModel.syncPresentation.title" in current_status
    assert "Text(viewModel.activityStatusDetail)" in current_status
    detail = view_model.split("var activityStatusDetail: String {", 1)[1].split(
        "\n    }", 1
    )[0]
    assert re.search(r"case \.needsAttention:\s*return displayStatusMessage\b", detail)
    mailbox = detail.split("case .mailboxQueued, .mailboxConfirmationWaiting:", 1)[1]
    assert mailbox.split("default:", 1)[0].strip() == (
        "return activityMailboxFailureMessage ?? presentation.detail"
    )
    assert re.search(r"default:\s*return presentation\.detail\b", detail)
    assert "viewModel.backgroundSyncStatus" not in content
    assert "@State private var showsAdvanced = false" in content
    assert "isExpanded: $showsAdvanced" in content


def test_diagnostic_types_are_not_connected_to_upload_or_public_status_surfaces() -> (
    None
):
    # Given: every batch, transport, receiver, and public status source file.
    private_symbols = ("AutomaticSyncDiagnosticRecord", "AutomaticSyncDiagnosticStore")
    excluded_paths = [
        *ROOT.glob(
            "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/*Batch*.swift"
        ),
        *ROOT.glob(
            "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/*Upload*.swift"
        ),
        ROOT
        / (
            "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/"
            "ReceiverClient.swift"
        ),
        ROOT / "src/health_bridge/status.py",
    ]

    # When: those outbound/public surfaces are scanned.
    offenders = {
        str(path.relative_to(ROOT))
        for path in excluded_paths
        if any(symbol in path.read_text(encoding="utf-8") for symbol in private_symbols)
    }

    # Then: diagnostic history has no outbound or public-status dependency.
    assert offenders == set()


def test_diagnostic_sources_are_in_xcode_project() -> None:
    # Given / When: the checked-in Xcode project is inspected.
    project = PROJECT.read_text(encoding="utf-8")

    # Then: all diagnostic production sources belong to the app target.
    for source_name in (
        "AutomaticSyncDiagnostics.swift",
        "AutomaticSyncDiagnosticStore.swift",
        "AutomaticSyncDiagnosticDraft.swift",
    ):
        assert project.count(f"{source_name} in Sources") == 2
        assert project.count(f"path = {source_name};") == 1
