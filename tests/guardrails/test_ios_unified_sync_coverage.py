from pathlib import Path

from tests.guardrails.mailbox_publication_guard import SwiftLexer, swift_block_end

ROOT = Path(__file__).resolve().parents[2]
DIRECT_FINALIZERS = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "OutboxDeliveryFinalizers.swift"
)
BACKGROUND_SYNC = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Sources"
    / "HealthBridgeCompanionCore"
    / "BackgroundSync.swift"
)
READ_TYPE_CATALOG = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Sources"
    / "HealthBridgeCompanionCore"
    / "HealthKitReadTypeCatalog.swift"
)
VIEW_MODEL = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "App"
    / "HealthBridgeCompanionViewModel.swift"
)
APP = ROOT / "ios" / "HealthBridgeCompanion" / "App" / "HealthBridgeCompanionApp.swift"
AUTOMATIC_SYNC_RUNTIME = (
    ROOT / "ios" / "HealthBridgeCompanion" / "App" / "AutomaticSyncRuntime.swift"
)
CONTENT_VIEW = ROOT / "ios" / "HealthBridgeCompanion" / "App" / "ContentView.swift"
UX_STATE = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Sources"
    / "HealthBridgeCompanionCore"
    / "CompanionUXState.swift"
)
GENERIC_QUANTITY_READER = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Sources"
    / "HealthBridgeCompanionCore"
    / "HealthKitGenericQuantityReader.swift"
)
GENERIC_QUANTITY_BATCH_FACTORY = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Sources"
    / "HealthBridgeCompanionCore"
    / "GenericQuantitySyncBatchFactory.swift"
)
GENERIC_QUANTITY_BATCH_FACTORY_TESTS = (
    ROOT
    / "ios"
    / "HealthBridgeCompanion"
    / "Tests"
    / "HealthBridgeCompanionCoreTests"
    / "GenericQuantitySyncBatchFactoryTests.swift"
)


def test_healthkit_observer_reports_the_triggering_type_code() -> None:
    source = READ_TYPE_CATALOG.read_text()

    handler_arguments = (
        "(_ typeCode: String, _ runID: UUID) async -> AutomaticSyncDiagnosticDraft?"
    )
    event_handler_signature = f"eventHandler: @escaping @MainActor {handler_arguments}"
    assert event_handler_signature in source
    arguments = "healthType.typeCode, runID, startedAt, enteredAt, failed, completion"
    assert f"await deliver({arguments})" in source
    delivery = source.split("let deliver: ObserverDelivery =", 1)[1].split(
        "for healthType in healthTypes", 1
    )[0]
    assert "type, runID, startedAt, enteredAt, failed, completion in" in delivery
    assert (
        "await observerAdmissionHandler(type, runID, enteredAt, completion)" in delivery
    )
    assert "await eventHandler(type, runID)" in delivery


def test_healthkit_observer_restart_does_not_race_disable_against_enable() -> None:
    source = READ_TYPE_CATALOG.read_text()
    start_body = source.split("public func start(", 1)[1].split("public func stop(", 1)[
        0
    ]

    assert "stopActiveObserverQueries()" in start_body
    assert "disableBackgroundDelivery" not in start_body


def test_view_model_registers_and_syncs_unified_automatic_coverage() -> None:
    source = VIEW_MODEL.read_text()
    runtime = AUTOMATIC_SYNC_RUNTIME.read_text()

    assert "optionalTypeCodes: []" not in source
    assert "automaticQuantityTypeCodes: availableQuantityTypeCodes" in source
    assert "func runAutomaticSync(" in runtime
    assert "reason: AutomaticSyncReason" in runtime
    assert "diagnosticRunID: UUID = UUID()" in runtime
    assert "typeCodes: [typeCode]" in source
    call = "".join(SwiftLexer(source).views().structure.split())
    assert (
        "syncBackgroundAutomaticQuantityMetrics("
        "typeCodes:[typeCode],"
        "historyDepth:usesDailyActivityProjection(typeCode)?"
        "healthHistoryDepthStore.historyDepth:.lastDays(1),"
        "pendingGenerationRetirements:exactGeneration)"
    ) in call


