import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

@MainActor
private final class TerminalBackgroundPayloadDrainResult {
    var value = false
}

extension HealthBridgeCompanionViewModel {
    func bootstrap() async {
        guard !terminalRecoveryRequestIsActive else { return }
        guard !terminalTransitionRequestIsActive else { return }
        let capturedRetryGeneration = bootstrapRetryGeneration
        let attemptID: UUID
        let attemptTask: Task<Void, Never>
        if let existingAttemptID = bootstrapAttemptID,
           let existingTask = bootstrapTask {
            attemptID = existingAttemptID
            attemptTask = existingTask
        } else {
            attemptID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.performBootstrap()
                self.finishBootstrapAttempt(attemptID)
            }
            bootstrapTask = task
            bootstrapAttemptID = attemptID
            attemptTask = task
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else if bootstrapAttemptID == attemptID, bootstrapTask != nil {
                    bootstrapWaiters[waiterID] = continuation
                } else {
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelBootstrapWaiter(waiterID, attemptID: attemptID)
            }
        }
        if attemptTask.isCancelled,
           !Task.isCancelled,
           capturedRetryGeneration == bootstrapRetryGeneration {
            await attemptTask.value
            await bootstrap()
        }
    }

    private func finishBootstrapAttempt(_ attemptID: UUID) {
        guard bootstrapAttemptID == attemptID else { return }
        bootstrapTask = nil
        bootstrapAttemptID = nil
        let waiters = Array(bootstrapWaiters.values)
        bootstrapWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func cancelBootstrapWaiter(_ waiterID: UUID, attemptID: UUID) {
        guard let waiter = bootstrapWaiters.removeValue(forKey: waiterID) else { return }
        waiter.resume()
        if bootstrapWaiters.isEmpty, bootstrapAttemptID == attemptID {
            bootstrapTask?.cancel()
        }
    }

    internal func retryBootstrapAfterRecoveryIfNeeded() async {
        if bootstrapTask != nil { await bootstrap() }
        guard !bootstrapCompleted else { return }
        await bootstrap()
    }

    private func performBootstrap() async {
        #if os(iOS)
        let inheritedUploadCancellation = await cancelInheritedLegacyUploads()
        if !inheritedUploadCancellation.fullyFinalized {
            backgroundSyncStatus = "Inherited background upload cleanup is still finalizing; automatic transfers remain blocked."
            return
        } else if inheritedUploadCancellation.cancelledCount > 0 {
            backgroundSyncStatus = "Cancelled \(inheritedUploadCancellation.cancelledCount) inherited background upload task(s) before private-state migration."
        }
        #endif
        guard await recoverPendingOutboxClearIfNeeded() else { return }
        guard !Task.isCancelled else { return }
        if !backgroundSyncEnabled {
            guard await drainBackgroundPayloadCancellation() else {
                backgroundSyncStatus = "Background transfer cleanup is still finalizing; bootstrap remains fail-closed."
                return
            }
        }
        guard !Task.isCancelled else { return }
        await resumePendingPairingIfNeeded()
        guard !Task.isCancelled else { return }
        reloadCommittedReceiverSettings()
        refreshPendingPairingState()
        let preparedGeneration = settingsStore.receiverSettingsGenerationToken
        let preparedRetryGeneration = bootstrapRetryGeneration
        let preparationFailure: String?
        do {
            #if os(iOS)
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            defer { barrier.release() }
            #endif
            preparationFailure = try await runWithExclusiveDirectOutboxTransfer(retainBackgroundHead: {
                #if os(iOS)
                return try await !self.retainCurrentUploads(through: barrier).isEmpty
                #else
                return false
                #endif
            }) {
                do {
                    try await self.preparePrivateStorageForUploadAdmission()
                    return Optional<String>.none
                } catch {
                    return self.describe(error)
                }
            }
        } catch {
            preparationFailure = describe(error)
        }
        guard !Task.isCancelled,
              preparedGeneration == settingsStore.receiverSettingsGenerationToken,
              preparedRetryGeneration == bootstrapRetryGeneration,
              !taskUIPublicationIsSuppressed else { return }
        if let preparationFailure {
            refreshPendingOutboxCount()
            if outbox?.requiresLegacyDirectDrain == true { noteDirectHold(.legacyLedger); return }
            statusIsError = true
            statusMessage = "Private upload storage needs recovery before sync can start: \(preparationFailure)"
            return
        }
        guard !Task.isCancelled else { return }
        bootstrapCompleted = true
        activateAutomaticSyncIfReady()
        if hasPendingPairing, !statusIsError {
            statusIsError = true
            statusMessage = "Pairing recovery is still pending. Automatic sync remains paused until recovery succeeds or you cancel it."
        }
    }

    private func recoverPendingOutboxClearIfNeeded() async -> Bool {
        try? retryPrivateStoreInitialization()
        let rawRecoveryIsRequested = outboxDirectoryURL.map {
            FileOutbox.destructiveRecoveryIsRequested(directory: $0)
        } ?? false
        guard outbox?.destructiveRecoveryIsRequested == true
            || rawRecoveryIsRequested else { return true }
        privateStorageAdmissionReady = false
        hasPendingOutboxDeletion = true
        automaticSyncRuntime?.stopAdmission()
        guard await drainTerminalBackgroundPayloadCancellation() else {
            statusIsError = true
            statusMessage = "Queued-upload deletion recovery is waiting for background transfer cleanup to finish. Uploads remain blocked."
            backgroundSyncStatus = "Background transfer cleanup is still finalizing; queued-upload deletion remains fail-closed."
            return false
        }
        do {
            let recovery = try resetPrivateSyncStateAndOutbox()
            self.outbox = recovery.outbox
            let removedCount = recovery.removedPayloadCount
            outboxIdentityMigrationReady = true
            hasPendingPrivateStorageRecovery = false
            hasTransientPrivateStorageFailure = false
            refreshPendingOutboxCount()
            statusIsError = false
            statusMessage = "Finished the interrupted deletion of \(removedCount) queued upload(s)."
            return true
        } catch {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Queued-upload deletion recovery failed. Uploads remain blocked: \(describe(error))"
            return false
        }
    }

    func resumePendingPairingIfNeeded() async {
        await runTrackedPairingOperation(kind: .bootstrapRecovery) { [weak self] in
            await self?.performResumePendingPairingIfNeeded()
        }
    }

    private func performResumePendingPairingIfNeeded() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        let recoverCommittedReceiverRemoval: Bool
        let recoverNativeCancellation: Bool
        do {
            recoverNativeCancellation = try pairingCoordinator.hasPendingCancellationRecovery()
                && pairingStateStore.loadPending()?.mailboxBootstrap != nil
            recoverCommittedReceiverRemoval = try !recoverNativeCancellation
                && settingsStore.committedReceiverRemovalCancellationGeneration() != nil
            if recoverNativeCancellation {
                try retryPrivateStoreInitialization()
            }
        } catch {
            return
        }
        if !recoverCommittedReceiverRemoval {
            guard !hasPendingPrivateStorageRecovery, outboxIdentityMigrationReady else { return }
        }
        guard !isPairing else { return }
        guard (try? pairingCoordinator.hasPendingPairing()) != false else { return }
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            hasPendingPairing = true
            if try pairingCoordinator.hasPendingCancellationRecovery() {
                let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                    cancelPairingOperation: false,
                    purpose: .cancelPairing,
                    advanceGeneration: false,
                    recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval
                ) { expectedGeneration in
                    if recoverCommittedReceiverRemoval {
                        try self.pairingStateStore.resetPrivatePairingState()
                        try self.settingsStore.resetInvalidConnectionRecord()
                        return true
                    }
                    if recoverNativeCancellation {
                        _ = try await self.pairingCoordinator.resumePendingPairing(
                            expectedGeneration: expectedGeneration
                        )
                        return true
                    }
                    return try self.pairingCoordinator.finishPendingCancellationIfNeeded(
                        expectedGeneration: expectedGeneration
                    )
                }
                try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
                reloadCommittedReceiverSettings()
                pairingFailurePresentation = nil
                if recoverNativeCancellation {
                    statusIsError = transition.postCommitRecoveryRequired
                    statusMessage = transition.postCommitRecoveryRequired
                        ? "Cancelled pending pairing. Private cleanup will finish during recovery."
                        : "Cancelled pending pairing. Start a fresh pairing invitation."
                }
                return
            }
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                // Preservation also covers a committed credential awaiting only
                // local cleanup after the pending Keychain item failed to retire.
                advanceGeneration: try pairingStateStore.loadPending()?.mailboxBootstrap == nil
                    && !pairingCoordinator.pendingCredentialIsPromoted(),
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.resumePendingPairing(
                    expectedGeneration: expectedGeneration
                )
            }
            guard let credential = transition.result else {
                reloadCommittedReceiverSettings()
                pairingFailurePresentation = nil
                return
            }
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
        } catch {
            reloadCommittedReceiverSettings()
            publishPairingFailure(
                "Finishing the previous pairing attempt failed",
                error: error
            )
        }
    }

    func cancelPendingPairing() async {
        guard !terminalRecoveryRequestIsActive else {
            publishPairingFailure("Another terminal recovery is already in progress.")
            return
        }
        terminalRecoveryRequestIsActive = true
        defer {
            terminalRecoveryRequestIsActive = false
            activateAutomaticSyncIfReady()
        }
        pairingFailurePresentation = nil
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        do {
            try requireTrustedEmptyOutboxForConnectionTransition(
                outboxIdentityAdmissionWasReady: outboxIdentityMigrationReady
            )
            try pairingCoordinator.beginPendingCancellation(
                expectedGeneration: expectedGeneration
            )
        } catch {
            publishPairingFailure(
                "Preparing pending pairing cancellation failed",
                error: error
            )
            return
        }
        pairingRequestEpoch.invalidate()
        bootstrapRetryGeneration &+= 1
        let bootstrapTaskToCancel = bootstrapTask
        let pairingTaskToCancel = pairingTask
        bootstrapTaskToCancel?.cancel()
        pairingTaskToCancel?.cancel()
        await pairingTaskToCancel?.value
        await bootstrapTaskToCancel?.value
        guard terminalRequestLifecycleSnapshot.admitsUserAction else {
            publishPairingFailure(
                "Pending pairing cancellation is committed and will finish during recovery."
            )
            return
        }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                await self.performCancelPendingPairingWhileHoldingRequestGate()
            }
        } catch {
            publishPairingFailure(
                "Pending pairing cancellation is committed and will finish during recovery."
            )
        }
    }

    private func performCancelPendingPairingWhileHoldingRequestGate() async {
        pairingRequestEpoch.invalidate()
        hasPendingPairing = true
        automaticSyncRuntime?.stopAdmission()
        do {
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: true,
                purpose: .cancelPairing,
                advanceGeneration: false
            ) { expectedGeneration in
                let outcome = try self.pairingCoordinator.cancelPendingPairing(
                    expectedGeneration: expectedGeneration
                )
                if outcome == .committedCleanupPending,
                   try self.pairingStateStore.loadPending()?.mailboxBootstrap != nil {
                    _ = try await self.pairingCoordinator.resumePendingPairing(
                        expectedGeneration: expectedGeneration
                    )
                    return ReceiverPairingCancellationOutcome.completed
                }
                return outcome
            }
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            reloadCommittedReceiverSettings()
            let cancellationCleanupRecoveryRequired =
                transition.result == .committedCleanupPending
            let cleanupRecoveryRequired =
                cancellationCleanupRecoveryRequired
                || transition.postCommitRecoveryRequired
            if cancellationCleanupRecoveryRequired {
                privateStorageAdmissionReady = false
                outboxIdentityMigrationReady = false
                hasPendingPrivateStorageRecovery = true
                automaticSyncRuntime?.stopAdmission()
            }
            hasPendingPairing = ((try? pairingCoordinator.hasPendingPairing()) ?? false)
                || cancellationCleanupRecoveryRequired
            if cleanupRecoveryRequired {
                statusIsError = true
                statusMessage = "Cancelled pending pairing. Private cleanup will finish during recovery."
            } else {
                statusIsError = false
                statusMessage = "Cancelled pending pairing. Start a fresh pairing invitation."
            }
        } catch {
            reloadCommittedReceiverSettings()
            hasPendingPairing = true
            receiverSettingsSaved = false
            publishPairingFailure("Cancelling pending pairing failed", error: error)
        }
    }

    private func runTrackedPairingOperation(
        kind: PairingOperationCategory = .userInitiated,
        skipAfterBootstrapRecovery: Bool = false,
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        guard !terminalRecoveryRequestIsActive else { return }
        let allowsClosedPayloadAdmission = kind == .bootstrapRecovery
        guard terminalUserActionAdmissionIsOpen,
              allowsClosedPayloadAdmission || connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        let capturedPairingRequestEpoch = pairingRequestEpoch.capture()
        if let existingTask = pairingTask {
            let existingAttemptID = pairingAttemptID
            let existingKind = pairingOperationKind
            await existingTask.value
            if pairingAttemptID == existingAttemptID {
                pairingTask = nil
                pairingAttemptID = nil
                pairingOperationKind = nil
            }
            guard pairingRequestEpoch.isCurrent(capturedPairingRequestEpoch) else {
                return
            }
            guard PairingOperationSequencingPolicy.shouldRunAfterWaiting(
                existing: existingKind,
                requested: kind,
                matchesPendingBootstrapInvitation: skipAfterBootstrapRecovery
            ) else {
                return
            }
            if let queuedUserTask = pairingTask {
                await queuedUserTask.value
                return
            }
        }
        guard terminalUserActionAdmissionIsOpen,
              allowsClosedPayloadAdmission || connectionTerminalBarrier.admissionIsOpen,
              pairingRequestEpoch.isCurrent(capturedPairingRequestEpoch) else {
            return
        }
        let attemptID = UUID()
        let task = Task { @MainActor in
            do {
                try await withTerminalTransitionRequestGate(
                    allowDuringActiveBootstrap: kind == .bootstrapRecovery
                ) {
                    await operation()
                }
            } catch {
                return
            }
        }
        pairingAttemptID = attemptID
        pairingOperationKind = kind
        pairingTask = task
        await task.value
        if pairingAttemptID == attemptID {
            pairingTask = nil
            pairingAttemptID = nil
            pairingOperationKind = nil
        }
        guard !Task.isCancelled else { return }
        activateAutomaticSyncIfReady()
    }

    internal func cancelPairingOperationIfNeeded() async {
        guard let task = pairingTask else { return }
        pairingTask = nil
        pairingAttemptID = nil
        pairingOperationKind = nil
        task.cancel()
        await task.value
    }

    private func finishPairingAttempt() {
        refreshPendingPairingState()
        refreshMailboxKeyDiagnosticState()
        guard !Task.isCancelled else {
            automaticSyncRuntime?.stopAdmission()
            return
        }
        activateAutomaticSyncIfReady()
    }

    private func refreshPendingPairingState() {
        try? readPendingPairingState()
    }

    internal func readPendingPairingState() throws {
        do {
            hasPendingPairing = try pairingCoordinator.hasPendingPairing()
            pairingStoreUnreadable = false
        } catch {
            pairingStoreUnreadable = true
            hasPendingPairing = true
            privateStorageAdmissionReady = false
            automaticSyncRuntime?.suspendUploadAdmission()
            throw error
        }
    }

    internal func requireTrustedEmptyOutboxForConnectionTransition(
        outboxIdentityAdmissionWasReady: Bool,
        expectedGeneration: String? = nil,
        recoverCommittedReceiverRemoval: Bool = false,
        diagnosePairingCommitBarriers: Bool = false
    ) throws {
        guard let outbox else {
            if diagnosePairingCommitBarriers {
                throw ReceiverPairingCommitBarrierError.outboxUnavailable
            }
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        let pendingItemCount: Int
        let receiptsBlockTransition: Bool
        do {
            pendingItemCount = try outbox.pendingQueueSnapshot().count
            let hold = try outbox.acceptedFinalizationHold()
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = hold }
            if hold != nil {
                receiptsBlockTransition = true
            } else if pendingItemCount == 0, settingsStore.activeTransport == .directHTTP,
                      let binding = settingsStore.receiverBindingID, try !heldReceiptIDs(binding: binding).isEmpty {
                // A missing file can still be recoverable from the Sleep journal.
                receiptsBlockTransition = true
            } else if pendingItemCount == 0 {
                let mayRetirePlainDirectReceipts = outboxIdentityAdmissionWasReady
                    && !outbox.destructiveRecoveryIsRequested
                    && !recoverCommittedReceiverRemoval
                    && settingsStore.activeTransport == .directHTTP
                    && (expectedGeneration == nil || expectedGeneration == settingsStore.receiverSettingsGenerationToken)
                // This runs before invalidating the old generation, and is checked again after drain.
                receiptsBlockTransition = try !outbox.retirePlainDirectReceiptsForConnectionTransition(
                    receiverBindingID: mayRetirePlainDirectReceipts ? settingsStore.receiverBindingID : nil
                )
            } else {
                receiptsBlockTransition = false
            }
        } catch {
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = nil }
            if diagnosePairingCommitBarriers {
                throw ReceiverPairingCommitBarrierError.outboxUnreadable
            }
            throw error
        }
        if recoverCommittedReceiverRemoval {
            guard let committedGeneration = try settingsStore
                    .committedReceiverRemovalCancellationGeneration(),
                  "g\(committedGeneration)" == expectedGeneration else {
                throw ReceiverSettingsGenerationError.staleGeneration
            }
            guard pendingItemCount == 0, !outbox.destructiveRecoveryIsRequested else {
                throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
            }
        } else if diagnosePairingCommitBarriers {
            if let failure = ReceiverConnectionTransitionPolicy.pairingCommitBarrierFailure(
                outboxIdentityAdmissionReady: outboxIdentityAdmissionWasReady,
                pendingItemCount: pendingItemCount,
                clearIntentIsActive: outbox.destructiveRecoveryIsRequested
            ) {
                throw failure
            }
        } else if !ReceiverConnectionTransitionPolicy.canBegin(
            outboxIdentityAdmissionReady: outboxIdentityAdmissionWasReady,
            pendingItemCount: pendingItemCount,
            clearIntentIsActive: outbox.destructiveRecoveryIsRequested
        ) {
            throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
        }
        if receiptsBlockTransition {
            if diagnosePairingCommitBarriers { throw ReceiverPairingCommitBarrierError.outboxNotEmpty }
            throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
        }
    }

    internal func refreshHistoricalBackfillPublishedStateIfAllowed() {
        guard !taskUIPublicationIsSuppressed else { return }
        historicalBackfillState = historicalBackfillStateStore.state
    }

    internal func beginTerminalTaskUIPublicationSuppression() {
        terminalTaskUIPublicationSuppressionDepth += 1
    }

    internal func endTerminalTaskUIPublicationSuppression() {
        precondition(terminalTaskUIPublicationSuppressionDepth > 0)
        terminalTaskUIPublicationSuppressionDepth -= 1
        guard terminalTaskUIPublicationSuppressionDepth == 0 else { return }
        refreshPendingOutboxCount()
        refreshPendingPairingState()
        refreshHistoricalBackfillPublishedStateIfAllowed()
        isSyncing = false
        isCheckingConnection = false
        if pairingTask == nil {
            isPairing = false
        }
    }

    internal enum ConnectionTransitionPurpose {
        case replace, disconnect, cancelPairing
    }

    internal func performTerminalConnectionTransitionWhileHoldingRequestGate<Result>(
        cancelPairingOperation: Bool,
        purpose: ConnectionTransitionPurpose = .replace,
        advanceGeneration: Bool = true,
        recoverCommittedReceiverRemoval: Bool = false,
        diagnosePairingCommitBarriers: Bool = false,
        commit: @escaping @MainActor (String) async throws -> Result
    ) async throws -> (
        result: Result,
        committedGeneration: String,
        postCommitRecoveryRequired: Bool
    ) {
        let outboxIdentityAdmissionWasReady = outboxIdentityMigrationReady
        let originalGeneration = settingsStore.receiverSettingsGenerationToken
        // Reject known queued work before stopping a writer that can still finish
        // a receiver-accepted response under the current generation.
        do {
            try requireTrustedEmptyOutboxForConnectionTransition(
                outboxIdentityAdmissionWasReady: outboxIdentityAdmissionWasReady,
                expectedGeneration: originalGeneration,
                recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval,
                diagnosePairingCommitBarriers: diagnosePairingCommitBarriers
            )
        } catch {
            if (try? outbox?.hasPendingDirectSleepCleanup()) == true {
                await restorePrivateStorageAdmissionAfterFailedConnectionTransition()
            }
            throw error
        }
        let resumeDiagnostics = automaticSyncDiagnosticStore.suspendRecording()
        defer { resumeDiagnostics() }
        invalidateActivityDiagnostics()
        beginTerminalTaskUIPublicationSuppression()
        if cancelPairingOperation {
            await cancelPairingOperationIfNeeded()
        }
        var previousBindingID: String?
        let transition: (result: Result, committedGeneration: String)
        do {
            transition = try await connectionTerminalBarrier.performRecovery(
            closeAdmission: {
                previousBindingID = self.settingsStore.receiverBindingID
                self.privateStorageAdmissionReady = false
                self.outboxIdentityMigrationReady = false
                self.automaticSyncRuntime?.stopAdmission()
            },
            cancelAndAwaitPairing: {
                if cancelPairingOperation {
                    await self.cancelPairingOperationIfNeeded()
                }
            },
            cancelAndAwaitForegroundPayloads: {
                await self.cancelAndAwaitForegroundPayloadTasks()
            },
            drainBackgroundPayloads: {
                if let terminalBackgroundPayloadDrain = self.terminalBackgroundPayloadDrain {
                    return await terminalBackgroundPayloadDrain()
                }
                return await self.drainBackgroundPayloadCancellation()
            },
            commit: {
                guard self.settingsStore.receiverSettingsGenerationToken == originalGeneration,
                      self.settingsStore.receiverBindingID == previousBindingID else {
                    throw ReceiverSettingsGenerationError.staleGeneration
                }
                try self.requireTrustedEmptyOutboxForConnectionTransition(
                    outboxIdentityAdmissionWasReady: outboxIdentityAdmissionWasReady,
                    expectedGeneration: originalGeneration,
                    recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval,
                    diagnosePairingCommitBarriers: diagnosePairingCommitBarriers
                )
                // Pending pairing can commit before bootstrap opens upload
                // admission. Migrate a legacy FIFO under its original binding.
                if !recoverCommittedReceiverRemoval {
                    let binding = try self.settingsStore.ensureAtomicConnectionRecord()
                    guard let outbox = self.outbox else { throw ReceiverPairingStateError.outboxUnavailable }
                    // A Direct disconnect may resume between its marker writes
                    // and credential removal. Verify authority after the drain.
                    let cancellingDirect = try purpose == .cancelPairing
                        && self.pairingCoordinator.isCancellingDirectConnection(expectedGeneration: originalGeneration)
                    if purpose != .disconnect && !cancellingDirect {
                        try self.pairingStateStore.prepareObservationOrder(in: outbox, binding: binding)
                    }
                    if diagnosePairingCommitBarriers, binding != nil, try outbox.hasIssuedObservation(),
                       try !self.pairingCoordinator.pendingCredentialIsPromoted() {
                        throw ReceiverPairingStateError.orderedSource
                    }
                }
                // With admission closed and drained, keep this check and any
                // preliminary generation write in the same MainActor turn.
                let expectedGeneration: String
                if advanceGeneration {
                    do {
                        expectedGeneration = try self.settingsStore.invalidateReceiverSettingsGeneration(
                            expectedGeneration: originalGeneration
                        )
                    } catch {
                        if diagnosePairingCommitBarriers {
                            throw ReceiverPairingCommitBarrierError.generationInvalidationFailed
                        }
                        throw error
                    }
                } else {
                    expectedGeneration = originalGeneration
                }
                let result = try await commit(expectedGeneration)
                self.invalidateActivityDiagnostics()
                let committedBindingID = self.settingsStore.receiverBindingID
                if committedBindingID == nil {
                    // Credentials are already gone. Admission below retries any
                    // interrupted cleanup without reopening the previous scope.
                    do { try self.sleepManifestStore?.retireHeaderForDisconnect() }
                    catch { self.privateStorageAdmissionReady = false }
                }
                if committedBindingID != previousBindingID {
                    self.sleepSourceKey = nil
                    do {
                        try self.cursorStore?.resetAll()
                        self.cursorStateNeedsRecovery = false
                    } catch {
                        self.cursorStore = nil
                        self.cursorStateNeedsRecovery = false
                        self.hasTransientPrivateStorageFailure = true
                        self.privateStorageAdmissionReady = false
                    }
                    self.coreLaneUploadProofStore.resetAll()
                    self.historicalBackfillStateStore.reset()
                    self.refreshHistoricalBackfillPublishedStateIfAllowed()
                }
                return (
                    result: result,
                    committedGeneration: self.settingsStore.receiverSettingsGenerationToken
                )
            }
            )
        } catch {
            endTerminalTaskUIPublicationSuppression()
            await restorePrivateStorageAdmissionAfterFailedConnectionTransition()
            if diagnosePairingCommitBarriers,
               error as? ReceiverConnectionTerminalBarrierError
                == .backgroundPayloadCancellationNotFinalized {
                throw ReceiverPairingCommitBarrierError
                    .backgroundPayloadCancellationNotFinalized
            }
            throw error
        }
        endTerminalTaskUIPublicationSuppression()
        do {
            try await preparePrivateStorageForUploadAdmission()
        } catch {
            privateStorageAdmissionReady = false
            outboxIdentityMigrationReady = false
            return (
                result: transition.result,
                committedGeneration: transition.committedGeneration,
                postCommitRecoveryRequired: true
            )
        }
        return (
            result: transition.result,
            committedGeneration: transition.committedGeneration,
            postCommitRecoveryRequired: false
        )
    }

    private func restorePrivateStorageAdmissionAfterFailedConnectionTransition() async {
        do {
            if try pairingCoordinator.hasPendingCancellationRecovery() {
                privateStorageAdmissionReady = false
                outboxIdentityMigrationReady = false
                return
            }
            try await preparePrivateStorageForUploadAdmission()
        } catch is FileOutbox.MissingObservationOrder {
            // Queue identity passed validation before the order check. Keep
            // disconnect available after an interrupted drain or replacement.
            privateStorageAdmissionReady = false
        } catch {
            privateStorageAdmissionReady = false
            outboxIdentityMigrationReady = false
        }
    }

    internal func cancelAndAwaitForegroundPayloadTasks() async {
        let catchUpTask = foregroundCatchUpTask
        foregroundCatchUpTask = nil
        catchUpTask?.cancel()
        let activeSyncTasks = Array(trackedSyncTasks.values)
        trackedSyncTasks.removeAll()
        activeSyncTasks.forEach { $0.cancel() }
        for task in activeSyncTasks {
            await task.value
        }
        await catchUpTask?.value
    }

    internal func drainTerminalBackgroundPayloadCancellation() async -> Bool {
        let completionBarrier = AsyncCompletionBarrier<UUID>()
        let operationID = UUID()
        let result = TerminalBackgroundPayloadDrainResult()
        let drainTask = Task { @MainActor [self] in
            if let terminalBackgroundPayloadDrain {
                result.value = await terminalBackgroundPayloadDrain()
            } else {
                result.value = await drainBackgroundPayloadCancellation()
            }
            await completionBarrier.complete(operationID)
        }
        let completed = await completionBarrier.wait(
            for: Set([operationID]),
            timeout: TimeInterval(terminalRecoveryDrainTimeoutNanoseconds) / 1_000_000_000
        )
        guard completed else {
            drainTask.cancel()
            return false
        }
        return result.value
    }

    internal func drainBackgroundPayloadCancellation() async -> Bool {
        #if os(iOS)
        await cancelBackgroundOutboxSchedulingIfNeeded()
        if let platformBackgroundPayloadDrain {
            return await platformBackgroundPayloadDrain()
        }
        let cancellationResult = await BackgroundURLSessionOutboxUploader.shared
            .cancelPendingUploads()
        let legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
            .cancelInheritedLegacyUploads()
        let hasPendingUploadTasks = await BackgroundURLSessionOutboxUploader.shared
            .hasPendingUploadTasks()
        return BackgroundUploadCancellationPolicy.canBeginDirectTransfer(
            cancellationWasFullyFinalized: cancellationResult.fullyFinalized
                && legacyCancellationResult.fullyFinalized,
            hasPendingUploadTasks: hasPendingUploadTasks
        )
        #else
        return true
        #endif
    }

    func dismissPairingInputError() {
        guard pairingInputError != nil else { return }
        statusIsError = false
        statusMessage = "Enter a private setup link or an invitation code."
    }

    func importPairingText() async {
        await runTrackedPairingOperation { [weak self] in
            await self?.performImportPairingText()
        }
    }

    private func performImportPairingText() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        setupLinkReplacementFailure = nil
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before importing a new setup link."
            return
        }
        guard !isPairing else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        let trimmed = pairingImportText.trimmingCharacters(in: .whitespacesAndNewlines)
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let material = try ReceiverPairingMaterial.decode(trimmed)
            try await applyPairingMaterial(material)
            pairingImportText = ""
        } catch {
            publishPairingFailure("Setup link import failed", error: error)
        }
    }

    func importPairingURL(_ url: URL) async {
        guard !taskUIPublicationIsSuppressed else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        let pendingPairingExists: Bool
        do {
            pendingPairingExists = try pairingCoordinator.hasPendingPairing()
        } catch {
            hasPendingPairing = true
            publishPairingFailure(
                "Could not read the saved pending pairing. Recover private storage before opening another setup link."
            )
            return
        }
        let matchesPendingBootstrapInvitation: Bool
        do {
            let material = try ReceiverPairingMaterial(deepLink: url)
            if case .invitation(let invitation) = material {
                matchesPendingBootstrapInvitation = (
                    try pairingCoordinator.pendingPairingMatches(invitation)
                )
            } else {
                matchesPendingBootstrapInvitation = false
            }
        } catch {
            matchesPendingBootstrapInvitation = false
        }
        let decision = ReceiverIncomingPairingPolicy.decision(
            hasPendingPairing: pendingPairingExists,
            matchesPendingInvitation: matchesPendingBootstrapInvitation
        )
        switch decision {
        case .rejectDifferentPending:
            hasPendingPairing = true
            automaticSyncRuntime?.stopAdmission()
            publishPairingFailure(
                "A different pairing is already pending. Retry it, or clear the pending pairing and saved connection before opening this setup link again."
            )
            return
        case .resumeMatchingPending:
            await bootstrap()
            return
        case .importIncoming:
            await bootstrap()
        }
        await runTrackedPairingOperation { [weak self] in
            await self?.performImportPairingURL(url)
        }
    }

    private func performImportPairingURL(_ url: URL) async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        setupLinkReplacementFailure = nil
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before opening a new setup link."
            return
        }
        guard !isPairing else { return }
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let material = try ReceiverPairingMaterial(deepLink: url)
            try await applyPairingMaterial(material)
        } catch {
            publishPairingFailure("Setup link failed", error: error)
        }
    }

    func redeemManualPairing() async {
        await runTrackedPairingOperation { [weak self] in
            await self?.performRedeemManualPairing()
        }
    }

    private func performRedeemManualPairing() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before entering a new setup code."
            return
        }
        guard !isPairing else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let manualPairing = try ReceiverManualPairing(
                serverURLString: manualPairingServer,
                invitationCode: manualPairingCode
            )
            statusIsError = false
            statusMessage = "Redeeming temporary pairing invitation..."
            hasPendingPairing = true
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.pair(
                    manualPairing: manualPairing,
                    expectedGeneration: expectedGeneration
                )
            }
            let credential = transition.result
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
            manualPairingServer = ""
            manualPairingCode = ""
        } catch {
            publishPairingFailure("Manual pairing failed", error: error)
        }
    }

    private func applyPairingMaterial(_ material: ReceiverPairingMaterial) async throws {
        switch material {
        case .legacy(let bundle):
            if hasPendingPairing {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            guard try !settingsStore.receiverSettingsAreCleared() else {
                throw ReceiverPairingStateError.enrollmentRequired
            }
            let isReplacingConnection = receiverSettingsSaved
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            do {
                let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                    cancelPairingOperation: false,
                    diagnosePairingCommitBarriers: true
                ) { expectedGeneration in
                    guard let outbox = self.outbox else { throw ReceiverPairingStateError.outboxUnavailable }
                    if try outbox.hasIssuedObservation() {
                        throw ReceiverPairingStateError.orderedSource
                    }
                    try self.settingsStore.saveImportedCredential(
                        receiverURLString: bundle.receiverURLString,
                        bearerToken: bundle.bearerToken,
                        expectedGeneration: expectedGeneration,
                        rotateBindingID: true
                    )
                }
                try requireCommittedConnectionGenerationWhileHoldingRequestGate(
                    transition.committedGeneration
                )
                applyCommittedPairingConnection(
                    receiverURL: bundle.receiverURLString,
                    token: bundle.bearerToken,
                    label: bundle.label,
                    previousGeneration: previousGeneration
                )
            } catch let error as ReceiverPairingCommitBarrierError
                where isReplacingConnection && error == .backgroundPayloadCancellationNotFinalized {
                setupLinkReplacementFailure =
                    "Background upload cleanup is still in progress. Your saved connection was not replaced. Try again after cleanup finishes."
                throw error
            }
        case .invitation(let invitation):
            let pendingPairingExists = try pairingCoordinator.hasPendingPairing()
            let matchesPendingInvitation: Bool
            if pendingPairingExists {
                matchesPendingInvitation =
                    try pairingCoordinator.pendingPairingMatches(invitation)
            } else {
                matchesPendingInvitation = false
            }
            let hasPendingCancellationRecovery =
                try pairingCoordinator.hasPendingCancellationRecovery()
            guard !hasPendingCancellationRecovery,
                  !pendingPairingExists || matchesPendingInvitation else {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            let preservesPendingNativeAuthority =
                pendingPairingExists
                && matchesPendingInvitation
                && invitation.mailboxBootstrap != nil
            statusIsError = false
            statusMessage = "Redeeming temporary pairing invitation..."
            hasPendingPairing = true
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                advanceGeneration: try !preservesPendingNativeAuthority && !pairingCoordinator.pendingCredentialIsPromoted(),
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.pair(
                    invitation: invitation,
                    expectedGeneration: expectedGeneration
                )
            }
            let credential = transition.result
            let committedGeneration = transition.committedGeneration
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
        }
    }

    private func applyCommittedPairingCredential(
        _ credential: ReceiverPairingCredential,
        previousGeneration: String
    ) {
        applyCommittedPairingConnection(
            receiverURL: credential.receiverURLString,
            token: credential.bearerToken,
            label: credential.label,
            previousGeneration: previousGeneration,
            usesMailbox: credential.mailboxIdentity != nil
        )
        refreshPendingPairingState()
    }

    private func applyCommittedPairingConnection(
        receiverURL: String,
        token: String,
        label: String,
        previousGeneration: String,
        usesMailbox: Bool = false
    ) {
        pairingFailurePresentation = nil
        pairingInputError = nil
        setupLinkReplacementFailure = nil
        receiverURLString = receiverURL
        bearerToken = token
        reloadCommittedReceiverSettings()
        let connectionChanged =
            settingsStore.receiverSettingsGenerationToken != previousGeneration
        activateAutomaticSyncIfReady(scheduleOutbox: !connectionChanged)
        if connectionChanged {
            reschedulePendingBackgroundOutboxUploadsAfterReceiverChange()
        }
        if outboxIdentityMigrationReady, settingsStore.healthUploadBindingID == nil {
            statusIsError = false
            statusMessage = describe(ReceiverPairingStateError.enrollmentRequired)
        } else if outboxIdentityMigrationReady {
            statusIsError = false
            statusMessage = usesMailbox
                ? "Connected: \(label). Encrypted batches use this app's iCloud Public Documents mailbox; keys stay on this iPhone."
                : "Connected: \(label). The device credential is stored securely on this iPhone."
        } else {
            statusIsError = true
            statusMessage = "Connected: \(label), but uploads remain blocked until you delete the quarantined queued uploads."
        }
    }

    private func describePairingFailure(_ error: Error) -> String {
        if error is CancellationError {
            return describe(ReceiverPairingCommitBarrierError.cancelled)
        }
        if let redeemError = error as? ReceiverPairingRedeemError {
            return "\(redeemError.localizedDescription) | domain=ReceiverPairingRedeem | code=\(redeemError.diagnosticCode)"
        }
        return describe(error)
    }

    private func publishPairingFailure(_ message: String) {
        statusIsError = true
        statusMessage = message
        guard hasPendingPairing else { return }
        pairingFailurePresentation = CompanionPairingFailurePresentationState(
            rawFailure: message
        )
    }

    private func publishPairingFailure(_ prefix: String, error: Error) {
        publishPairingFailure("\(prefix): \(describePairingFailure(error))")
        pairingInputError = error as? ReceiverPairingBundleError
    }
}
