import re
import sys
from pathlib import Path

import pytest

from tests.guardrails.mailbox_publication_guard import SwiftLexer, swift_block_end

ROOT = Path(__file__).resolve().parents[2]
VIEW_MODEL = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift"
CORE = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "StepCountSyncBatchFactory.swift"
)
FILE_OUTBOX = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "FileOutbox.swift"
)
FILE_OUTBOX_TESTS = (
    ROOT
    / "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests"
    / "FileOutboxTests.swift"
)
APP = ROOT / "ios/HealthBridgeCompanion/App/HealthBridgeCompanionApp.swift"
AUTOMATIC_SYNC_RUNTIME = (
    ROOT / "ios/HealthBridgeCompanion/App/AutomaticSyncRuntime.swift"
)
BACKGROUND_SYNC = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/BackgroundSync.swift"
)
BACKGROUND_UPLOADER = (
    ROOT / "ios/HealthBridgeCompanion/App/BackgroundURLSessionOutboxUploader.swift"
)
HEALTHKIT_STEPS = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "HealthKitStepCountReader.swift"
)
HEALTHKIT_QUANTITIES = (
    ROOT
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
    / "HealthKitGenericQuantityReader.swift"
)


def test_index_fifo_and_sleep_publication_sync_before_retirement() -> None:
    source = FILE_OUTBOX.read_text()
    helper = source.split("private enum ProtectedSidecar {", 1)[1].split("\n}", 1)[0]
    write = helper.index("handle.write(contentsOf: bytes)")
    sync = helper.index("guard fsync(handle.fileDescriptor) == 0")
    rename = helper.index("guard rename(staged.path, url.path) == 0")
    directory = helper.index("guard fsync(directory) == 0")
    assert write < sync < rename < directory
    for destination in (
        "sequenceURL",
        "fileURL",
        "headerURL",
        "pendingTransitionFileURL",
    ):
        assert f"ProtectedSidecar.replace({destination}," in source
    publish = source.split("private func publishProjectionIndex(", 1)[1].split(
        "\n    }", 1
    )[0]
    assert (
        publish.index("ProtectedSidecar.replace(url,")
        < publish.index("persistManifest(manifest)")
        < publish.index("retireProjectionIndexes(")
    )


def test_sleep_delivery_cannot_report_completion_while_tracked_item_is_queued() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    helper_start = source.index("private func deliverPendingSleepTransition(")
    helper_end = source.index("\n    func syncSupportedQuantityMetrics()", helper_start)
    helper = source[helper_start:helper_end]

    enqueue = helper.index("let enqueueResult = try outbox.enqueueIfAbsent(")
    track = helper.index(
        "try await store.savePendingForSync(trackedTransition, validate: validate)"
    )
    flush = helper.index("upload = try await uploadPendingOutbox(", track)
    # Scan the whole tracking-to-upload interval, excluding earlier accepted
    # recovery. Count every return, and accept false only at the end of its
    # block: a newline can continue the returned expression in Swift.
    structure = SwiftLexer(helper).views().structure
    outcomes = re.finditer(r"\breturn\b(?:\s+(false)\s*\})?", structure[enqueue:flush])
    assert [outcome.group(1) for outcome in outcomes] == ["false", "false"], (
        "queued Sleep must return false"
    )
    # A false exit in some *other* state cannot protect either queued state.
    for predicate in (
        "executionMode == .automatic, case .directHTTP = target.route",
        "snapshot.fifo.first?.id != outboxItemID",
    ):
        start = helper.index(f"\n        if {predicate} {{\n", track, flush)
        end = helper.index("\n        }", start, flush)
        body = [
            line.rstrip()
            for line in structure[start:end].splitlines()[2:]
            if line.strip()
        ]
        assert body[-1] == "            return false"
        assert all(
            line.startswith("            ") and not line.startswith("             ")
            for line in body
        )

    refresh = helper.index("snapshot.fifo = try outbox.pendingItems()", flush)
    held = helper.index(
        "if snapshot.fifo.contains(where: { $0.id == outboxItemID })", refresh
    )
    # Stop at the queued branch's own closing brace, not at the first
    # reference to a route (which could itself be a premature success).
    body_end = helper.index("\n        }", held)
    queued_body = structure[held:body_end]
    assert enqueue < track < refresh < held
    assert "if enqueueResult.wasInserted" in helper[track:held]
    # From the upload through the final queue check, even a recovery/error
    # branch may report only noncompletion.
    pre_fifo = structure[flush:held]
    exits = re.finditer(r"\breturn\b(?:\s+(false)\s*\})?", pre_fifo)
    assert all(exit_.group(1) == "false" for exit_ in exits)
    assert queued_body.splitlines()[0].endswith("outboxItemID }) {")
    assert re.search(r"\breturn\s+false\s*\Z", queued_body), (
        "queued Sleep must return false"
    )
    assert re.findall(r"\breturn\b", queued_body) == ["return"]
    # The foreground Sleep caller fixtures exercise completion after this FIFO
    # gate with independent receipt, journal, and committed-manifest controls.