def test_connection_check_does_not_report_queued_test_payload_as_passed() -> None:
    source = VIEW_MODEL.read_text()
    check_connection = source.split("func checkConnection() async", 1)[1].split(
        "func performPrimaryAction() async", 1
    )[0]
    send_test = source.split("func sendConnectionTestBatch() async", 1)[1].split(
        "func syncRecentStepCounts", 1
    )[0]

    assert "Connection check passed. Queued uploads" not in check_connection
    assert "statusIsError = deliveryResult.directUpload == nil" in send_test


def test_background_entry_points_pass_explicit_sync_reasons() -> None:
    runtime = AUTOMATIC_SYNC_RUNTIME.read_text()
    app = APP.read_text()

    observer_entry = runtime.split("func observe(", 1)[1].split(
        "private func reconcileRegistrations(", 1
    )[0]
    assert (
        observer_entry.index("viewModel.admitAutomaticSyncObserver(")
        < observer_entry.index("observers[id] = Observer(")
        < observer_entry.index("engine.requestRunWithoutWaiting(")
    )
    assert "reason: .observer(typeCode: type), diagnosticRunID: id" in observer_entry
    assert "engine.requestRun(reason: .launchCatchUp)" in runtime
    assert "await applicationRuntime.handleBackgroundRefresh()" in app
    handler = runtime.split("func handleBackgroundRefresh() async", 1)[1].split(
        "func runAutomaticSync(", 1
    )[0]
    assert "reason: .scheduledRefresh" in handler


def _swift_body(path: Path, function: str) -> str:
    code = SwiftLexer(path.read_text()).views().structure
    opening = code.index("{\n", code.index(f"func {function}("))
    return " ".join(code[opening + 1 : swift_block_end(code, opening)].split())


def test_observer_snapshot_preserves_upload_admission_during_validation() -> None:
    prepare = _swift_body(VIEW_MODEL, "preparePrivateStorageForUploadAdmission")
    assert (
        "privateStoragePreparations += 1 defer { privateStoragePreparations -= 1 }"
        in prepare
    )
    snapshot = _swift_body(VIEW_MODEL, "directProcessingSnapshot")
    unavailable = snapshot.split("privateStorageAdmissionReady, let outbox else { ")[1]
    guard, action = unavailable.split(" { ", 1)
    assert guard.split(" || ") == [
        "if privateStoragePreparations == 0",
        "!outboxIdentityMigrationReady",
        "outbox == nil",
    ]
    assert action.startswith("automaticSyncRuntime?.suspendUploadAdmission() }")


def test_grants_consume_their_own_queue_without_waiting_for_other_lookups() -> None:
    runtime = SwiftLexer(AUTOMATIC_SYNC_RUNTIME.read_text()).views().structure
    assert "finishSubmissions" not in runtime
    assert _swift_body(AUTOMATIC_SYNC_RUNTIME, "refreshGrant").startswith(
        "platform.consumeRefresh()"
    )
    assert _swift_body(AUTOMATIC_SYNC_RUNTIME, "processingGrant").startswith(
        "BackgroundRefreshScheduler.noteProcessingRequestConsumed()"
    )


def test_missed_observer_recovery_does_not_depend_on_submission_result() -> None:
    admission = _swift_body(AUTOMATIC_SYNC_RUNTIME, "observe")
    assert admission.index("viewModel.admitAutomaticSyncObserver(") < admission.index(
        "viewModel.retryObserverRecoveryMarker(scope: scope)"
    )
    assert "BackgroundRefreshScheduler." not in admission
    assert "scheduleRefresh(" not in admission
    assert admission.index("armDeadline(") < admission.index(
        "viewModel.admitAutomaticSyncObserver("
    )


