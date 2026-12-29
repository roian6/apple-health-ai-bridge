import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

internal enum MailboxDeliveryOperation: Hashable {
    case manualDelivery
    case selectFIFOHeadPhase
    case publishFIFOHead
    case reconcileFIFOHeadAcknowledgment
    case persistScanCheckpoint
}

internal struct MailboxAckCheckpointWrite: Error {
    let startingCheckpoint: String?
    let checkpoint: String

    func canRetry(from current: String?) -> Bool {
        // A failed synchronization may already have changed the in-memory defaults.
        current == startingCheckpoint || current == checkpoint
    }
}

internal struct MailboxDeliveryDiagnosticLine {
    enum FailureScope: Equatable {
        case item(String)
        case operation(MailboxDeliveryOperation)
        case unattributed
    }

    let message: String
    let failureGeneration: String?
    let scope: FailureScope?
    let checkpointWrite: MailboxAckCheckpointWrite?
    let itemOwnership: OutboxDeliveryOwnershipV1?

    static func summary(_ message: String) -> Self {
        Self(message: message, failureGeneration: nil, scope: nil, checkpointWrite: nil, itemOwnership: nil)
    }

    static func failure(
        for error: Error, generation: String, operation: MailboxDeliveryOperation?
    ) -> Self {
        let itemError = error as? ProductionMailboxItemDeliveryError
        let checkpointWrite = error as? MailboxAckCheckpointWrite
        let phase = itemError?.phase ?? (error as? ProductionMailboxDeliveryPhaseError)
        let reason = phase.map { "phase=\($0.diagnosticCode)" } ?? "error=mailbox_delivery_failed"
        let scope: FailureScope
        if let itemError {
            scope = .item(itemError.itemID)
        } else if checkpointWrite != nil {
            scope = .operation(.persistScanCheckpoint)
        } else if let operation {
            scope = .operation(operation)
        } else {
            scope = .unattributed
        }
        return Self(message: "Mailbox ACK diagnostics failed: \(reason).",
                    failureGeneration: generation, scope: scope, checkpointWrite: checkpointWrite,
                    itemOwnership: itemError?.ownership)
    }
}

extension HealthBridgeCompanionViewModel {
    internal func activateAutomaticSyncIfReady(scheduleOutbox: Bool = true) {
        automaticSyncRuntime?.activateIfReady(scheduleOutbox: scheduleOutbox)
    }

