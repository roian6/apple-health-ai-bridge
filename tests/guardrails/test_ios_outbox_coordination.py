from pathlib import Path

from tests.guardrails.mailbox_publication_effect_contract import swift_tokens
from tests.guardrails.mailbox_publication_guard import SwiftLexer
from tests.guardrails.viewmodel_sources import VMSource

VIEW_MODEL = Path("ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift")
UPLOADER = Path(
    "ios/HealthBridgeCompanion/App/BackgroundURLSessionOutboxUploader.swift"
)
BACKGROUND_UPLOAD = Path(
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/BackgroundOutboxUpload.swift"
)
FILE_OUTBOX = Path(
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/FileOutbox.swift"
)


def test_direct_sync_takes_exclusive_outbox_handoff_before_uploading() -> None:
    text = VMSource(VIEW_MODEL).read_text()

    for required in (
        "internal let directOutboxTransferGate = AsyncExclusiveAccessGate()",
        "directOutboxTransferRequestCount += 1",
        "await directOutboxTransferGate.acquire()",
        "await cancelBackgroundOutboxSchedulingIfNeeded()",
        "await BackgroundURLSessionOutboxUploader.shared.cancelPendingUploads()",
        "await directOutboxTransferGate.release()",
        "directOutboxTransferRequestCount == 0",
        "return await self.performClearPendingOutbox()",
        "await self.performSendConnectionTestBatch()",
    ):
        assert required in text


def test_connection_test_revalidates_receiver_after_exclusive_handoff() -> None:
    text = VMSource(VIEW_MODEL).read_text()
    start = text.index("private func performSendConnectionTestBatch() async")
    end = text.index("func syncRecentStepCounts(", start)
    body = text[start:end]

    readiness = body.index("guard canSendConnectionTest, !Task.isCancelled")
    upload = body.index("await uploadPayloadsWithOutbox(")
    assert readiness < upload


def test_background_event_completion_waits_for_persistent_finalization() -> None:
    text = UPLOADER.read_text()

    required_fragments = (
        "BackgroundEventFinalizationCoordinator<Int>()",
        "eventFinalizationCoordinator.begin(taskID)",
        "finalizationCoordinator.complete(taskID)",
        "eventFinalizationCoordinator.markEventsFinished()",
        "eventFinalizationCoordinator.setCompletionHandler {",
    )
    for fragment in required_fragments:
        assert fragment in text

    # A deferred refill must never hold the system wake open for network work.
    handler = text.split("eventFinalizationCoordinator.setCompletionHandler {", 1)[1]
    handler = handler.split("_ = session", 1)[0]
    assert (
        handler.index("completionHandler()")
        < handler.index("self.refillGeneration == generation")
        < handler.index(
            "await self.scheduleNextDirectUploadIfPossible(generation: generation)"
        )
    )


def test_build3_background_tasks_cancel_before_bootstrap() -> None:
    uploader = UPLOADER.read_text()
    view_model = VMSource(VIEW_MODEL).read_text()

    for fragment in (
        "HealthBridgeAppIdentity.legacyBackgroundUploadSessionIdentifiers",
        "legacyCancellationSession",
        "cancelInheritedLegacyUploads()",
        "legacyCancellationBarrier",
        "legacyEventFinalizationCoordinator",
    ):
        assert fragment in uploader

    bootstrap_start = view_model.index("private func performBootstrap() async")
    bootstrap_end = view_model.index(
        "private func recoverPendingOutboxClearIfNeeded()", bootstrap_start
    )
    bootstrap = view_model[bootstrap_start:bootstrap_end]
    cancel = bootstrap.index("cancelInheritedLegacyUploads()")
    resume = bootstrap.index("await resumePendingPairingIfNeeded()")
    assert cancel < resume