def test_seal_measurements_belong_to_durable_enqueue_before_publication() -> None:
    assert ".seal," not in _swift_body(VIEW_MODEL, "processAutomaticSyncType")
    enqueue = _swift_body(VIEW_MODEL, "enqueuePayloads")
    assert enqueue.index("try outbox.enqueueSequence(") < enqueue.index(".seal,")
    sleep = _swift_body(VIEW_MODEL, "deliverPendingSleepTransition")
    assert (
        sleep.index("try outbox.enqueueIfAbsent(")
        < sleep.index("stage(.seal,")
        < sleep.index("try await store.savePendingForSync(trackedTransition,")
    )


def test_automatic_core_sync_uses_one_day_fallback_without_authorization() -> None:
    source = VIEW_MODEL.read_text()

    assert source.count("if executionMode.shouldRequestReadAuthorization") >= 4
    assert source.count("executionMode.cursorlessFallbackDays") >= 3
    assert (
        source.count("clampStoredBootstrapToLookback: executionMode == .automatic") == 2
    )


def test_ios_daily_aggregate_finalization_contract() -> None:
    reader = GENERIC_QUANTITY_READER.read_text()
    factory = GENERIC_QUANTITY_BATCH_FACTORY.read_text()
    regression_tests = GENERIC_QUANTITY_BATCH_FACTORY_TESTS.read_text()

    assert "public let isComplete: Bool" in factory
    assert "isComplete: Bool = true" in factory
    assert "isComplete: statistics.endDate <= end" in reader
    assert "aggregate.isComplete," in factory
    assert '"aggregation_completeness": "complete"' in factory
    assert (
        "testDailyActivityAggregateFactoryPublishesOnlyCompletedLocalDays"
        in regression_tests
    )
    assert "isComplete: false" in regression_tests
    assert "isComplete: true" in regression_tests


def test_anchored_sleep_uses_receiver_bound_manifest_after_durable_delivery() -> None:
    source = VIEW_MODEL.read_text()
    start = source.index("func syncRecentSleepSessions(")
    end = source.index("func syncSupportedQuantityMetrics(", start)
    body = source[start:end]

    assert "SleepSyncBatchFactory.manifestPlan(" in body
    assert "receiverSettingsGeneration: currentReceiverGeneration" in body
    assert "historyDepth: currentHistoryDepth" in body
    header = body.index("sleepManifestStore.loadHeaderForSync")
    query = body.index("HealthKitSleepReader().readAnchoredSleepChanges(")
    materialize = body.index("sleepManifestStore.loadManifestForSync")
    assert header < query < materialize
    assert "anchorCursorValue: readAnchor" in body
    assert "historyStartDate: readStart" in body
    assert "manifestPlan.anchorCursorValue == readAnchor" in body
    assert "manifestPlan.historyStartDate == readStart" in body
    assert "plan: manifestPlan" in body
    factory = (
        ROOT
        / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
        / "StepCountSyncBatchFactory.swift"
    ).read_text()
    preparer = factory[
        factory.index("public struct AnchoredSleepSyncPreparer") : factory.index(
            "public enum SleepSyncBatchFactory"
        )
    ]
    assert "forceRepublishAll: plan.forceRepublishAll" in preparer
    reservation = body.index(
        "sleepManifestStore.saveManifestForSync(reservation, validate: validate)"
    )
    journal = body.index(
        "sleepManifestStore.savePendingForSync(pendingTransition, validate: validate)"
    )
    delivery = body.index("deliverPendingSleepTransition(", journal)
    assert reservation < journal < delivery
    # Swift tests own the proof predicates. Here, verify the Mailbox caller
    # requires the evaluator's result for the tracked item before completion.
    completion = body.split("private func deliverPendingSleepTransition(", 1)[1].split(
        "let manifest = try await store.loadManifestForSync(validate: validate)", 1
    )[0]
    structure = SwiftLexer(completion).views().structure
    queued = structure.index(
        "if snapshot.fifo.contains(where: { $0.id == outboxItemID }) {"
    )
    after_queue = swift_block_end(structure, structure.index("}) {", queued) + 3) + 1
    prefix, mailbox_route, route_body = structure[after_queue:].partition(
        "if target.route == .mailbox {"
    )
    assert mailbox_route
    assert not prefix.strip(), (
        "An absent item requires route-specific proof before completion"
    )
    mailbox_guard, direct_route, _ = route_body.partition("} else {")
    assert direct_route
    assert " ".join(mailbox_guard.split()) == (
        "guard pendingTransition.hasFinalizedMailboxProof("
        " try outbox.deliveryState(for: outboxItemID) ) else {"
        " throw CancellationError() }"
    )
    # The shared Direct finalizer validates accepted bytes and receiver scope
    # before persisting the manifest; the foreground reader no longer writes it.
    finalizers = DIRECT_FINALIZERS.read_text()
    helper = finalizers.split("private func commitDirectSleepIfPending(", 1)[1]
    commit = SwiftLexer(helper.split("@discardableResult", 1)[0]).views().structure
    match = commit.index("if matches {")
    retirement = commit.index("let checkRetirement =")
    write = commit.index("sleepStore.saveManifestForSync(")
    assert match < retirement < write
    write_args = commit[write : commit.index("try check()", write)].strip()
    assert write_args == (
        "sleepStore.saveManifestForSync(pending.manifest, validate: checkRetirement)"
    ), "Direct Sleep manifest must use the retirement validator"
    binding = commit[match:retirement]
    assert " ".join(binding.split()) == (
        "if matches { "
        "guard pending.receiverBindingID == descriptor.receiverBindingID, "
        "pending.connectionGeneration == descriptor.receiverGeneration, "
        "pending.manifest.receiverSettingsGeneration == descriptor.receiverGeneration, "
        "pending.rejectedMinimumResetEpoch == nil, "
        "item?.receiverIdentity == descriptor.receiverBindingID else { "
        "throw OutboxDeliveryCoordinatorError.ownershipMismatch }"
    )