    private func recordBackgroundSyncRegistrationIfAllowed(
        at date: Date,
        succeeded: Bool,
        summary: String
    ) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        backgroundSyncStore.recordRegistration(
            at: date,
            succeeded: succeeded,
            summary: summary
        )
    }

    var automaticSyncSettingsStore: BackgroundSyncSettingsStore {
        backgroundSyncStore
    }

    var automaticSyncConnectionGeneration: String {
        settingsStore.receiverSettingsGenerationToken
    }

    var automaticSyncLaunchPreparationIsAllowed: Bool {
        backgroundSyncStore.isEnabled && healthPermissionsRequested
    }

    var automaticSyncRuntimeIsReady: Bool {
        automaticSyncReady && backgroundSyncEnabled
    }

    func automaticSyncShouldRunForegroundCatchUp(
        opportunityWasConsumed: Bool
    ) -> Bool {
        let prerequisitesAreReady = !Task.isCancelled
            && terminalPayloadActionAdmissionIsOpen
            && automaticSyncReady
            && backgroundSyncEnabled
            && canSendConnectionTest
        guard prerequisitesAreReady else { return false }
        return AutomaticSyncTriggerPolicy.admitsForegroundLaunchReconciliation(
            prerequisitesAreReady: true,
            opportunityWasConsumed: opportunityWasConsumed
        )
    }

    func installAutomaticSyncRuntime(_ runtime: AutomaticSyncRuntime) {
        automaticSyncRuntime = runtime
    }

    func setAutomaticSyncActiveObserverCount(_ count: Int) {
        #if canImport(HealthKit)
        automaticSyncActiveObserverCount = count
        #endif
    }

    func publishAutomaticSyncForegroundCatchUpStarted() {
        guard !Task.isCancelled, automaticSyncRuntime?.launchIsCurrent != false else { return }
        backgroundSyncStatus = "Catching up after Health Bridge opened..."
    }

    func publishHealthKitUnavailableForAutomaticSync() {
        backgroundSyncStatus =
            "Automatic sync is on, but Apple Health data is not available on this device/build."
    }

    func automaticSyncObserverEntryHandler() -> @Sendable (String, UUID) -> Void {
        backgroundSyncStore.healthKitObserverEntryHandler()
    }

    func automaticSyncObserverIsCurrent(expectedConnectionGeneration: String) -> Bool {
        // Preparing private storage temporarily closes upload admission. An
        // installed observer remains current throughout that preparation.
        canRevalidateBackgroundWork && settingsStore.receiverSettingsGenerationToken == expectedConnectionGeneration
    }

    func automaticSyncSelectedEligibleTypeCodes() -> [String] {
        #if canImport(HealthKit)
        return HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: automaticSyncEligibleTypeCodesForTesting ?? enabledHealthPermissionTypeCodes
        )
        #else
        return []
        #endif
    }

    #if canImport(HealthKit)
    func automaticSyncObserverHealthTypes() -> [HealthBridgeHealthType] {
        let availableQuantityTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: enabledBroadQuantityTypeCodes
        )
        return HealthBridgeBackgroundSync.backgroundDeliveryRegistrationPlan(
            automaticQuantityTypeCodes: availableQuantityTypeCodes
        ).observedHealthTypes
    }
    #endif


    func retryObserverRecoveryMarker(scope: String) {
        guard unconfirmedObserverRecovery == scope, canRevalidateBackgroundWork,
              automaticSyncConnectionGeneration == scope else { return }
        if backgroundSyncStore.recordMissedObserver(scope: scope) {
            unconfirmedObserverRecovery = nil
        }
    }

    func admitAutomaticSyncObserver(
        typeCode: String,
        diagnosticRunID: UUID,
        admitted: (Int) -> Void = { _ in }
    ) -> AutomaticSyncObserverEventAdmission {
        do {
            admitted(try backgroundSyncStore.admitObserver(typeCode))
            return .continueProcessing
        } catch {
            let recorded = backgroundSyncStore.recordMissedObserver(scope: automaticSyncConnectionGeneration)
            if !recorded { unconfirmedObserverRecovery = automaticSyncConnectionGeneration }
            hasTransientPrivateStorageFailure = true
            statusIsError = true
            statusMessage =
                "Apple Health change tracking could not be persisted; automatic work remains deferred: \(describe(error))"
            backgroundSyncStatus = statusMessage
            return .complete(recordUnavailableAutomaticSyncDiagnostic(
                reason: .observer(typeCode: typeCode),
                runID: diagnosticRunID,
                durableStateUnavailable: true
            ))
        }
    }

    func recordAutomaticSyncRegistrationStarted(expectedTypeCount: Int) {
        #if canImport(HealthKit)
        prepareAutomaticSyncRegistrationReconciliation(
            expectedTypeCount: expectedTypeCount
        )
        let availableQuantityTypeCount = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: enabledBroadQuantityTypeCodes
        ).count
        recordBackgroundSyncRegistrationIfAllowed(
            at: Date(),
            succeeded: false,
            summary: "HealthKit background delivery registration requested for \(expectedTypeCount) type(s); active_observers=\(automaticSyncActiveObserverCount)."
        )
        backgroundSyncStatus = "Automatic sync scope includes steps, workouts, sleep, and \(availableQuantityTypeCount) runtime-available supported quantity types. Background delivery registration is in progress; iOS still decides timing."
        #endif
    }

    func prepareAutomaticSyncRegistrationReconciliation(
        expectedTypeCount: Int
    ) {
        #if canImport(HealthKit)
        backgroundDeliveryRegistrationExpectedCount = expectedTypeCount
        backgroundDeliveryRegistrationResults = [:]
        #endif
    }

    #if canImport(HealthKit)
    func noteHealthKitBackgroundDeliveryRegistration(typeCode: String, succeeded: Bool) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        guard backgroundSyncEnabled else { return }
        backgroundDeliveryRegistrationResults[typeCode] = succeeded
        let completedCount = backgroundDeliveryRegistrationResults.count
        let expectedCount = max(backgroundDeliveryRegistrationExpectedCount, completedCount)
        let successCount = backgroundDeliveryRegistrationResults.values.filter { $0 }.count
        let failureCount = backgroundDeliveryRegistrationResults.values.filter { !$0 }.count
        let summary = "HealthKit background delivery registration \(successCount)/\(expectedCount) enabled, \(failureCount) failed; active_observers=\(automaticSyncActiveObserverCount)."
        let allResponsesReceived = completedCount >= expectedCount
        let allSucceeded = allResponsesReceived && failureCount == 0
        recordBackgroundSyncRegistrationIfAllowed(
            at: Date(),
            succeeded: allSucceeded,
            summary: summary
        )
        if allResponsesReceived, failureCount > 0 {
            backgroundSyncStatus = "HealthKit background delivery registration has \(failureCount) failure(s). Sync Now still works."
        } else if allSucceeded {
            backgroundSyncStatus = "HealthKit background delivery registered for \(successCount) type(s). iOS still decides timing."
        }
    }

    #endif

    func persistCompletedObserverAutomaticSyncDiagnostic(
        _ diagnostic: AutomaticSyncDiagnosticDraft,
        latency: TimeInterval? = nil
    ) {
        diagnostic.prepareDeferredPendingSnapshots(
            using: automaticSyncDiagnosticStore
        )
        if let latency { diagnostic.noteObserverCompletionLatency(latency) }
        guard automaticSyncDiagnosticStore.recordFinal(diagnostic.record) else {
            automaticSyncLaneDiagnosticLine =
                "Automatic-sync diagnostic completion could not be persisted."
            return
        }
        publishDiagnostic(diagnostic.record)
    }

    func schedulePendingBackgroundOutboxUploadsIfAllowed() {
        guard automaticSyncRuntime?.isPreparingProcessingGrant != true,
              terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: false)
        #endif
    }

    internal func schedulePendingBackgroundOutboxUploadsAndWaitIfAllowed() async {
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: false)
        guard !Task.isCancelled, let schedulingID = backgroundOutboxSchedulingID else { return }
        // Cancelling the stream wait releases the owner without cancelling the scheduler.
        let (finished, completion) = AsyncStream<Void>.makeStream()
        let waiterID = UUID()
        backgroundOutboxSchedulingWaiters[waiterID] = (schedulingID, completion)
        defer { backgroundOutboxSchedulingWaiters.removeValue(forKey: waiterID) }
        var iterator = finished.makeAsyncIterator()
        _ = await iterator.next()
        #endif
    }

    func cancelPendingBackgroundOutboxUploads() {
        guard terminalUserActionAdmissionIsOpen else { return }
        #if os(iOS)
        Task { @MainActor in
            await cancelBackgroundOutboxSchedulingIfNeeded()
            let cancellationResult = await BackgroundURLSessionOutboxUploader.shared.cancelPendingUploads()
            let legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
                .cancelInheritedLegacyUploads()
            if !cancellationResult.fullyFinalized
                || !legacyCancellationResult.fullyFinalized
            {
                backgroundSyncStatus = "Background upload cancellation is still finalizing; direct retry remains blocked."
            } else {
                let cancelledCount = cancellationResult.cancelledCount
                    + legacyCancellationResult.cancelledCount
                if cancelledCount > 0 {
                    backgroundSyncStatus = "Cancelled \(cancelledCount) queued background upload(s)."
                }
            }
        }
        #endif
    }

    internal func reschedulePendingBackgroundOutboxUploadsAfterReceiverChange() {
        mailboxDeliveryDiagnosticLines = []
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: true)
        #endif
    }

    #if os(iOS)
    private func startBackgroundOutboxScheduling(cancelExistingUploads: Bool) {
        guard terminalPayloadActionAdmissionIsOpen,
              directOutboxTransferRequestCount == 0 else { return }
        if !cancelExistingUploads, backgroundOutboxSchedulingTask != nil {
            return
        }
        let previousTask = backgroundOutboxSchedulingTask
        previousTask?.cancel()
        let schedulingID = UUID()
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishBackgroundOutboxScheduling(id: schedulingID) }
            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled,
                  self.terminalPayloadActionAdmissionIsOpen else { return }
            var cancellationResult = BackgroundUploadCancellationResult(
                cancelledCount: 0,
                fullyFinalized: true
            )
            var legacyCancellationResult = BackgroundUploadCancellationResult(
                cancelledCount: 0,
                fullyFinalized: true
            )
            if cancelExistingUploads {
                cancellationResult = await BackgroundURLSessionOutboxUploader.shared.cancelPendingUploads()
                legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
                    .cancelInheritedLegacyUploads()
            }
            guard !Task.isCancelled,
                  cancellationResult.fullyFinalized,
                  legacyCancellationResult.fullyFinalized else {
                self.backgroundSyncStatus = "Previous background upload cancellation is still finalizing; reschedule remains blocked."
                return
            }
            await self.schedulePendingBackgroundOutboxUploadsNow(
                expectedGeneration: expectedGeneration
            )
            let cancelledCount = cancellationResult.cancelledCount
                + legacyCancellationResult.cancelledCount
            if cancelledCount > 0 {
                self.backgroundSyncStatus += " Cancelled \(cancelledCount) previous background upload task(s) tied to older connection settings."
            }
        }
        backgroundOutboxSchedulingID = schedulingID
        backgroundOutboxSchedulingTask = task
    }

    private func finishBackgroundOutboxScheduling(id: UUID) {
        // A replaced or terminally cancelled scheduler still finishes its own waiters.
        for waiter in backgroundOutboxSchedulingWaiters.values where waiter.schedulingID == id {
            waiter.completion.finish()
        }
        guard backgroundOutboxSchedulingID == id else { return }
        backgroundOutboxSchedulingTask = nil
        backgroundOutboxSchedulingID = nil
    }

    internal func cancelBackgroundOutboxSchedulingIfNeeded() async {
        guard let task = backgroundOutboxSchedulingTask else { return }
        backgroundOutboxSchedulingTask = nil
        backgroundOutboxSchedulingID = nil
        task.cancel()
        await task.value
    }


    private func schedulePendingBackgroundOutboxUploadsNow(
        expectedGeneration: String
    ) async {
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0,
              settingsStore.receiverSettingsGenerationToken == expectedGeneration,
              !Task.isCancelled else {
            return
        }
        if usesMailboxTransport && !automaticMailboxPublicationAllowed { return }
        if settingsStore.activeTransport == .mailbox {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
                let summary = try await makeProductionMailboxDelivery()
                    .publishPendingFIFOHeadWithOwnership()
                try requireCurrentConnectionGeneration(expectedGeneration)
                refreshPendingOutboxCount()
                backgroundSyncStatus = Self.mailboxBackgroundDeliveryMessage(
                    summary,
                    pendingCount: pendingOutboxCount
                )
                publishMailboxDeliverySummary(
                    summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                    completedOperations: [.publishFIFOHead]
                )
                if summary.terminalCount > 0 {
                    statusIsError = true
                    statusMessage = "Receiver rejected a secure mailbox item. Review the connection before retrying."
                }
            } catch is CancellationError {
                return
            } catch {
                do {
                    try requireCurrentConnectionGeneration(expectedGeneration)
                } catch {
                    return
                }
                refreshPendingOutboxCount()
                let description = describe(error)
                publishMailboxDeliveryFailure(error, generation: expectedGeneration, operation: .publishFIFOHead)
                backgroundSyncStatus = "Encrypted iCloud mailbox delivery failed: \(description)"
            }
            return
        }
        await scheduleDirectUploads(expectedGeneration: expectedGeneration)
    }

    private func scheduleDirectUploads(expectedGeneration: String) async {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        beforeDirectSchedulingSnapshot?()
        #endif
        guard backgroundSyncEnabled, let outbox,
              let scope = try? settingsStore.directUploadSnapshot(), scope.generation == expectedGeneration,
              let url = URL(string: scope.direct.receiverURLString) else { return }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: self)
        do {
            try Task.checkCancellation()
            let publication: DirectUploadPublication
            if let scheduleDirectBackgroundUploads {
                publication = try await scheduleDirectBackgroundUploads()
                if automaticSyncRuntimeIsReady, automaticSyncConnectionGeneration == expectedGeneration {
                    outbox.noteDirectHandoff(publication.resumed, generation: scope.generation)
                }
            } else {
                publication = try await backgroundUploader.schedulePendingUploads(
                    outbox: outbox,
                    receiverURL: url,
                    bearerToken: scope.direct.bearerToken,
                    receiverGeneration: scope.generation,
                    receiverBindingID: scope.binding,
                    allowCapabilityCheck: { self.hasCapabilityBudget },
                    isUploadAllowed: {
                        self.automaticSyncReady
                            && self.directOutboxTransferRequestCount == 0
                            && self.backgroundSyncEnabled
                            && (try? self.settingsStore.directUploadSnapshot()) == scope
                            && !Task.isCancelled
                    }
                )
            }
            let scheduledCount = publication.resumed.count
            if scheduledCount == 0, let failure = publication.failures.values.first { throw failure }
            refreshPendingOutboxCount()
            if scheduledCount > 0 {
                backgroundSyncStatus = "Scheduled \(scheduledCount) pending outbox upload(s) with background URLSession."
            }
        } catch is CancellationError {
            return
        } catch {
            backgroundSyncStatus = "Background outbox upload scheduling failed: \(describe(error))"
        }
    }
    #endif

    func noteBackgroundRefreshScheduled(earliestBeginDate: Date) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let earliest = Self.backgroundDateFormatter.string(from: earliestBeginDate)
        let runtime = Self.backgroundRuntimeSummary()
        backgroundSyncStore.recordTaskSchedule(
            at: Date(),
            status: "submitted",
            summary: "BGAppRefreshTask submitted, earliestBeginDate=\(earliest); \(runtime)."
        )
        backgroundSyncStatus = "Next background refresh request submitted for no earlier than \(earliest)."
    }

    func noteBackgroundRefreshSchedulingSkipped() {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        if backgroundSyncEnabled {
            let runtime = Self.backgroundRuntimeSummary()
            backgroundSyncStore.recordTaskSchedule(
                at: Date(),
                status: "skipped",
                summary: "BGAppRefreshTask scheduling skipped because receiver settings are incomplete; \(runtime)."
            )
            backgroundSyncStatus = "Background refresh scheduling skipped until receiver settings are complete."
        }
    }

    func noteBackgroundRefreshScheduleFailed(_ error: Error) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let runtime = Self.backgroundRuntimeSummary()
        backgroundSyncStore.recordTaskSchedule(
            at: Date(),
            status: "failed",
            summary: "BGAppRefreshTask submit failed: \(describe(error)); \(runtime)."
        )
        backgroundSyncStatus = "Background refresh scheduling failed: \(describe(error))"
    }

    func noteBackgroundRefreshHandlerStarted(source: String) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        if source == "healthkit_observer",
           let wake = backgroundSyncStore.lastWakeEvent,
           wake.source == source,
           wake.summary.hasPrefix("HealthKit observer closure entered;") {
            return
        }
        backgroundSyncStore.recordWakeEvent(
            at: Date(),
            source: source,
            summary: "Background handler entered from \(source); \(Self.backgroundRuntimeSummary())."
        )
    }

    func runForegroundMailboxReconciliationIfNeeded() {
        foregroundMailboxSceneIsActive = true
        guard
            !Task.isCancelled,
            terminalPayloadActionAdmissionIsOpen,
            automaticSyncEnablePrerequisitesReady,
            backgroundSyncRequestedEnabled,
            settingsStore.activeTransport == .mailbox,
            !foregroundMailboxOpportunityConsumed
        else {
            return
        }
        guard foregroundCatchUpTask == nil else {
            return
        }
        foregroundMailboxOpportunityConsumed = true
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        foregroundCatchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.reconcileForegroundMailboxDelivery(
                expectedGeneration: expectedGeneration
            )
            self.foregroundCatchUpTask = nil
            if self.foregroundMailboxSceneIsActive,
               !self.foregroundMailboxOpportunityConsumed {
                self.runForegroundMailboxReconciliationIfNeeded()
            }
        }
    }

    func noteSceneLeftActive() {
        #if os(iOS)
        inlineTransfer?.cancel()
        if manualDirectForeground != nil { manualDirectForeground = false }
        manualUploadWaiter?.finish()
        if directOpportunity != nil, !leftForeground {
            leftForeground = true
            // This notification can run while the next HealthKit query is
            // suspended. Seal on this actor before giving up execution.
            do {
                try drainForegroundPack?()
                if let handoff = automaticDirectHandoff {
                    transitionHandoff = Task { await handoff() }
                }
            } catch {
                if let owner = automaticDirectOwner { trackedSyncTasks[owner]?.cancel() }
            }
        }
        #endif
        foregroundMailboxSceneIsActive = false
        foregroundMailboxOpportunityConsumed = false
    }

    func waitForBootstrapAndForegroundWork() async {
        await bootstrapTask?.value
        await backgroundOutboxSchedulingTask?.value
        await foregroundCatchUpTask?.value
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func waitForAutomaticSyncPreferenceWorkForTesting() async {
        let preferenceTask = automaticSyncPreferenceTask
        await preferenceTask?.value
    }
    #endif

    func waitForAutomaticSyncDisableCleanup() async {
        _ = await automaticSyncDisableCleanupTask?.value
    }

    internal var automaticMailboxThermallyDeferred: Bool {
        !automaticMailboxPolicy.admits(attempted: 0, since: automaticMailboxPolicy.uptime())
    }

    private var automaticMailboxPublicationAllowed: Bool {
        guard !automaticMailboxThermallyDeferred, !automaticMailboxPassActive else { return false }
        guard let head = try? outbox?.pendingItems().first else { return true }
        return ProductionMailboxDelivery.backgroundPhase(for: head.deliveryState?.phase) == .publishFIFOHead
            && !automaticMailboxPolicy.shouldWait(head, generation: settingsStore.receiverSettingsGenerationToken)
    }

    internal func reconcileAutomaticMailbox(
        at point: AutomaticSyncMailboxReconciliationPoint
    ) async -> AutomaticSyncMailboxReconciliationResult {
        let generation = settingsStore.receiverSettingsGenerationToken
        let started = automaticMailboxPolicy.uptime()
        guard !automaticMailboxPassActive, point != .afterDurableEnqueue || automaticMailboxPublicationAllowed else {
            return .completed(pendingCount: pendingOutboxCount)
        }
        automaticMailboxPassActive = true
        defer { automaticMailboxPassActive = false }
        var attempts = 0
        while automaticMailboxPolicy.admits(attempted: attempts, since: started) {
            guard (try? requireCurrentConnectionGeneration(generation)) != nil,
                  backgroundSyncRequestedEnabled, usesMailboxTransport else { return .cancelled }
            let head = try? outbox?.pendingItems().first
            if let head, automaticMailboxPolicy.shouldWait(head, generation: generation) {
                backgroundSyncStatus = "Mailbox retry deferred while waiting for receiver confirmation."
                return .completed(pendingCount: pendingOutboxCount)
            }
            let attempt = ProductionMailboxDelivery.Attempt()
            let result = await reconcileMailboxDeliveryIfNeeded(at: point, attempt: attempt)
            attempts += 1
            guard (try? requireCurrentConnectionGeneration(generation)) != nil else { return .cancelled }
            guard let head, let outbox, result != .cancelled, !result.isTerminalHold else { return result }
            if let remaining = try? outbox.pendingItems().first, remaining.id == head.id {
                // A successful first publication has not yet had an ACK check.
                if result == .failed || remaining.deliveryState?.phase == .retryableFailure
                    || ProductionMailboxDelivery.backgroundPhase(for: head.deliveryState?.phase) == .reconcileFIFOHeadAcknowledgment {
                    automaticMailboxPolicy.postpone(remaining, generation: generation, candidate: attempt.candidate)
                }
                return result
            }
            automaticMailboxPolicy.reset()
            guard point == .beforePayloadGeneration, case .completed(let count) = result, count > 0,
                  (try? outbox.deliveryState(for: head.id)?.phase) == .committedFinalized else { return result }
            // Re-select from durable state on every turn, including after a Sleep await.
            await Task.yield()
        }
        guard (try? requireCurrentConnectionGeneration(generation)) != nil else { return .cancelled }
        backgroundSyncStatus = automaticMailboxThermallyDeferred
            ? "Automatic mailbox sync deferred due to thermal pressure."
            : "Automatic mailbox sync paused at its work limit."
        return .completed(pendingCount: pendingOutboxCount)
    }

    private func reconcileForegroundMailboxDelivery(
        expectedGeneration: String
    ) async {
        do {
            try requireCurrentConnectionGeneration(expectedGeneration)
            let result = await reconcileAutomaticMailbox(
                at: .beforePayloadGeneration
            )
            try requireCurrentConnectionGeneration(expectedGeneration)
            switch result {
            case .completed, .terminalHold:
                return
            case .failed:
                return
            case .cancelled:
                return
            }
        } catch is CancellationError {
            return
        } catch {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
            } catch {
                return
            }
            backgroundSyncStatus = publishMailboxDeliveryFailure(error, generation: expectedGeneration)
        }
    }

    internal func reconcileMailboxDeliveryIfNeeded(
        at point: AutomaticSyncMailboxReconciliationPoint,
        attempt: ProductionMailboxDelivery.Attempt? = nil
    ) async -> AutomaticSyncMailboxReconciliationResult {
        guard let requestedPhase = AutomaticSyncBackgroundOpportunityPolicy.deliveryPhase(
            usesMailboxTransport: settingsStore.activeTransport == .mailbox,
            at: point
        ) else {
            return .completed(pendingCount: pendingOutboxCount)
        }
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let acceptanceTarget = try? capturePayloadDeliveryTarget()
        let deliveryOutbox = outbox
        var finalizedOwner: OutboxDeliveryOwnershipV1?
        defer {
            recordNewMailboxFinalization(finalizedOwner, for: acceptanceTarget, outbox: deliveryOutbox)
        }
        var operation: MailboxDeliveryOperation = requestedPhase == .publishFIFOHead
            ? .publishFIFOHead : .selectFIFOHeadPhase
        var completedOperations: Set<MailboxDeliveryOperation> = []
        do {
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(expectedGeneration)
            let delivery = try makeProductionMailboxDelivery()
            delivery.automaticAttempt = attempt
            let startingCheckpoint = backgroundSyncStore.mailboxAckScanCheckpoint(receiverGeneration: expectedGeneration)
            let summary: ProductionMailboxBackgroundDeliverySummary
            switch requestedPhase {
            case .publishFIFOHead:
                summary = try await delivery.publishPendingFIFOHeadWithOwnership()
            case .advanceOrReconcileFIFOHead:
                let pendingPhase = try await delivery.pendingFIFOHeadBackgroundPhase()
                completedOperations.insert(.selectFIFOHeadPhase)
                switch pendingPhase {
                case .reconcileFIFOHeadAcknowledgment:
                    operation = .reconcileFIFOHeadAcknowledgment
                    summary = try await delivery.reconcilePendingFIFOHeadAcknowledgment(
                        afterAcknowledgmentCheckpoint: startingCheckpoint
                    ) { finalizedOwner = $0 }
                case .none, .publishFIFOHead:
                    operation = .publishFIFOHead
                    summary = try await delivery.publishPendingFIFOHeadWithOwnership()
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)
            completedOperations.insert(operation)
            if requestedPhase == .advanceOrReconcileFIFOHead,
               let write = mailboxCheckpointWrite(
                   startingCheckpoint: startingCheckpoint,
                   nextCheckpoint: summary.nextAcknowledgmentCheckpoint,
                   generation: expectedGeneration
               ) {
                do {
                    try backgroundSyncStore.persistMailboxAckScanCheckpoint(
                        write.checkpoint, receiverGeneration: expectedGeneration
                    )
                    completedOperations.insert(.persistScanCheckpoint)
                } catch {
                    // Item finalization and scan completion still happened even though this write failed.
                    publishMailboxDeliverySummary(
                        summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                        completedOperations: completedOperations
                    )
                    throw write
                }
            }
            refreshPendingOutboxCount()
            backgroundSyncStatus = Self.mailboxBackgroundDeliveryMessage(
                summary,
                pendingCount: pendingOutboxCount
            )
            publishMailboxDeliverySummary(
                summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                completedOperations: completedOperations
            )
            if summary.terminalCount > 0 {
                statusIsError = true
                statusMessage = "Receiver rejected a secure mailbox item. Review the connection before retrying."
            }
            return summary.terminalCount > 0
                ? .terminalHold(pendingCount: pendingOutboxCount)
                : .completed(pendingCount: pendingOutboxCount)
        } catch is CancellationError {
            return .cancelled
        } catch {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
            } catch {
                if settingsStore.receiverSettingsGenerationToken != expectedGeneration {
                    finalizedOwner = nil
                }
                return .cancelled
            }
            refreshPendingOutboxCount()
            publishMailboxDeliveryFailure(
                error, generation: expectedGeneration, operation: operation, completedOperations: completedOperations
            )
            backgroundSyncStatus = "Encrypted iCloud mailbox reconciliation failed: \(describe(error))"
            return .failed
        }
    }

    func performAutomaticSyncOpportunity(
        opportunity: AutomaticSyncEngine.Opportunity,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async -> AutomaticSyncDiagnosticDraft {
        #if os(iOS)
        directOpportunity = opportunity
        leftForeground = requiresHandoff
        activeLaunch = opportunity.reason == .launchCatchUp && !leftForeground
        defer { directOpportunity = nil; leftForeground = false; activeLaunch = false }
        #endif
        backgroundSyncStatus = "Processing durable Apple Health changes."
        if case .observer(let typeCode) = opportunity.reason {
            let diagnosticRunID = opportunity.diagnosticRunID
            self.noteBackgroundRefreshHandlerStarted(source: "healthkit_observer")
            return await ownBackgroundRefreshOpportunity(
                reason: .observer(typeCode: typeCode),
                diagnosticRunID: diagnosticRunID,
                bootstrapBeforeRun: opportunity.bootstrapBeforeRun,
                processPendingTypes: processPendingTypes
            )
        }
        return await ownBackgroundRefreshOpportunity(
            reason: opportunity.reason,
            diagnosticRunID: opportunity.diagnosticRunID,
            bootstrapBeforeRun: opportunity.bootstrapBeforeRun,
            processPendingTypes: processPendingTypes
        )
    }

    private func ownBackgroundRefreshOpportunity(
        reason: AutomaticSyncReason,
        diagnosticRunID: UUID,
        bootstrapBeforeRun: Bool,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async -> AutomaticSyncDiagnosticDraft {
        guard terminalPayloadActionAdmissionIsOpen || bootstrapBeforeRun else {
            return recordUnavailableAutomaticSyncDiagnostic(
                reason: reason,
                runID: diagnosticRunID
            )
        }
        let diagnostic = AutomaticSyncDiagnosticDraft(
            reason: reason,
            runID: diagnosticRunID
        )
        diagnostic.noteObserverAcknowledged()
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let taskID = UUID()
        let task = automaticSyncDiagnosticStore.trackedTask { [weak self] in
            guard let self else { return }
            #if os(iOS)
            self.automaticDirectOwner = taskID
            defer { self.automaticDirectOwner = nil }
            #endif
            await self.performBackgroundRefreshSync(
                reason: reason,
                diagnostic: diagnostic,
                bootstrapBeforeRun: bootstrapBeforeRun,
                capturedGeneration: expectedGeneration,
                processPendingTypes: processPendingTypes
            )
        }
        trackedSyncTasks[taskID] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        trackedSyncTasks.removeValue(forKey: taskID)
        // The transfer gate is released. Even a failed run can leave an ACK
        // journal with no payload or a retained file with no new enqueue.
        if !bootstrapBeforeRun && reason != .directProcessing {
            BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: self, expectedGeneration: expectedGeneration)
        }
        return diagnostic
    }

    @discardableResult
    private func recordUnavailableAutomaticSyncDiagnostic(
        reason: AutomaticSyncReason,
        runID: UUID = UUID(),
        durableStateUnavailable: Bool = false
    ) -> AutomaticSyncDiagnosticDraft {
        let diagnostic = AutomaticSyncDiagnosticDraft(
            reason: reason,
            runID: runID
        )
        if durableStateUnavailable {
            diagnostic.noteDurableStateUnavailable()
        } else {
            diagnostic.notePrerequisitesUnavailable()
        }
        noteAutomaticSyncPending(diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes)
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            guard automaticSyncDiagnosticStore.recordFinal(diagnostic.record) else {
                automaticSyncLaneDiagnosticLine =
                    "Automatic-sync diagnostic state is unavailable; sync remains fail-open."
                return diagnostic
            }
            publishDiagnostic(diagnostic.record)
        }
        return diagnostic
    }

    internal func noteAutomaticSyncPending(
        _ diagnostic: AutomaticSyncDiagnosticDraft, initial: Bool, fallbackTypeCodes: [String] = []
    ) {
        let typeCodes: [String]
        do {
            typeCodes = Array(try backgroundSyncStore.loadPendingObserverTypeCodeGenerations().keys) + fallbackTypeCodes
        } catch {
            // Diagnostic readback cannot change scheduling or lose already known work.
            typeCodes = fallbackTypeCodes
            hasTransientPrivateStorageFailure = true
        }
        if diagnostic.defersPersistenceUntilObserverAcknowledgement {
            if initial {
                diagnostic.notePendingForDeferredPersistence(typeCodes: typeCodes)
            } else {
                diagnostic.noteCompletionForDeferredPersistence(
                    diagnostic.record.runOutcome,
                    remainingPendingTypeCodes: typeCodes
                )
            }
        } else {
            let pending = automaticSyncDiagnosticStore.pendingSnapshot(
                pendingTypeCodes: typeCodes
            )
            if initial {
                diagnostic.notePending(pending)
            } else {
                diagnostic.noteCompletion(
                    diagnostic.record.runOutcome,
                    remainingPendingSnapshot: pending
                )
            }
        }
    }

    internal func persistAcceptedAutomaticSyncDiagnostic(
        _ diagnostic: AutomaticSyncDiagnosticDraft
    ) {
        guard automaticSyncDiagnosticStore.recordAccepted(diagnostic.record) else {
            automaticSyncLaneDiagnosticLine =
                "Automatic-sync diagnostic checkpoint is unavailable; sync continued."
            return
        }
        publishDiagnostic(diagnostic.record)
    }

    @discardableResult
    internal func recordBackgroundSyncRunIfAllowed(
        startedAt: Date,
        finishedAt: Date?,
        succeeded: Bool,
        summary: String,
        outcome: BackgroundSyncRunOutcome = .completed
    ) -> Bool {
        do {
            try backgroundSyncStore.recordRunLifecycle(
                startedAt: startedAt,
                finishedAt: finishedAt,
                outcome: outcome,
                succeeded: succeeded,
                summary: summary
            )
            return true
        } catch {
            hasTransientPrivateStorageFailure = true
            return false
        }
    }

    internal func recordNewMailboxFinalization(
        _ ownership: OutboxDeliveryOwnershipV1?,
        for target: PayloadDeliveryTarget?,
        outbox deliveryOutbox: FileOutbox?
    ) {
        // A completed transition survives unrelated delivery failures, but only
        // this still-live opportunity may attribute it to the captured receiver.
        guard let ownership, let target, target.route == .mailbox,
              let deliveryOutbox, outbox === deliveryOutbox,
              ownership.receiverBindingID == target.bindingID,
              ownership.receiverGeneration == target.generation,
              (try? currentPayloadDeliveryTarget()) == target,
              (try? deliveryOutbox.requireUploadAdmission()) != nil else { return }
        recordAcceptedTransfer(
            bindingID: target.bindingID, generation: target.generation, evidenceKind: .mailboxCommit
        )
    }

    internal func makeProductionMailboxDelivery() throws -> ProductionMailboxDelivery {
        if let productionMailboxDelivery {
            return try productionMailboxDelivery()
        }
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        return ProductionMailboxDelivery(
            settingsStore: settingsStore,
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: coreLaneUploadProofStore,
            pendingGenerationStore: backgroundSyncStore,
            sleepStore: sleepManifestStore,
            receiverClient: receiverClient
        )
    }

    internal var currentMailboxDeliveryFailures: [MailboxDeliveryDiagnosticLine] {
        let generation = settingsStore.receiverSettingsGenerationToken
        return mailboxDeliveryDiagnosticLines.filter { $0.failureGeneration == generation }
    }

    internal var hasPendingManualMailboxRetry: Bool {
        usesMailboxTransport && currentMailboxDeliveryFailures.contains { failure in
            switch failure.scope {
            case .operation(.manualDelivery), .operation(.persistScanCheckpoint), .item:
                return true
            default:
                return false
            }
        }
    }

    internal var pendingMailboxCheckpointWrite: MailboxAckCheckpointWrite? {
        currentMailboxDeliveryFailures.last { $0.checkpointWrite != nil }?.checkpointWrite
    }

    private func recoveredMailboxFailureIDs(
        _ failures: [MailboxDeliveryDiagnosticLine]
    ) -> Set<String> {
        guard usesMailboxTransport, let outbox, let bindingID = settingsStore.receiverBindingID else { return [] }
        let generation = settingsStore.receiverSettingsGenerationToken
        var expected: [String: OutboxDeliveryOwnershipV1] = [:]
        for failure in failures {
            guard case .item(let itemID) = failure.scope, let ownership = failure.itemOwnership,
                  ownership.receiverBindingID == bindingID, ownership.receiverGeneration == generation else { continue }
            expected[itemID] = ownership
        }
        guard !expected.isEmpty else { return [] }
        return (try? outbox.recoveredMailboxFinalizationIDs(matching: expected)) ?? []
    }

    private func mailboxCheckpointWrite(
        startingCheckpoint: String?, nextCheckpoint: String?, generation: String
    ) -> MailboxAckCheckpointWrite? {
        let current = backgroundSyncStore.mailboxAckScanCheckpoint(receiverGeneration: generation)
        if let nextCheckpoint {
            guard current == startingCheckpoint else { return nil }
            return MailboxAckCheckpointWrite(startingCheckpoint: startingCheckpoint, checkpoint: nextCheckpoint)
        }
        if let retry = pendingMailboxCheckpointWrite, retry.canRetry(from: current) {
            return retry
        }
        return nil
    }

    @discardableResult
    internal func publishMailboxDeliveryFailure(
        _ error: Error, generation: String, operation: MailboxDeliveryOperation? = nil,
        completedOperations: Set<MailboxDeliveryOperation> = []
    ) -> String {
        let diagnostic = MailboxDeliveryDiagnosticLine.failure(
            for: error, generation: generation, operation: operation
        )
        let earlier = currentMailboxDeliveryFailures.filter { $0.scope != diagnostic.scope }
        // A delivery pass can commit an earlier item and then throw before returning a summary.
        let recovered = recoveredMailboxFailureIDs(earlier)
        mailboxDeliveryDiagnosticLines = earlier.filter {
            if case .item(let itemID) = $0.scope { return !recovered.contains(itemID) }
            if case .operation(let op) = $0.scope { return !completedOperations.contains(op) }
            return true
        } + [diagnostic]
        return diagnostic.message
    }

    internal func publishMailboxDeliverySummary(
        _ message: String, finalizedItemIDs: Set<String>, completedOperations: Set<MailboxDeliveryOperation>
    ) {
        let failures = currentMailboxDeliveryFailures
        let recovered = recoveredMailboxFailureIDs(failures)
        let unresolved = failures.filter { diagnostic in
            switch diagnostic.scope {
            case .item(let itemID):
                if diagnostic.itemOwnership != nil { return !recovered.contains(itemID) }
                return !finalizedItemIDs.contains(itemID)
            case .operation(let operation):
                return !completedOperations.contains(operation)
            case .unattributed, nil:
                return true
            }
        }
        mailboxDeliveryDiagnosticLines = unresolved.isEmpty ? [.summary(message)] : unresolved
    }

    private static func mailboxDeliveryMessage(
        _ summary: ProductionMailboxDeliverySummary,
        pendingCount: Int
    ) -> String {
        if summary.terminalCount > 0 {
            return "Receiver rejected \(summary.terminalCount) secure mailbox item(s). Review the connection before retrying. Pending: \(pendingCount)."
        }
        return "Secure mailbox delivery attempted \(summary.attemptedCount), confirmed \(summary.finalizedCount), waiting for receiver confirmation \(summary.waitingCount)."
    }

    private static func mailboxBackgroundDeliveryMessage(
        _ summary: ProductionMailboxBackgroundDeliverySummary,
        pendingCount: Int
    ) -> String {
        if summary.terminalCount > 0 {
            return "Receiver rejected a secure mailbox item. Review the connection before retrying. Pending: \(pendingCount)."
        }
        switch summary.phase {
        case .none:
            return "Secure mailbox background delivery found no queued work."
        case .publishFIFOHead:
            return "Secure mailbox background delivery advanced one queued item. Waiting for receiver confirmation: \(pendingCount)."
        case .reconcileFIFOHeadAcknowledgment:
            return "Secure mailbox background acknowledgment phase confirmed \(summary.finalizedCount) item(s). Waiting: \(pendingCount)."
        }
    }

    internal func preparePendingNutrition(_ outbox: FileOutbox) async throws {
        let generation = settingsStore.receiverSettingsGenerationToken
        let binding = settingsStore.receiverBindingID
        let url = settingsStore.receiverURLString
        let retry = bootstrapRetryGeneration
        try await outbox.prepareNutritionCompatibility {
            try self.requireCurrentConnectionGeneration(generation)
            guard self.outbox === outbox, self.terminalPayloadActionAdmissionIsOpen,
                  self.settingsStore.receiverBindingID == binding,
                  self.settingsStore.receiverURLString == url,
                  self.bootstrapRetryGeneration == retry else { throw CancellationError() }
        }
    }

    private static var backgroundDateFormatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static func backgroundRuntimeSummary() -> String {
        #if os(iOS)
        let refreshStatus: String
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available:
            refreshStatus = "available"
        case .denied:
            refreshStatus = "denied"
        case .restricted:
            refreshStatus = "restricted"
        @unknown default:
            refreshStatus = "unknown"
        }
        return "backgroundRefreshStatus=\(refreshStatus), lowPowerMode=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
        #else
        return "backgroundRefreshStatus=unavailable, lowPowerMode=unavailable"
        #endif
    }

    internal static func describeBackgroundSync(_ store: BackgroundSyncSettingsStore) -> String {
        guard store.isEnabled else {
            return "Eventual background sync is off. Foreground sync still works."
        }
        if let lastRun = store.lastRun {
            return "Eventual background sync enabled. \(lastRun.userVisibleSummary)"
        }
        return "Eventual background sync enabled. iOS will decide when the first refresh window runs."
    }

    internal static func firstFailureSentence(_ summary: FileOutboxFlushSummary) -> String {
        guard let firstFailure = summary.failedDescriptions.first, !firstFailure.isEmpty else {
            return ""
        }
        return "First failure: \(firstFailure)."
    }

    private static func backgroundRefreshDiagnosticSummary(
        baseSummary: String,
        uploadedRecordFlags: [String: Bool],
        failures: [String: String?]
    ) -> String {
        let orderedLanes = ["steps", "daily_activity", "workouts", "sleep"]
        let uploadParts = orderedLanes.compactMap { lane -> String? in
            guard let uploadedRecords = uploadedRecordFlags[lane] else { return nil }
            return "\(lane)=\(uploadedRecords ? "records" : "no_records")"
        }
        let failureParts = orderedLanes.compactMap { lane -> String? in
            guard let detail = failures[lane] ?? nil, !detail.isEmpty else { return nil }
            return "\(lane): \(detail)"
        }
        var parts: [String] = []
        if !uploadParts.isEmpty {
            parts.append("uploads: \(uploadParts.joined(separator: ", "))")
        }
        if !failureParts.isEmpty {
            parts.append("failures: \(failureParts.joined(separator: "; "))")
        }
        guard !parts.isEmpty else { return baseSummary }
        return baseSummary + " Diagnostics: " + parts.joined(separator: ". ") + "."
    }

}