def test_background_completion_requires_exact_atomic_receiver_binding() -> None:
    uploader = UPLOADER.read_text()
    start = uploader.index("private func finishCompletedUpload(")
    end = uploader.index("private func appendResponseData", start)
    finish = uploader[start:end]

    # Legacy receipts may hold a file before the snapshot is unwrapped.
    # Credit still requires both an atomic snapshot and matching request proof.
    structure = SwiftLexer(finish).views().structure
    snapshot = structure.index(
        "let authority = try settingsStore.directUploadSnapshot()"
    )
    hold = structure.index("if completion.isUnboundAcceptance")
    proof = structure.index(
        "guard let authority, completion.matches(descriptor, authority: authority)"
    )
    assert structure[proof:].splitlines()[0].endswith("else { return .stale }")
    assert snapshot < hold < structure.index("return nil", hold) < proof
    assert proof < structure.index("DirectUploadFinalizer.finishForSync(")

    for fragment in (
        "guard try settingsStore.directUploadSnapshot() == authority",
        "currentReceiverGeneration: authority.generation",
        "currentReceiverBindingID: authority.binding",
    ):
        assert fragment in finish

    core = BACKGROUND_UPLOAD.read_text()
    owner_start = core.index("public enum DirectUploadFinalizer")
    finalizer_start = core.index("public static func finish(", owner_start)
    finalizer_end = core.index(
        "public struct BackgroundUploadTaskOwnership", finalizer_start
    )
    finalizer = core[finalizer_start:finalizer_end]
    generation_check = "descriptor.receiverGeneration == currentReceiverGeneration"
    binding_check = "descriptor.receiverBindingID == currentReceiverBindingID"
    stale_result = "return .stale"
    retire = "try retire(descriptor.itemID, descriptor.receiverBindingID)"
    for fragment in (generation_check, binding_check, stale_result, retire):
        assert fragment in finalizer
    assert finalizer.index(generation_check) < finalizer.index(stale_result)
    assert finalizer.index(binding_check) < finalizer.index(stale_result)
    assert finalizer.index(stale_result) < finalizer.index(retire)
    async_join = core[owner_start:finalizer_start]
    assert "let outcome = finish(" in async_join
    assert async_join.index("try validate()") < async_join.index(
        "try await recoverSleepBaseline("
    )
    async_retire = "try await retire(descriptor.itemID, descriptor.receiverBindingID)"
    assert f"try validate()\n            {async_retire}" in async_join
    assert f"{async_retire}\n            try validate()" in async_join

    outbox = FILE_OUTBOX.read_text()
    accepted_start = outbox.index("public func recordDirectUploadAccepted(")
    accepted_end = outbox.index(
        "public func directFinalizationRecordReady(", accepted_start
    )
    accepted = outbox[accepted_start:accepted_end]
    transaction_owner = swift_tokens("""
        guard transaction.entries.allSatisfy({
            $0.receiverIdentity == receiverIdentity
        }), transaction.cursorCheckpoint?.receiverIdentity == receiverIdentity
            || transaction.cursorCheckpoint == nil else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        let isNewAcceptance = !transaction.directAcknowledgedIDs.contains(itemID)
    """)
    accepted_code = swift_tokens(SwiftLexer(accepted).views().structure)
    assert transaction_owner in accepted_code, (
        "Direct ACK must require matching transaction entries and checkpoint owner"
    )
    assert "item.receiverIdentity == receiverIdentity" in accepted


def test_background_task_ownership_is_durable_from_resume_through_reconciliation() -> (
    None
):
    uploader = UPLOADER.read_text()

    schedule_start = uploader.index("func schedulePendingUploads(")
    schedule_end = uploader.index("func cancelPendingUploads()", schedule_start)
    schedule = uploader[schedule_start:schedule_end]
    ledger_begin = schedule.index("try taskOwnershipStore.begin(")
    lease = schedule.index("leasedTaskIDs.insert(")
    assert uploader.count("eventFinalizationCoordinator.begin(") == 1
    assert "eventFinalizationCoordinator.begin(taskID)" in uploader
    resume = schedule.index("task.resume()")
    assert ledger_begin < lease < resume

    cancel_start = uploader.index("private func performPendingUploadCancellation()")
    cancel_end = uploader.index("func cancelInheritedLegacyUploads()", cancel_start)
    cancel = uploader[cancel_start:cancel_end]
    ledger_ids = cancel.index("currentOwnedTaskIDs()")
    enumerate_tasks = cancel.index("let sessionTasks = await tasks(")
    certify_empty = cancel.index("&& ownershipLedgerIsEmpty")
    assert ledger_ids < enumerate_tasks < certify_empty

    completion_start = uploader.index("didCompleteWithError error: Error?")
    completion_end = uploader.index("func urlSessionDidFinishEvents", completion_start)
    completion = uploader[completion_start:completion_end]
    persist = completion.index("taskOwnershipStore.recordCompletion(")
    current_task_start = completion.index("Task { @MainActor")
    current_task = completion[current_task_start:]
    reconcile = current_task.index("self.finishCompletedUpload(")
    remove = current_task.index("taskOwnershipStore.removeFinalized(owner)")
    barrier = current_task.index("await completionBarrier.complete(taskID)")
    assert persist < current_task_start
    assert reconcile < barrier < remove

    recovery_start = uploader.index("func recoverPersistedTaskCompletions()")
    recovery_end = uploader.index(
        "private static func dispatchCompletionHandler", recovery_start
    )
    recovery = uploader[recovery_start:recovery_end]
    reconcile = recovery.index("finishCompletedUpload(")
    barrier = recovery.index("await cancellationBarrier.complete(record.taskID)")
    remove = recovery.index("taskOwnershipStore.removeFinalized(record)")
    assert reconcile < barrier < remove