def test_ui_describes_one_supported_automatic_sync_scope() -> None:
    content = CONTENT_VIEW.read_text()
    ux_state = UX_STATE.read_text()

    assert "CompanionAutomaticSyncCoveragePresentation" in ux_state
    assert "viewModel.automaticSyncScopeSummary" in content
    assert "iOS decides background timing" in ux_state


def test_active_background_model_has_no_optional_eligibility_gate() -> None:
    source = BACKGROUND_SYNC.read_text()

    assert "BackgroundQuantitySyncStatus" in source
    assert "BackgroundOptionalQuantitySyncStatus" not in source
    assert "skippedNoEligibleSelection" not in source
    assert "optionalQuantityTypeCodesForBackground" not in source
    assert "optionalQuantityStatusForBackgroundSelection" not in source


def test_observed_quantity_state_is_not_an_eligibility_gate() -> None:
    background = BACKGROUND_SYNC.read_text()
    view_model = VIEW_MODEL.read_text()

    assert "QuantityObservationStore" in background
    assert "observedTypeCodes" in background
    assert "OptionalQuantityForegroundValidationStore" not in background
    assert "foregroundConfirmedTypeCodes:" not in background
    assert "optionalQuantitySelectionStore" not in view_model
    assert "optionalQuantitySelectedTypeCodes" not in view_model


def test_public_copy_does_not_claim_every_observer_registration_succeeds() -> None:
    readme = (ROOT / "README.md").read_text()
    architecture = (ROOT / "docs" / "architecture.md").read_text()
    testflight = (ROOT / ".github" / "release" / "testflight-checklist.md").read_text()
    review_notes = (
        ROOT / ".github" / "release" / "app-review-notes-template.md"
    ).read_text()

    assert "Full observer registration" not in readme
    assert (
        "All runtime-available supported sample types are registered"
        not in architecture
    )
    assert (
        "Automatic Sync registers every runtime-available data type" not in testflight
    )
    assert "implemented sync lanes selected by the user" not in review_notes