@pytest.mark.parametrize("queued", [False, True])
@pytest.mark.parametrize("safe", [False, True])
def test_sleep_queue_exit_scan_ignores_trivia_and_rejects_continued_success(
    *,
    queued: bool,
    safe: bool,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    source = VIEW_MODEL.read_text()
    marker = (
        "if snapshot.fifo.contains(where: { $0.id == outboxItemID })"
        if queued
        else "if snapshot.fifo.first?.id != outboxItemID"
    )
    start = source.index(
        marker, source.index("private func deliverPendingSleepTransition(")
    )
    end = source.index("\n        }", start)
    body = source[start:end]
    assert body.count("return false") == 1
    changed = body.replace(
        "return false",
        "// Do not return success until upload.\n            return false"
        if safe
        else "return false\n                || true",
    )
    mutant = tmp_path / "ViewModel.swift"
    _ = mutant.write_text(source[:start] + changed + source[end:])
    monkeypatch.setattr(sys.modules[__name__], "VIEW_MODEL", mutant)
    if safe:
        test_sleep_delivery_cannot_report_completion_while_tracked_item_is_queued()
    else:
        with pytest.raises(AssertionError, match="queued"):
            test_sleep_delivery_cannot_report_completion_while_tracked_item_is_queued()


def test_clear_pending_uploads_uses_durable_intent_and_removes_it_last() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("func clearPendingOutbox()")
    end = source.index("\n    private func resetPrivateSyncStateAndOutbox(", start)
    operation = source[start:end]
    expected_capture = "".join(  # noqa: FLY002
        (
            "let expectedConnectionGeneration = ",
            "settingsStore.receiverSettingsGenerationToken",
        )
    )
    expected_generation = operation.index(expected_capture)
    request = operation.index("try FileOutbox.beginTerminalResetRequest(")
    stop = operation.index("automaticSyncRuntime?.stopAdmission()")
    cancel = operation.index("await self.cancelAndAwaitForegroundPayloadTasks()")
    drain = operation.index("await self.drainTerminalBackgroundPayloadCancellation()")
    exclusive = operation.index("runWithExclusiveDirectOutboxTransfer")
    preparation_generation = operation.index(
        "try self.requireUnchangedConnectionGenerationDuringRecovery("
    )
    commit_generation = operation.index(
        "try self.requireUnchangedConnectionGenerationDuringRecovery(", exclusive
    )
    assert "try self.requireCurrentConnectionGeneration(" not in operation[:request]
    assert "expectedConnectionGeneration" in operation[preparation_generation:exclusive]
    assert "sleepManifestStore?.resetSynchronizationState()" not in operation
    assert (
        expected_generation
        < stop
        < preparation_generation
        < request
        < cancel
        < drain
        < exclusive
        < commit_generation
    )
    perform_start = source.index("private func performClearPendingOutbox()", end)
    perform_end = source.index("\n    func retryPrivateStorage()", perform_start)
    perform = source[perform_start:perform_end]
    assert operation.index("return await self.performClearPendingOutbox()") > (
        commit_generation
    )
    assert perform.index("try resetPrivateSyncStateAndOutbox()") < perform.index(
        "hasPendingPrivateStorageRecovery = false"
    )
    assert "activateAutomaticSyncIfReady()" in operation

    pairing = (ROOT / "docs/pairing.md").read_text(encoding="utf-8")
    durability = (ROOT / "docs/architecture.md").read_text(encoding="utf-8")
    assert (
        pairing.index("stops HealthKit background delivery")
        < pairing.index("revalidates the connection generation")
        < pairing.index("persist the private clear intent")
    )
    assert "Deleting queued uploads first" not in durability
    assert durability.index("connection generation is revalidated") < durability.index(
        "durable clear intent is persisted"
    )

    recovery_start = source.index("private func recoverPendingOutboxClearIfNeeded()")
    recovery_end = source.index(
        "\n    func resumePendingPairingIfNeeded()", recovery_start
    )
    recovery = source[recovery_start:recovery_end]
    assert (
        recovery.index("guard await drainTerminalBackgroundPayloadCancellation()")
        < recovery.index("try resetPrivateSyncStateAndOutbox()")
        < recovery.index("hasPendingPrivateStorageRecovery = false")
    )
    assert "hasPendingPrivateStorageRecovery = false" in recovery
    assert "hasTransientPrivateStorageFailure = false" in recovery

    helper = source[end:perform_start]
    destructive_intent = helper.index("try FileOutbox.beginDestructiveRecovery(")
    invalidate_evidence = helper.index("try acceptedTransferStore.clear()")
    finish = helper.index("try FileOutbox.completeConfirmedTerminalReset(")
    assert destructive_intent < invalidate_evidence < finish
    for required_reset in (
        "try sleepManifestStore.resetSynchronizationState()",
        "try cursorStore.resetAll()",
        "try backgroundSyncStore.resetPendingObserverDirtiness()",
        "coreLaneUploadProofStore.resetAll()",
        "historicalBackfillStateStore.reset()",
    ):
        assert helper.index(required_reset) < destructive_intent

    outbox = FILE_OUTBOX.read_text(encoding="utf-8")
    completion = outbox.index("public static func completeConfirmedTerminalReset(")
    cleanup = outbox.index("private static func completeDestructiveRecovery(")
    assert "try completeDestructiveRecovery(" in outbox[completion:cleanup]
    cleanup_end = outbox.index("public init(directory:", cleanup)
    cleanup_body = outbox[cleanup:cleanup_end]
    assert (
        cleanup_body.index("where child.lastPathComponent != clearIntentFilename")
        < cleanup_body.index("try fileManager.removeItem(at: child)")
        < cleanup_body.index("try outbox.finishClearIntent()")
    )


def test_private_storage_preflight_precedes_bootstrap_activation_and_fifo_flush() -> (
    None
):
    source = VIEW_MODEL.read_text(encoding="utf-8")
    bootstrap_start = source.index("private func performBootstrap()")
    bootstrap_end = source.index(
        "\n    private func recoverPendingOutboxClearIfNeeded", bootstrap_start
    )
    bootstrap = source[bootstrap_start:bootstrap_end]
    assert bootstrap.index("runWithExclusiveDirectOutboxTransfer") < bootstrap.index(
        "preparePrivateStorageForUploadAdmission()"
    )
    assert bootstrap.index(
        "preparePrivateStorageForUploadAdmission()"
    ) < bootstrap.index("activateAutomaticSyncIfReady()")

    ready_start = source.index("private var automaticSyncEnablePrerequisitesReady")
    ready_end = source.index("\n    var canSaveReceiverSettings", ready_start)
    assert "privateStorageAdmissionReady" in source[ready_start:ready_end]


def test_rejected_sleep_epoch_recovery_is_durable_before_fifo_retirement() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    core = FILE_OUTBOX.read_text(encoding="utf-8")
    recovery_start = core.index("public enum SleepBaselineRejectionRecovery")
    recovery_end = core.index(
        "\npublic enum KeychainReceiverTokenStoreError", recovery_start
    )
    recovery = core[recovery_start:recovery_end]
    save = recovery.index(
        "await manifestStore.savePendingForSync(rejected, validate: check)"
    )
    reserve = recovery.index("epochStore.reserveEpoch")
    retire = recovery.index("outbox.invalidateSleep(item, matching: rejected)")
    reset = recovery.index("manifestStore.resetSynchronizationState()")
    assert save < reserve < retire < reset

    view_recovery_start = source.index("private func recoverRejectedSleepBaseline(")
    view_recovery_end = source.index(
        "\n    private func uploadPendingOutbox(", view_recovery_start
    )
    assert (
        "SleepBaselineRejectionRecovery.recover("
        in source[view_recovery_start:view_recovery_end]
    )

    flush_start = source.index("private func flushPendingOutbox(")
    flush_end = source.index("\n    func clearPendingOutbox()", flush_start)
    assert "RejectedSleepBaselineOutboxItem" in source[flush_start:flush_end]


def test_background_sleep_conflict_body_is_recovered_before_task_finalization() -> None:
    uploader = BACKGROUND_UPLOADER.read_text(encoding="utf-8")
    assert "URLSessionDataDelegate" in uploader
    assert "didReceive data: Data" in uploader
    completion_start = uploader.index("didCompleteWithError error: Error?")
    completion_end = uploader.index("urlSessionDidFinishEvents", completion_start)
    completion = uploader[completion_start:completion_end]
    take_body = completion.index("takeResponseBody(for: taskID)")
    current_task_start = completion.index("Task { @MainActor")
    current_task = completion[current_task_start:]
    finish = current_task.index("self.finishCompletedUpload(")
    barrier = current_task.index("await completionBarrier.complete(taskID)")
    parse = completion.index("let completion = BackgroundUploadTaskCompletion(")
    policy = CORE.with_name("BackgroundOutboxUpload.swift").read_text(encoding="utf-8")
    initializer = policy.split("public struct BackgroundUploadTaskCompletion:", 1)[
        1
    ].split("\n}", 1)[0]
    assert "ReceiverClient.batchResponse(" in initializer
    assert "case .sleepConflict(let floor):" in initializer
    assert "verifiedSleepFloor = floor" in initializer
    assert "responseBody: responseBody" in completion[parse:current_task_start]
    persist = completion.index("taskOwnershipStore.recordCompletion(")
    helper_start = completion.index("private func finishCompletedUpload(")
    helper = completion[helper_start:]
    recover = helper.index("SleepBaselineRejectionRecovery.recover(")
    assert take_body < parse < persist < current_task_start
    assert finish < barrier
    assert recover >= 0


def test_transient_installation_identity_and_bootstrap_failures_are_retryable() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert "private let pairingStateStore: ReceiverPairingStateStore" in source
    assert "private var sleepSourceKey: String?" in source
    preflight_start = source.index(
        "private func preparePrivateStorageForUploadAdmission()"
    )
    preflight_end = source.index(
        "\n    private func recoverRejectedSleepBaseline", preflight_start
    )
    preflight = source[preflight_start:preflight_end]
    assert "pairingStateStore.loadOrCreateInstallationID()" in preflight

    app_source = Path(
        "ios/HealthBridgeCompanion/App/HealthBridgeCompanionApp.swift"
    ).read_text(encoding="utf-8")
    active_start = app_source.index("if newPhase == .active")
    active_end = app_source.index("} else {", active_start)
    assert "await applicationRuntime.bootstrap()" in app_source[active_start:active_end]


def test_nil_item_is_reconciled_by_exact_payload_before_migration() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func matchingPendingSleepOutboxItems(")
    end = source.index(
        "\n    private func preparePrivateStorageForUploadAdmission", start
    )
    reconcile = source[start:end]
    assert reconcile.index("SleepSyncValueWork.run") < reconcile.index(
        "Data(contentsOf: item.fileURL)"
    )
    assert "Data(contentsOf: item.fileURL) == pendingTransition.payload" in reconcile
    admission_end = source.index("private func recoverRejectedSleepBaseline", end)
    admission = source[end:admission_end]
    match = admission.index("await matchingPendingSleepOutboxItems")
    recheck = admission.index("try validate()", match)
    assign = admission.index("assigningOutboxItemID(item.id)", recheck)
    migration = admission.index("requiresInstallationSourceMigration", assign)
    assert match < recheck < assign < migration


def test_private_store_retry_recovery_and_manifest_probe_are_explicit() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert "private var outbox: FileOutbox?" in source
    assert "private var sleepManifestStore: SleepSyncManifestStoring?" in source
    assert "retryPrivateStoreInitialization()" in source
    assert "FileOutbox.beginDestructiveRecovery" in source
    assert "FileOutbox.completeConfirmedTerminalReset" in source

    probe_start = source.index("private static func sleepStorageMayNeedRecovery(")
    probe_end = source.index(
        "\n    private func refreshPendingOutboxCount()", probe_start
    )
    probe = source[probe_start:probe_end]
    assert "store?.recoveryMayBeNeeded ?? true" in probe
    preflight_start = source.index(
        "private func preparePrivateStorageForUploadAdmission"
    )
    preflight_end = source.index(
        "private func recoverRejectedSleepBaseline", preflight_start
    )
    preflight = source[preflight_start:preflight_end]
    header_read = preflight.index("await sleepManifestStore.loadHeaderForSync")
    legacy_ack = preflight.index(
        "outbox.acceptedFinalizationHold()?.reason == .proofMissing"
    )
    manifest_read = preflight.index("await sleepManifestStore.loadManifestForSync")
    assert preflight.count("await sleepManifestStore.loadManifestForSync") == 1
    pending_read = preflight.index("await sleepManifestStore.loadPendingForSync")
    hold = preflight.index(
        "if try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {"
    )
    hold_end = preflight.index("\n        }", hold)
    assert preflight[hold:hold_end].splitlines()[1:] == [
        "            privateStorageAdmissionReady = true",
        "            refreshPendingOutboxCount()",
        "            return",
    ]
    ready = preflight.index("privateStorageAdmissionReady = true", hold_end)
    assert header_read < pending_read < legacy_ack < manifest_read
    assert manifest_read < hold < hold_end < ready

    refresh_start = source.index("private func refreshPendingOutboxCount()")
    refresh_end = source.index(
        "\n    private static func receiverSettingsAreComplete", refresh_start
    )
    refresh = source[refresh_start:refresh_end]
    assert "outbox = nil" in refresh
    assert "hasPendingOutboxDeletion = true" in refresh


def test_destructive_intent_is_persisted_only_after_transfer_cancellation() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("func clearPendingOutbox()")
    end = source.index("\n    private func resetPrivateSyncStateAndOutbox(", start)
    operation = source[start:end]
    exclusive = operation.index("runWithExclusiveDirectOutboxTransfer")
    cancel_foreground = operation.index("cancelAndAwaitForegroundPayloadTasks")
    terminal_request = operation.index("beginTerminalResetRequest")
    drain = operation.index("await self.drainTerminalBackgroundPayloadCancellation()")
    clear = operation.index("return await self.performClearPendingOutbox()")
    assert terminal_request < cancel_foreground < drain < exclusive < clear
    assert "beginDestructiveRecovery" not in operation
    perform_start = source.index("private func performClearPendingOutbox()", start)
    perform_end = source.index("\n    func retryPrivateStorage()", perform_start)
    perform = source[perform_start:perform_end]
    assert "try resetPrivateSyncStateAndOutbox()" in perform
    reset = source[end:perform_start]
    assert reset.index("try cursorStore.resetAll()") < reset.index(
        "try FileOutbox.beginDestructiveRecovery("
    )


def test_bootstrap_single_flight_keeps_attempt_identity() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assert "private var bootstrapAttemptID: UUID?" in source
    bootstrap_start = source.index("func bootstrap()")
    bootstrap_end = source.index(
        "\n    private func performBootstrap()", bootstrap_start
    )
    bootstrap = source[bootstrap_start:bootstrap_end]
    assert "guard bootstrapAttemptID == attemptID else { return }" in bootstrap
    assert "bootstrapWaiters[waiterID] = continuation" in bootstrap
    assert "cancelBootstrapWaiter(waiterID, attemptID: attemptID)" in bootstrap
    assert "let attemptTask: Task<Void, Never>" in bootstrap
    assert "if attemptTask.isCancelled," in bootstrap
    assert "!Task.isCancelled," in bootstrap
    assert "capturedRetryGeneration == bootstrapRetryGeneration" in bootstrap
    assert "await attemptTask.value" in bootstrap

    perform_start = source.index("private func performBootstrap()")
    perform_end = source.index(
        "\n    func resumePendingPairingIfNeeded()", perform_start
    )
    perform = source[perform_start:perform_end]
    preflight = perform.index("runWithExclusiveDirectOutboxTransfer")
    post_preflight_cancel = perform.index(
        "guard !Task.isCancelled else { return }", preflight
    )
    activate = perform.index("activateAutomaticSyncIfReady()")
    assert preflight < post_preflight_cancel < activate

    clear_start = source.index("func clearPendingOutbox()")
    clear_end = source.index(
        "\n    private func performClearPendingOutbox", clear_start
    )
    clear = source[clear_start:clear_end]
    assert "bootstrapTask = nil" not in clear
    assert "await retryBootstrapAfterRecoveryIfNeeded()" in clear


def test_missing_outbox_and_unreadable_sleep_journal_fail_closed_and_stay_visible() -> (
    None
):
    source = VIEW_MODEL.read_text(encoding="utf-8")
    upload_start = source.index("private func uploadPayloadsWithOutbox(")
    upload_end = source.index("\n    private func enqueuePayloads(", upload_start)
    upload = source[upload_start:upload_end]
    assert "guard let outbox else" in upload
    assert "let initialItemIDs = Set(try outbox.pendingItems().map(\\.id))" in upload

    refresh_start = source.index("private func refreshPendingOutboxCount()")
    refresh_end = source.index(
        "\n    private static func receiverSettingsAreComplete", refresh_start
    )
    refresh = source[refresh_start:refresh_end]
    assert "sleepStorageMayNeedRecovery()" in refresh
    probe_start = source.index("private static func sleepStorageMayNeedRecovery(")
    assert "store?.recoveryMayBeNeeded ?? true" in source[probe_start:refresh_start]
    core = FILE_OUTBOX.read_text(encoding="utf-8")
    hint_start = core.index("public var recoveryMayBeNeeded: Bool")
    hint_end = core.index("@MainActor", hint_start)
    hint = core[hint_start:hint_end]
    assert "try? revisions()" in hint
    assert "else { return true }" in hint


def test_core_anchored_lanes_bind_durable_payloads_to_cursor_checkpoints() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    method_ranges = (
        ("func syncRecentStepCounts(", "func syncDailyActivityAggregates("),
        ("func syncDailyActivityAggregates(", "func syncRecentWorkouts("),
        ("func syncRecentWorkouts(", "func syncAnchoredWorkoutChanges("),
        ("func syncAnchoredWorkoutChanges(", "func syncRecentSleepSessions("),
    )
    for start_marker, end_marker in method_ranges:
        start = source.index(start_marker)
        end = source.index(end_marker, start)
        body = source[start:end]
        checkpoint = body.index("FileOutboxCursorCheckpoint(")
        enqueue = body.index("cursorCheckpoint: cursorCheckpoint", checkpoint)
        assert checkpoint < enqueue
        writes = re.finditer(
            r"cursorStore\.saveCursorValue\((.*?)\n\s*\)", body[enqueue:], re.DOTALL
        )
        expected = (
            ["MailboxStepsProjectionTurn.cursorKind"]
            if start_marker == "func syncRecentStepCounts("
            else []
        )
        assert [
            match[1].rpartition("cursorKind:")[2].strip() for match in writes
        ] == expected
        assert body[enqueue:].count("cursorStore.saveCursorValue(") == len(expected)
        assert "acknowledgeCursorCheckpoint(" not in body[enqueue:]

    behavior_tests = FILE_OUTBOX_TESTS.read_text(encoding="utf-8")
    assert (
        "testDirectAcknowledgmentsSurviveRelaunchAndFinalizeCursorAfterWholeSequence"
        in behavior_tests
    )


def test_failed_bootstrap_can_retry_after_clear_and_background_sync_reactivates() -> (
    None
):
    source = VIEW_MODEL.read_text(encoding="utf-8")
    bootstrap_start = source.index("func bootstrap()")
    bootstrap_end = source.index(
        "\n    private func performBootstrap()", bootstrap_start
    )
    bootstrap = source[bootstrap_start:bootstrap_end]
    assert "bootstrapTask = nil" in bootstrap

    clear_start = source.index("func clearPendingOutbox()")
    clear_end = source.index("\n    func bootstrap()", clear_start)
    clear = source[clear_start:clear_end]
    assert "activateAutomaticSyncIfReady()" in clear


def test_round_one_sleep_state_is_migrated_before_pending_replay() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    sync_start = source.index("func syncRecentSleepSessions(")
    replay = source.index("deliverPendingSleepTransition(", sync_start)
    migration = source.index("requiresInstallationSourceMigration(", sync_start)
    assert migration < replay


def test_sleep_journal_is_visible_and_generation_is_rechecked_after_healthkit() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    content = (
        ROOT / "ios/HealthBridgeCompanion/App/ConnectionSettingsView.swift"
    ).read_text(encoding="utf-8")
    sync_start = source.index("func syncRecentSleepSessions(")
    read = source.index(
        "try await HealthKitSleepReader().readAnchoredSleepChanges(", sync_start
    )
    recheck = source.index(
        "try requireCurrentConnectionGeneration(currentReceiverGeneration)", read
    )
    prefix = "try await sleepManifestStore."
    journal = source.index(
        f"{prefix}savePendingForSync(pendingTransition, validate: validate)",
        recheck,
    )
    assert read < recheck < journal
    assert "viewModel.hasPendingSleepTransition" in content
    assert "viewModel.hasPendingOutboxDeletion" in content


def test_sleep_epoch_conflict_reports_floor_and_reserves_above_it() -> None:
    receiver = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ReceiverClient.swift"
    ).read_text(encoding="utf-8")
    view_model = VIEW_MODEL.read_text(encoding="utf-8")
    server = Path("src/health_bridge/receiver/server.py").read_text(encoding="utf-8")

    assert '"sleep_baseline_reset_epoch_conflict"' in server
    assert '"minimum_reset_epoch"' in server
    assert "sleepBaselineResetEpochConflict" in receiver
    assert "catch let conflict as RejectedSleepBaselineOutboxItem" in view_model
    assert "sleepResetEpochStore.reserveEpoch(" in view_model


def test_sleep_baseline_uses_installation_source_and_ordered_epoch() -> None:
    view_model = VIEW_MODEL.read_text(encoding="utf-8")
    core = CORE.read_text(encoding="utf-8")
    assert '"apple_health.phone.\\($0.lowercased())"' in view_model
    assert "sleepResetEpochStore.reserveEpoch(" in view_model
    assert 'let resetCursorValue = "v2:\\(resolvedResetEpoch)"' in core
    assert "phone(sourceKey: resolvedSourceKey)" in core


def test_non_sleep_progress_is_receiver_scoped_and_fail_closed() -> None:
    view_model = VIEW_MODEL.read_text(encoding="utf-8")
    file_outbox = FILE_OUTBOX.read_text(encoding="utf-8")

    assert 'versionedKeyPrefix = "receiver_binding_v1#"' in file_outbox
    assert (
        "\\(versionedKeyPrefix)\\(receiverBindingID)#\\(sourceKey)#\\(cursorKind)"
        in file_outbox
    )
    assert (
        'versionedKeyPrefix = "coreLaneUploadedRecords.receiver_binding_v1"'
        in file_outbox
    )
    assert (
        "\\(versionedKeyPrefix).\\(receiverBindingID).\\(lane.rawValue)" in file_outbox
    )
    for call in ("cursorStore.cursorValue(", "cursorStore.saveCursorValue("):
        start = 0
        while (index := view_model.find(call, start)) >= 0:
            assert "receiverBindingID:" in view_model[index : index + 260]
            start = index + len(call)
    assert "hasUploadedRecords(lane: .steps)" not in view_model
    assert "hasUploadedRecords(lane: .workouts)" not in view_model
    assert "markUploadedRecords(lane: .steps)" not in view_model
    assert "markUploadedRecords(lane: .workouts)" not in view_model


def test_private_storage_preflight_retries_atomic_connection_and_cursor_store() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index("private func retryPrivateStoreInitialization()")
    end = source.index("private func matchingPendingSleepOutboxItems", start)
    preflight = source[start:end]

    assert preflight.index("ensureAtomicConnectionRecord()") < preflight.index(
        "migrateLegacyHashedReceiverIdentities"
    )
    assert "cursorStore = try FileSyncCursorStore" in preflight
    assert "try cursorStore.validateReadableAndWritable()" in preflight
    assert "hasPendingPrivateStorageRecovery = true" in preflight
    assert (
        "ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error)"
        in preflight
    )
    assert "ReceiverOutboxAdmissionPolicy.isReady(" in preflight
    assert "outboxIdentityMigrationReady = false" in preflight


def test_pairing_entry_points_stay_closed_until_private_recovery_completes() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    import_start = source.index("var canImportPairingText: Bool")
    import_end = source.index("var canRedeemManualPairing: Bool", import_start)
    redeem_end = source.index("var canSyncStepCounts: Bool", import_end)

    for block in (source[import_start:import_end], source[import_end:redeem_end]):
        assert "!hasPendingPrivateStorageRecovery" in block
        assert "privateStorageAdmissionReady" in block

    resume_start = source.index("private func performResumePendingPairingIfNeeded()")
    resume_end = source.index("func cancelPendingPairing() async", resume_start)
    resume = source[resume_start:resume_end]
    assert "!hasPendingPrivateStorageRecovery" in resume
    assert "outboxIdentityMigrationReady" in resume

    cold_url_start = source.index("func importPairingURL(_ url: URL) async")
    cold_url_end = source.index("private func performImportPairingURL", cold_url_start)
    cold_url = source[cold_url_start:cold_url_end]
    pending_match = cold_url.index("pairingCoordinator.pendingPairingMatches")
    decision = cold_url.index("ReceiverIncomingPairingPolicy.decision(")
    reject_different = cold_url.index("case .rejectDifferentPending:")
    resume_matching = cold_url.index("case .resumeMatchingPending:")
    bootstrap_wait = cold_url.index("await bootstrap()", resume_matching)
    tracked_operation = cold_url.index("await runTrackedPairingOperation {")
    assert (
        pending_match
        < decision
        < reject_different
        < resume_matching
        < bootstrap_wait
        < tracked_operation
    )

    for name, end_marker in (
        ("private func performImportPairingText()", "func importPairingURL("),
        ("private func performImportPairingURL(", "func redeemManualPairing()"),
        (
            "private func performRedeemManualPairing()",
            "private func applyPairingMaterial(",
        ),
    ):
        start = source.index(name)
        block = source[start : source.index(end_marker, start)]
        assert "privateStorageAdmissionReady" in block
        assert "!hasPendingPrivateStorageRecovery" in block


def test_destructive_recovery_resets_all_progress_and_unreadable_connection() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    helper_start = source.index("private func resetPrivateSyncStateAndOutbox(")
    helper_end = source.index(
        "\n    private func performClearPendingOutbox(", helper_start
    )
    reset = source[helper_start:helper_end]
    recovery_start = source.index("func clearPendingOutbox() async")
    recovery = source[recovery_start:helper_start]
    clear_start = helper_end
    clear_end = source.index("\n    func bootstrap()", clear_start)
    clear = source[clear_start:clear_end]

    assert "connectionTerminalBarrier.performRecovery(" in recovery
    assert "drainBackgroundPayloads:" in recovery
    assert "await self.drainTerminalBackgroundPayloadCancellation()" in recovery
    assert "try resetPrivateSyncStateAndOutbox()" in clear
    assert "try settingsStore.resolveTerminalCancellationForPrivateReset()" in reset
    assert "try pairingStateStore.resetPrivatePairingState()" in reset
    assert "hasPendingPairing = false" in reset
    assert "try cursorStore.resetAll()" in reset
    assert "coreLaneUploadProofStore.resetAll()" in reset
    assert "historicalBackfillStateStore.reset()" in reset
    assert "settingsStore.resetInvalidConnectionRecord()" in reset


def test_transient_private_storage_failure_is_retryable_not_destructive() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    content_view = (
        ROOT / "ios/HealthBridgeCompanion/App/ConnectionSettingsView.swift"
    ).read_text(encoding="utf-8")

    assert (
        "ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error)"
        in source
    )
    assert "catch FileSyncCursorStoreError.invalidData" in source
    assert "hasTransientPrivateStorageFailure = true" in source
    retry_start = content_view.index("if viewModel.hasTransientPrivateStorageFailure {")
    mailbox_condition = "if (viewModel.usesMailboxTransport"
    retry_end = content_view.index(
        f"{mailbox_condition} && viewModel.mailboxKeyDiagnosticState == .lost)",
        retry_start,
    )
    retry = content_view[retry_start:retry_end]
    assert "await viewModel.retryPrivateStorage()" in retry
    assert "role: .destructive" not in retry
    reset_end = content_view.index(
        "if viewModel.mailboxKeyDiagnosticState == .lost", retry_end
    )
    assert "hasTransientPrivateStorageFailure" not in content_view[retry_end:reset_end]


def _grant_body(source: str, name: str) -> str:
    structure = SwiftLexer(source).views().structure
    start = structure.index(f"private func {name}() async")
    opening = structure.index("{", start)
    return source[opening + 1 : swift_block_end(structure, opening)]


def _assert_exit_retry(body: str) -> None:
    structure = SwiftLexer(body).views().structure
    retries = list(
        re.finditer(
            r"\bdefer\s*\{\s*scheduleRetry\s*\(\s*scope\s*:\s*scope\s*\)\s*\}",
            structure,
        )
    )
    assert len(retries) == 1
    prefix = structure[: retries[0].start()]
    assert prefix.count("{") == prefix.count("}"), "Retry must cover the grant"
    assert "#if" not in prefix
    assert retries[0].end() < structure.index("engine.requestRun(")


@pytest.mark.parametrize("grant", ["refreshGrant", "processingGrant"])
@pytest.mark.parametrize(
    "replacement",
    [
        "",
        "// RETRY",
        "/* RETRY */",
        'let text = "RETRY"',
        "if false { RETRY }",
        "#if false\nRETRY\n#endif",
    ],
)
def test_grant_guard_rejects_missing_exit_retry(grant: str, replacement: str) -> None:
    runtime = AUTOMATIC_SYNC_RUNTIME.read_text()
    body = _grant_body(runtime, grant)
    retry = "defer { scheduleRetry(scope: scope) }"
    mutated = runtime.replace(
        body, body.replace(retry, replacement.replace("RETRY", retry))
    )
    assert mutated != runtime
    with pytest.raises(AssertionError):
        _assert_exit_retry(_grant_body(mutated, grant))


def test_bg_task_cancellation_propagates_to_bootstrap_and_sync_children() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    app = APP.read_text(encoding="utf-8")
    runtime = AUTOMATIC_SYNC_RUNTIME.read_text(encoding="utf-8")
    background_sync = BACKGROUND_SYNC.read_text(encoding="utf-8")
    bootstrap_start = source.index("func bootstrap() async")
    bootstrap_end = source.index("private func performBootstrap()", bootstrap_start)
    bootstrap = source[bootstrap_start:bootstrap_end]
    sync_start = source.index("private func ownBackgroundRefreshOpportunity(")
    sync_end = source.index(
        "private func recordUnavailableAutomaticSyncDiagnostic(", sync_start
    )
    sync = source[sync_start:sync_end]

    assert "withTaskCancellationHandler" in bootstrap
    assert "cancelBootstrapWaiter" in bootstrap
    assert "bootstrapTask?.cancel()" in bootstrap
    assert "withTaskCancellationHandler" in sync
    assert "task.cancel()" in sync
    request_start = background_sync.index(
        "public func requestRun(\n        reason: AutomaticSyncReason"
    )
    request_end = background_sync.index(
        "public func requestRunWithoutWaiting(", request_start
    )
    request = background_sync[request_start:request_end]
    assert "withTaskCancellationHandler" in request
    assert "request.task.cancel()" in request
    handler = _grant_body(runtime, "refreshGrant")
    processing = _grant_body(runtime, "processingGrant")
    _assert_exit_retry(handler)
    _assert_exit_retry(processing)
    assert processing.index("noteProcessingRequestConsumed()") < processing.index(
        "defer {"
    )
    assert "reason: .directProcessing" in processing
    assert "engine.requestRun(" in handler
    assert "bootstrapBeforeRun: true" in handler
    assert handler.index("platform.scheduleRefresh(viewModel)") < handler.index(
        "engine.requestRun("
    )
    assert handler.count("platform.scheduleRefresh(viewModel)") == 1
    assert re.search(
        str.join(
            "",
            (
                r"try\? await engine\.requestRun\(\s*",
                r"reason: \.scheduledRefresh,\s*bootstrapBeforeRun: true\s*\)\s*",
            ),
        ),
        handler,
    )
    platform_start = runtime.index("struct Platform {")
    schedule_start = runtime.index("var scheduleRefresh:", platform_start)
    schedule_end = runtime.index("var cancelRefresh:", schedule_start)
    schedule_default = runtime[schedule_start:schedule_end].strip()
    assert re.fullmatch(
        str.join(
            "",
            (
                r"var scheduleRefresh: \(HealthBridgeCompanionViewModel\) -> Void ",
                r"= \{\s*",
                r"BackgroundRefreshScheduler\.scheduleNextRefreshIfNeeded",
                r"\(viewModel: \$0\)\s*\}",
            ),
        ),
        schedule_default,
    )
    init_start = runtime.index("init(viewModel:")
    initializer = runtime[
        init_start : runtime.index("func prepareForBackgroundLaunch()", init_start)
    ]
    assert "platform: Platform? = nil" in initializer
    assert "self.platform = platform ?? Platform()" in initializer
    background_task = app[app.index(".backgroundTask(") :]
    # Executable cancellation-boundary tests cover the shared lifecycle owner.
    # SwiftUI must await that owner rather than returning before its finalizer.
    assert "await applicationRuntime.handleBackgroundRefresh()" in background_task
    assert "guard !Task.isCancelled" not in background_task
    assert re.search(
        str.join(
            "",
            (
                r"\.backgroundTask\(\.appRefresh\(HealthBridgeBackgroundSync",
                r"\.appRefreshIdentifier\)\) \{\s*",
                r"await applicationRuntime\.handleBackgroundRefresh\(\)\s*\}",
            ),
        ),
        background_task,
    )
    assert re.search(
        str.join(
            "",
            (
                r"func handleBackgroundRefresh\(\) async \{\s*",
                r"await automaticSyncRuntime\.handleBackgroundRefresh\(\)\s*\}",
            ),
        ),
        app,
    )
    lifecycle_start = source.index("private func performBackgroundRefreshSync(")
    lifecycle = source[
        lifecycle_start : source.index(
            "private func finalizeBackgroundRefresh(", lifecycle_start
        )
    ]
    assert "await finalization.run" in lifecycle
    assert "await self.finalizeBackgroundRefresh(" in lifecycle


def test_healthkit_queries_and_exclusive_gate_are_cancellation_aware() -> None:
    steps = HEALTHKIT_STEPS.read_text(encoding="utf-8")
    quantities = HEALTHKIT_QUANTITIES.read_text(encoding="utf-8")
    gate = FILE_OUTBOX.read_text(encoding="utf-8")

    assert "executeCancellableHealthKitQuery" in steps
    assert "healthStore.stop(query)" in steps
    assert steps.count("healthStore.execute(query)") == 1
    assert "withCheckedThrowingContinuation" not in quantities
    assert "public func acquire() async throws" in gate
    assert "cancelWaiter" in gate
