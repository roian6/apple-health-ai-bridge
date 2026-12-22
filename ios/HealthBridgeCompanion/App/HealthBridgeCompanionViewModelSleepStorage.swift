import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    private enum SleepPageProgress { case last, awaitingACK, committed }

    @discardableResult
    func syncRecentSleepSessions(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:],
        deferMissingProof: Bool = false,
        onPagePending: () -> Void = {}
    ) async -> Bool {
        var uploaded = false
        while true {
            var page = SleepPageProgress.last
            let result = await syncSleepPage(
                executionMode: executionMode, pendingGenerationRetirements: pendingGenerationRetirements,
                deferMissingProof: deferMissingProof, page: &page
            )
            uploaded = uploaded || result
            guard !Task.isCancelled, !statusIsError else { return result }
            if executionMode == .automatic {
                if page != .last { onPagePending() }
                return result
            }
            switch page {
            case .last:
                return uploaded
            case .committed:
                // Reopen the committed manifest. A deletion-only ACK also
                // advances its anchor, even though it reports no additions.
                continue
            case .awaitingACK:
                if settingsStore.activeTransport == .mailbox {
                    onPagePending()
                } else {
                    statusIsError = true
                    statusMessage = "Sleep sync paused. Retry the queued page before reading more changes."
                }
                return false
            }
        }
    }

    private func syncSleepPage(
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        deferMissingProof: Bool,
        page: inout SleepPageProgress
    ) async -> Bool {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return false
        }

        #if canImport(HealthKit)
        let callIdentity = (
            settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
            settingsStore.receiverURLString, bootstrapRetryGeneration, backgroundSyncPreferenceGeneration
        )
        var failureStage = AutomaticSyncDiagnosticFailureStage.store
        do {
            if !privateStorageAdmissionReady {
                try await preparePrivateStorageForUploadAdmission()
            }
            guard let sleepManifestStore else {
                statusIsError = true
                statusMessage = "Sleep sync is unavailable because its private manifest store could not be opened."
                return false
            }
            guard let outbox else {
                throw CompanionPrivateStorageError.outboxUnavailable
            }
            guard let sleepSourceKey else {
                throw KeychainReceiverTokenStoreError.unavailable
            }
            try outbox.requireUploadAdmission()
            let snapshot = MainActorBox(try sleepOperationSnapshot(
                store: sleepManifestStore, outbox: outbox, automatic: executionMode == .automatic
            ))
            let validateSnapshot = { @MainActor in
                try self.validateSleepOperation(snapshot.value, store: sleepManifestStore, outbox: outbox)
            }
            let pending: SleepSyncPendingTransition?
            do {
                pending = try await sleepManifestStore.loadPendingForSync(validate: validateSnapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try validateSnapshot()
                if let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                throw error
            }
            if let pendingTransition = pending {
                try validateSnapshot()
                let needsMigration: Bool
                do {
                    needsMigration = try await SleepSyncValueWork.run {
                        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: pendingTransition.payload)
                        return SleepSyncBatchFactory.requiresInstallationSourceMigration(
                            manifest: pendingTransition.manifest, pendingBatch: batch, expectedSourceKey: sleepSourceKey
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try validateSnapshot()
                    if let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                    throw error
                }
                let retainedDuringMigration = needsMigration
                    ? await backgroundOwnsSleepUpload(pendingTransition) : false
                try validateSnapshot()
                let matchesCurrentConnection =
                    settingsStore.receiverSettingsGenerationToken == pendingTransition.connectionGeneration
                    && settingsStore.receiverBindingID == pendingTransition.receiverBindingID
                    && target.generation == pendingTransition.connectionGeneration
                    && target.bindingID == pendingTransition.receiverBindingID
                if (needsMigration || !matchesCurrentConnection),
                   let hold = try sleepFinalizationHold(in: outbox) { throw hold }
                if (needsMigration || !matchesCurrentConnection),
                   try outbox.hasUncheckedDirectSleepAcknowledgment(for: pendingTransition) {
                    // The absent payload does not make an accepted journal obsolete.
                    // Only its original live scope can authorize cleanup.
                    refreshPendingOutboxCount()
                    statusIsError = true
                    statusMessage = "An accepted Sleep upload could not be finalized for this connection. Its recovery state was retained."
                    return false
                }
                if needsMigration {
                    if retainedDuringMigration {
                        statusIsError = true
                        statusMessage = "Waiting for background delivery to finish before migrating Sleep."
                        return false
                    }
                    if let itemID = pendingTransition.outboxItemID,
                       let obsoleteItem = try outbox.pendingItem(id: itemID) {
                        try outbox.invalidateSleep(obsoleteItem, matching: pendingTransition)
                        outbox.noteDiagnosticDelivery(itemID: obsoleteItem.id, outcome: .retired)
                    }
                    try sleepManifestStore.resetSynchronizationState()
                    _ = try sleepResetEpochStore.reserveEpoch(
                        after: pendingTransition.manifest.baselineResetEpoch ?? 0
                    )
                    snapshot.value.storage = try sleepManifestStore.revisionForSync()
                    snapshot.value.fifo = try outbox.pendingItems()
                    refreshPendingOutboxCount()
                } else {
                    if matchesCurrentConnection {
                        failureStage = .transport
                        let delivered = try await deliverPendingSleepTransition(
                            pendingTransition,
                            store: sleepManifestStore,
                            to: target,
                            executionMode: executionMode,
                            // This journal predates the current opportunity's read.
                            // Existing FIFO tokens remain valid; a recreated item
                            // cannot retire a newer generation it has not queried.
                            pendingGenerationRetirements: [:], page: &page
                        )
                        try requireCurrentPayloadDeliveryTarget(target)
                        if executionMode != .automatic {
                            return delivered
                        }
                        failureStage = .store
                        snapshot.value.storage = try sleepManifestStore.revisionForSync()
                        snapshot.value.fifo = try outbox.pendingItems()
                        let remaining = try await sleepManifestStore.loadPendingForSync(validate: validateSnapshot)
                        try validateSnapshot()
                        if remaining != nil {
                            return delivered
                        }
                    } else {
                        let trackedItemStillExists = try pendingTransition.outboxItemID.map { itemID in
                            try outbox.pendingItem(id: itemID) != nil
                        } ?? false
                        if trackedItemStillExists {
                            refreshPendingOutboxCount()
                            statusIsError = true
                            statusMessage = "A pending Sleep upload belongs to an earlier connection. It is quarantined and must be deleted before Sleep sync can continue."
                            return false
                        }
                        try validateSnapshot()
                        try sleepManifestStore.resetSynchronizationState()
                        snapshot.value.storage = try sleepManifestStore.revisionForSync()
                        refreshPendingOutboxCount()
                    }
                }
            }
            let validate = { @MainActor in
                try validateSnapshot()
                if let hold = try self.sleepFinalizationHold(in: outbox) { throw hold }
            }
            try validate()
            statusIsError = false
            statusMessage = "Reading anchored Sleep Analysis changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization([HealthBridgeHealthType.sleepAnalysis.typeCode])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.sleepAnalysis])
                }
            }
            try requireCurrentPayloadDeliveryTarget(target)
            let now = Date()
            let currentReceiverGeneration = settingsStore.receiverSettingsGenerationToken
            guard let currentReceiverBindingID = settingsStore.receiverBindingID else {
                throw CancellationError()
            }
            let currentHistoryDepth = healthHistoryDepth.sanitized
            let requestedHistoryStartDate = currentHistoryDepth.lowerBoundDate(
                now: now,
                calendar: utcCalendar()
            )
            let storedManifest = try await sleepManifestStore.loadHeaderForSync(validate: validate)
            if let storedManifest { snapshot.value.storage = storedManifest.revision }
            let sourceMigrationRequired = storedManifest?.consistentSource == false || storedManifest?.sourceKey != sleepSourceKey
            try validate()
            let baselineReservationRequired = storedManifest == nil
                || storedManifest?.receiverSettingsGeneration != currentReceiverGeneration
                || storedManifest?.historyDepth != currentHistoryDepth
                || storedManifest?.sourceKey != sleepSourceKey
                || storedManifest?.baselineResetEpoch == nil
                || sourceMigrationRequired
            let reservation: SleepSyncManifest?
            if baselineReservationRequired {
                let resetEpoch = try sleepResetEpochStore.plannedEpoch(
                    after: storedManifest?.baselineResetEpoch ?? 0
                )
                let canRetainIdentity = !sourceMigrationRequired
                    && storedManifest?.sourceKey == sleepSourceKey
                reservation = SleepSyncBatchFactory.makeManifestReservation(
                    receiverSettingsGeneration: currentReceiverGeneration,
                    historyDepth: currentHistoryDepth,
                    historyStartDate: requestedHistoryStartDate,
                    sourceKey: sleepSourceKey,
                    baselineResetEpoch: resetEpoch,
                    identityNamespace: canRetainIdentity
                        ? (storedManifest?.identityNamespace ?? UUID())
                        : UUID(),
                    nextRevisionSequence: canRetainIdentity
                        ? (storedManifest?.nextRevisionSequence ?? 1)
                        : 1
                )
                guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
                    throw CancellationError()
                }
            } else {
                reservation = nil
            }
            let readAnchor = baselineReservationRequired || storedManifest?.baselineResetPending == true
                ? nil : storedManifest?.anchorCursorValue
            let readStart = baselineReservationRequired ? requestedHistoryStartDate : storedManifest?.historyStartDate
            try validate()
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let changes: HealthKitAnchoredSleepChanges
            if let readAnchoredSleepChanges {
                HealthKitQueryAttempt.current?.markExecuted()
                changes = try await readAnchoredSleepChanges(readAnchor, readStart, now)
            } else {
                changes = try await HealthKitSleepReader().readAnchoredSleepChanges(
                    anchorCursorValue: readAnchor,
                    historyStartDate: readStart,
                    receivedAt: now
                )
            }
            try validate()
            try HealthKitSleepReader.validatePage(changes, after: readAnchor)
            let newestSampleEnd = try await SleepSyncValueWork.run { changes.addedSamples.map(\.end).max() }
            try validate()
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.sleepAnalysis.typeCode],
                hasRecords: !changes.addedSamples.isEmpty || !changes.deletedSamples.isEmpty,
                newestSampleEnd: newestSampleEnd,
                executionMode: executionMode
            )
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(currentReceiverGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            guard settingsStore.receiverBindingID == currentReceiverBindingID else {
                throw CancellationError()
            }
            failureStage = .encoding
            let plannedManifest: SleepSyncManifest?
            if let reservation {
                plannedManifest = reservation
            } else {
                plannedManifest = try await sleepManifestStore.loadManifestForSync(validate: validate)
                try validate()
            }
            let manifestPlan = SleepSyncBatchFactory.manifestPlan(
                plannedManifest,
                receiverSettingsGeneration: currentReceiverGeneration,
                historyDepth: currentHistoryDepth,
                requestedHistoryStartDate: requestedHistoryStartDate
            )
            guard manifestPlan.anchorCursorValue == readAnchor, manifestPlan.historyStartDate == readStart else {
                throw CancellationError()
            }
            let preparation = try await sleepSyncPreparer.prepare(
                plan: manifestPlan,
                changes: changes,
                receiverSettingsGeneration: currentReceiverGeneration,
                historyDepth: currentHistoryDepth,
                generatedAt: now,
                mailbox: target.route == .mailbox
            )
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(currentReceiverGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            guard settingsStore.receiverBindingID == currentReceiverBindingID else {
                throw CancellationError()
            }

            try validate()
            guard let preparation else {
                statusIsError = false
                statusMessage = "HealthKit returned no readable Sleep records. No deletion was inferred and no sleep anchor was advanced."
                return false
            }
            let transition = preparation.transition
            let batch = transition.batch
            let uploadedRecords = !batch.sleepSessions.isEmpty
            let hasRecordChanges = uploadedRecords || !batch.deletedRecords.isEmpty
            let uploadDescription = hasRecordChanges
                ? "\(batch.sleepSessions.count) sleep revision(s), \(batch.deletedRecords.count) sleep deletion(s)"
                : "sleep anchor cursor-only sync"
            statusMessage = target.uploadStatus(uploadDescription)
            let pendingTransition = SleepSyncPendingTransition(
                payload: preparation.payload,
                manifest: transition.manifest,
                receiverBindingID: currentReceiverBindingID,
                connectionGeneration: currentReceiverGeneration,
                mayHaveMoreChanges: changes.mayHaveMoreChanges ? true : nil
            )
            guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
                throw CancellationError()
            }
            failureStage = .store
            if baselineReservationRequired {
                guard let reservation = plannedManifest, let epoch = reservation.baselineResetEpoch else {
                    throw SleepResetEpochStoreError.invalidStoredEpoch
                }
                try sleepResetEpochStore.reservePlannedEpoch(epoch)
                snapshot.value.storage = try await sleepManifestStore.saveManifestForSync(reservation, validate: validate)
                try validate()
            }
            snapshot.value.storage = try await sleepManifestStore.savePendingForSync(pendingTransition, validate: validate)
            try validate()
            refreshPendingOutboxCount()
            failureStage = .transport
            return try await deliverPendingSleepTransition(
                pendingTransition,
                store: sleepManifestStore,
                to: target,
                executionMode: executionMode,
                // A full HealthKit page may have a successor. Its ACK can
                // checkpoint this page but cannot retire the observer yet.
                pendingGenerationRetirements: changes.mayHaveMoreChanges ? [:] : pendingGenerationRetirements,
                page: &page
            )
        } catch {
            guard !Task.isCancelled, terminalPayloadActionAdmissionIsOpen,
                  callIdentity == (
                    settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                    settingsStore.receiverURLString, bootstrapRetryGeneration, backgroundSyncPreferenceGeneration
                  ) else { return false }
            if let hold = error as? AcceptedFinalizationHold, let message = acceptedFinalizationRecoveryMessage {
                statusIsError = !(deferMissingProof && hold.reason == .proofMissing)
                statusMessage = message
                return false
            }
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Anchored sleep sync failed: \(describe(error))"
            return false
        }
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        return false
        #endif
    }

    private func deliverPendingSleepTransition(
        _ pendingTransition: SleepSyncPendingTransition,
        store: SleepSyncManifestStoring,
        to target: PayloadDeliveryTarget,
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        page: inout SleepPageProgress
    ) async throws -> Bool {
        guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
            throw CancellationError()
        }
        try requireCurrentPayloadDeliveryTarget(target)
        guard target.generation == pendingTransition.connectionGeneration,
              target.bindingID == pendingTransition.receiverBindingID else {
            throw CancellationError()
        }
        try requireCurrentConnectionGeneration(pendingTransition.connectionGeneration)
        let fullPage = pendingTransition.mayHaveMoreChanges == true
        page = fullPage ? .awaitingACK : .last

        guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
        var snapshot = try sleepOperationSnapshot(
            store: store, outbox: outbox, automatic: executionMode == .automatic
        )
        let validate = { @MainActor in
            try self.requireCurrentPayloadDeliveryTarget(target)
            try self.validateSleepOperation(snapshot, store: store, outbox: outbox)
        }
        @MainActor func finishAcceptedSleep(itemID: String) async throws {
            guard let cursorStore else { throw CompanionPrivateStorageError.cursorStoreUnavailable }
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: outbox, cursorStore: cursorStore, proofStore: coreLaneUploadProofStore,
                pendingGenerationStore: backgroundSyncStore
            )
            let finalized = try await withSleepStorageOrigin {
                try await finalizer.recoverDirectSleepAcknowledgment(
                    itemID: itemID, receiverBindingID: target.bindingID,
                    receiverGeneration: target.generation, sleepStore: store,
                    validate: {
                        try self.requireCurrentPayloadDeliveryTarget(target)
                        try self.validateSleepOperationContext(snapshot, store: store, outbox: outbox)
                    }
                )
            }
            guard finalized else {
                try validate()
                if try outbox.acceptedFinalizationHold(matching: (itemID, target.bindingID))?.reason == .proofMissing,
                   let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            snapshot.storage = try store.revisionForSync()
            snapshot.fifo = try outbox.pendingItems()
            try validate()
        }
        let (uploadedRecords, hasRecordChanges) = try await SleepSyncValueWork.run {
            let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: pendingTransition.payload)
            let uploaded = !(batch?.sleepSessions.isEmpty ?? true)
            return (uploaded, uploaded || !(batch?.deletedRecords.isEmpty ?? true))
        }
        try validate()
        var trackedTransition = pendingTransition
        let trackedItemExists = snapshot.fifo.contains { $0.id == pendingTransition.outboxItemID }
        // A scoped cleanup intent still owns its place in the FIFO. An older,
        // unchecked ACK can also need recovery after its payload was removed.
        if case .directHTTP = target.route,
           let itemID = pendingTransition.outboxItemID,
           try (outbox.hasDirectSleepCleanupIntent(
               itemID: itemID, receiverBindingID: target.bindingID, receiverGeneration: target.generation
           ) || (!trackedItemExists && outbox.hasUncheckedDirectAcknowledgment(
               itemID: itemID, receiverBindingID: target.bindingID
           ))) {
            try await finishAcceptedSleep(itemID: itemID)
            refreshPendingOutboxCount()
            if let hold = acceptedFinalizationHold, hold.reason == .proofMissing,
               hold.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) { throw hold }
            statusIsError = false
            if fullPage { page = .committed }
            statusMessage = "Recovered the accepted Sleep transition. Pending outbox: \(pendingOutboxCount)."
            return uploadedRecords
        }
        if let hold = try sleepFinalizationHold(in: outbox) { throw hold }
        if !trackedItemExists {
            let owned = await backgroundOwnsSleepUpload(trackedTransition)
            try validate()
            if let hold = try sleepFinalizationHold(in: outbox) { throw hold }
            if owned {
                statusMessage = "The Sleep upload is still owned by background delivery. Waiting for durable finalization before retrying."
                statusIsError = true
                return false
            }
            guard trackedTransition.payload.count <= target.byteLimit else { throw BatchSizeError.savedSleepTransitionTooLarge }
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            observeSleepEnqueueAttemptForTesting()
            #endif
            let enqueueResult = try outbox.enqueueIfAbsent(
                trackedTransition.payload,
                receiverIdentity: trackedTransition.receiverBindingID,
                pendingGenerationRetirements: pendingGenerationRetirements,
                direct: directPacker == nil && (target.route == .mailbox || !outbox.hasStagedSizeHold) ? nil : try DirectUploadLedger(
                    batches: [JSONDecoder().decode(HealthBridgeBatchV1.self, from: trackedTransition.payload)],
                    generation: target.generation, generations: pendingGenerationRetirements, checkpoints: []
                )
            )
            if enqueueResult.wasInserted, directPacker != nil {
                stage(.seal, HealthBridgeHealthType.sleepAnalysis.typeCode, at: Date())
            }
            snapshot.fifo = try outbox.pendingItems()
            trackedTransition = trackedTransition.assigningOutboxItemID(enqueueResult.item.id)
            snapshot.storage = try await withSleepStorageOrigin {
                try await store.savePendingForSync(trackedTransition, validate: validate)
            }
            try validate()
            refreshPendingOutboxCount()
            if enqueueResult.wasInserted {
                if directPacker != nil {
                    sealedSequences += 1
                    sealedFiles += 1
                }
                schedulePendingBackgroundOutboxUploadsIfAllowed()
            }
        }
        try validate()
        guard let outboxItemID = trackedTransition.outboxItemID else { throw CocoaError(.fileWriteUnknown) }
        if executionMode == .automatic, case .directHTTP = target.route {
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled and queued for background delivery. Pending outbox: \(pendingOutboxCount)."
            return false
        }
        if snapshot.fifo.first?.id != outboxItemID {
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled behind an earlier queued upload. Pending outbox: \(pendingOutboxCount)."
            return false
        }
        let upload: (
            summary: FileOutboxFlushSummary,
            lastDirectUploadResult: ReceiverUploadResult?,
            acceptedDirectItemIDs: Set<String>
        )
        do {
            upload = try await uploadPendingOutbox(outbox, to: target, executionMode: executionMode)
        } catch let conflict as RejectedSleepBaselineOutboxItem {
            try await recoverRejectedSleepBaseline(conflict)
            statusIsError = true
            statusMessage = "Receiver required a newer Sleep reset epoch. The rejected transition was retired crash-safely and a receiver-safe epoch was reserved."
            return false
        }
        try requireCurrentPayloadDeliveryTarget(target)
        try validateSleepOperationContext(snapshot, store: store, outbox: outbox)
        snapshot.fifo = try outbox.pendingItems()
        refreshPendingOutboxCount()
        if snapshot.fifo.contains(where: { $0.id == outboxItemID }) {
            guard try store.revisionForSync() == snapshot.storage else { throw CancellationError() }
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled and queued for FIFO retry. Pending outbox: \(pendingOutboxCount). \(Self.firstFailureSentence(upload.summary))"
            return false
        }
        if target.route == .mailbox {
            guard pendingTransition.hasFinalizedMailboxProof(
                try outbox.deliveryState(for: outboxItemID)
            ) else {
                throw CancellationError()
            }
        } else {
            guard upload.acceptedDirectItemIDs.contains(outboxItemID) else { throw CancellationError() }
        }
        snapshot.storage = try store.revisionForSync()
        let manifest = try await store.loadManifestForSync(validate: validate)
        let pending = try await store.loadPendingForSync(validate: validate)
        let complete = try await SleepSyncValueWork.run {
            pending == nil && manifest == pendingTransition.manifest
        }
        try validate()
        guard complete else { throw CancellationError() }
        if fullPage { page = .committed }
        statusIsError = false
        statusMessage = target.route == .mailbox || hasRecordChanges
            ? "Synced the durable authoritative sleep transition. Pending outbox: \(pendingOutboxCount)."
            : "Recorded the durable sleep anchor transition. Pending outbox: \(pendingOutboxCount)."
        return uploadedRecords
    }

    internal func retryPrivateStoreInitialization() throws {
        do {
            try settingsStore.ensureAtomicConnectionRecord()
            connectionStateNeedsRecovery = false
        } catch {
            if ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error) {
                connectionStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else {
                connectionStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
            }
            throw error
        }
        if cursorStore == nil {
            guard let cursorStoreFileURL else {
                cursorStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            do {
                cursorStore = try FileSyncCursorStore(fileURL: cursorStoreFileURL)
            } catch FileSyncCursorStoreError.invalidData {
                cursorStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
                throw FileSyncCursorStoreError.invalidData
            } catch {
                cursorStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
                throw error
            }
        }
        do {
            guard let cursorStore else {
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            try cursorStore.validateReadableAndWritable()
            cursorStateNeedsRecovery = false
        } catch FileSyncCursorStoreError.invalidData {
            cursorStore = nil
            cursorStateNeedsRecovery = true
            hasPendingPrivateStorageRecovery = true
            hasTransientPrivateStorageFailure = false
            throw FileSyncCursorStoreError.invalidData
        } catch {
            cursorStore = nil
            cursorStateNeedsRecovery = false
            hasTransientPrivateStorageFailure = true
            throw error
        }
        do {
            if sleepManifestStore == nil {
                guard let sleepManifestFileURL else {
                    throw CompanionPrivateStorageError.sleepManifestUnavailable
                }
                sleepManifestStore = try FileSleepSyncManifestStore(
                    fileURL: sleepManifestFileURL
                )
            }
            if outbox == nil {
                guard let outboxDirectoryURL else {
                    throw CompanionPrivateStorageError.outboxUnavailable
                }
                outbox = try FileOutbox(directory: outboxDirectoryURL)
                outbox?.recoverySettingsStore = settingsStore
                outbox?.automaticSyncDiagnosticStore = automaticSyncDiagnosticStore
            }
            guard let outbox else {
                throw CompanionPrivateStorageError.outboxUnavailable
            }
            guard !outbox.requiresLegacyDirectDrain else { throw FileOutboxCompatibilityError.unverifiedDirectLedger }
            let currentBearerToken = try settingsStore.loadBearerToken()
            let currentBindingID = settingsStore.receiverBindingID
            let mailboxBindingID = try Self.validatedMailboxBindingID(
                settingsStore: settingsStore,
                mailboxKeyStore: mailboxKeyStore,
                bearerToken: currentBearerToken
            )
            let hasHTTPSettings = Self.receiverSettingsAreComplete(
                urlString: settingsStore.receiverURLString,
                bearerToken: currentBearerToken
            )
            if let currentBindingID {
                guard hasHTTPSettings || mailboxBindingID == currentBindingID else {
                    throw KeychainReceiverTokenStoreError.invalidData
                }
                if hasHTTPSettings {
                    _ = try outbox.migrateLegacyHashedReceiverIdentities(
                        currentReceiverURLString: settingsStore.receiverURLString,
                        currentBearerToken: currentBearerToken,
                        currentBindingID: currentBindingID
                    )
                }
            }
            guard ReceiverOutboxAdmissionPolicy.isReady(
                pendingReceiverIdentities: try outbox.pendingItems().map(\.receiverIdentity),
                currentBindingID: currentBindingID,
                hasBearerToken: !currentBearerToken.isEmpty,
                committedMailboxBindingID: mailboxBindingID
            ) else {
                throw ReceiverOutboxIdentityError.unknownReceiverIdentity
            }
        } catch {
            outboxIdentityMigrationReady = false
            if error is FileOutboxCompatibilityError {
                hasTransientPrivateStorageFailure = false
                noteDirectHold(.legacyLedger)
            } else if ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error) {
                connectionStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else if error is ReceiverOutboxIdentityError {
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else {
                hasTransientPrivateStorageFailure = true
            }
            throw error
        }
        outboxIdentityMigrationReady = true
        hasPendingPrivateStorageRecovery = cursorStateNeedsRecovery || connectionStateNeedsRecovery
        hasTransientPrivateStorageFailure = false
    }

    internal func heldReceiptIDs(binding: String) throws -> Set<String> {
        #if os(iOS)
        return try backgroundUploader.heldReceiptIDs(binding: binding)
        #else
        return []
        #endif
    }

    private func backgroundOwnsSleepUpload(_ transition: SleepSyncPendingTransition) async -> Bool {
        guard let itemID = transition.outboxItemID else { return false }
        if let retainedBackgroundUploadOwnership {
            return await retainedBackgroundUploadOwnership(itemID, transition.connectionGeneration, transition.receiverBindingID)
        }
        #if os(iOS)
        return backgroundUploader.hasRetainedTaskOwnership(
            itemID: itemID, receiverGeneration: transition.connectionGeneration, receiverBindingID: transition.receiverBindingID
        )
        #else
        return false
        #endif
    }

    private func matchingPendingSleepOutboxItems(
        _ pendingTransition: SleepSyncPendingTransition,
        in outbox: FileOutbox
    ) async throws -> [FileOutboxItem] {
        let items = try outbox.pendingItems()
        let observeRead = observeSleepOutboxPayloadReadForTesting
        return try await SleepSyncValueWork.run {
            try items.compactMap { item in
                if item.id == pendingTransition.outboxItemID { return item }
                guard item.receiverIdentity == pendingTransition.receiverBindingID else { return nil }
                observeRead()
                return try Data(contentsOf: item.fileURL) == pendingTransition.payload ? item : nil
            }
        }
    }

    internal func observationOwner(_ binding: String) throws -> FileOutbox.ObservationOwner {
        try FileOutbox.ObservationOwner(
            installationID: pairingStateStore.existingInstallationID(), receiverBindingID: binding
        )
    }

    internal func preparePrivateStorageForUploadAdmission() async throws {
        privateStoragePreparations += 1
        defer { privateStoragePreparations -= 1 }
        privateStorageAdmissionReady = false
        try retryPrivateStoreInitialization()
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let sleepManifestStore else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        // A credential can commit before pending cleanup throws. The binding
        // may already match on retry, so refresh the source on every admission.
        let installationID = try pairingStateStore.loadOrCreateInstallationID()
        let sleepSourceKey = "apple_health.phone.\(installationID.lowercased())"
        try outbox.requireUploadAdmission()
        let binding = try settingsStore.ensureAtomicConnectionRecord()
        self.sleepSourceKey = binding == nil ? nil : sleepSourceKey
        if binding == nil { try sleepManifestStore.retireHeaderForDisconnect() }
        do {
            try pairingStateStore.prepareObservationOrder(in: outbox, binding: binding)
            missingObservationOrder = nil
        } catch let error as FileOutbox.MissingObservationOrder {
            missingObservationOrder = error
            throw error
        }
        // The installation identifier survives disconnect and cannot alone
        // authorize rebuilding the previous receiver's Sleep header.
        guard let receiverBindingID = binding else {
            legacySleepEvidence = nil
            privateStorageAdmissionReady = true
            refreshPendingOutboxCount()
            return
        }
        if settingsStore.activeTransport == .directHTTP {
            let recovery = try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox)
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: outbox,
                cursorStore: cursorStore,
                proofStore: coreLaneUploadProofStore,
                pendingGenerationStore: backgroundSyncStore
            )
            _ = try await withSleepStorageOrigin {
                try await finalizer.finalizeDirectAcknowledgments(
                    receiverBindingID: receiverBindingID,
                    receiverGeneration: recovery.generation,
                    sleepStore: sleepManifestStore,
                    validate: { try self.validateSleepOperationContext(recovery, store: sleepManifestStore, outbox: outbox) }
                )
            }
        }

        let snapshot = MainActorBox(try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox))
        let validate = { @MainActor in
            try self.validateSleepOperation(snapshot.value, store: sleepManifestStore, outbox: outbox)
        }
        @MainActor func migrationMustWait(for transition: SleepSyncPendingTransition, backgroundOwned: Bool) throws -> Bool {
            try validate()
            if try backgroundOwned || sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                privateStorageAdmissionReady = true
                refreshPendingOutboxCount()
                return true
            }
            guard try !outbox.hasUncheckedDirectSleepAcknowledgment(for: transition) else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            return false
        }
        var loadedTransition: SleepSyncPendingTransition?
        var header: SleepSyncHeader?
        legacySleepEvidence = nil
        do {
            header = try await sleepManifestStore.loadHeaderForSync(validate: validate)
            if let header { snapshot.value.storage = header.revision }
            try validate()
            loadedTransition = try await sleepManifestStore.loadPendingForSync(validate: validate)
            try validate()
            if try outbox.acceptedFinalizationHold()?.reason == .proofMissing {
                // Only the interrupted legacy ACK requires exact publication equality.
                let manifest = try await sleepManifestStore.loadManifestForSync(validate: validate)
                var evidence = LegacySleepEvidence.mismatch
                if let pending = loadedTransition, let id = pending.outboxItemID,
                   pending.receiverBindingID == snapshot.value.binding, pending.connectionGeneration == snapshot.value.generation,
                   pending.manifest.receiverSettingsGeneration == snapshot.value.generation,
                   pending.rejectedMinimumResetEpoch == nil,
                   try await SleepSyncValueWork.run({ manifest == pending.manifest }) {
                    evidence = .candidate(id)
                }
                try validate()
                legacySleepEvidence = (snapshot.value.storage, snapshot.value.binding, snapshot.value.generation, evidence)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try validate()
            guard try sleepFinalizationHold(in: outbox)?.reason == .proofMissing else { throw error }
            legacySleepEvidence = (snapshot.value.storage, snapshot.value.binding, snapshot.value.generation, .unreadable)
            loadedTransition = nil
        }
        try validate()
        if try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
            privateStorageAdmissionReady = true
            refreshPendingOutboxCount()
            return
        }
        if var pendingTransition = loadedTransition {
            if pendingTransition.outboxItemID == nil,
               let item = try await matchingPendingSleepOutboxItems(pendingTransition, in: outbox).first {
                try validate()
                pendingTransition = pendingTransition.assigningOutboxItemID(item.id)
                snapshot.value.storage = try await withSleepStorageOrigin {
                    try await sleepManifestStore.savePendingForSync(pendingTransition, validate: validate)
                }
                try validate()
                loadedTransition = pendingTransition
            }
            if let rejectedFloor = pendingTransition.rejectedMinimumResetEpoch {
                guard try !outbox.hasUncheckedDirectSleepAcknowledgment(for: pendingTransition) else {
                    throw FileOutboxCursorCheckpointError.pendingCommit
                }
                try await recoverRejectedSleepBaseline(
                    RejectedSleepBaselineOutboxItem(
                        itemID: pendingTransition.outboxItemID ?? "",
                        minimumResetEpoch: rejectedFloor
                    )
                )
                try validateSleepOperationContext(snapshot.value, store: sleepManifestStore, outbox: outbox)
                privateStorageAdmissionReady = true
                return
            }
            let transition = pendingTransition
            let needsMigration = try await SleepSyncValueWork.run {
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: transition.payload)
                return SleepSyncBatchFactory.requiresInstallationSourceMigration(
                    manifest: transition.manifest, pendingBatch: batch, expectedSourceKey: sleepSourceKey
                )
            }
            try validate()
            if needsMigration {
                let matchingItems = try await matchingPendingSleepOutboxItems(
                    pendingTransition,
                    in: outbox
                )
                try validate()
                let owned = await backgroundOwnsSleepUpload(pendingTransition)
                if try migrationMustWait(for: pendingTransition, backgroundOwned: owned) { return }
                _ = try sleepResetEpochStore.reserveEpoch(
                    after: pendingTransition.manifest.baselineResetEpoch ?? 0
                )
                for item in matchingItems {
                    try outbox.invalidateSleep(item, matching: pendingTransition)
                    outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .retired)
                }
                try sleepManifestStore.resetSynchronizationState()
                snapshot.value.storage = try sleepManifestStore.revisionForSync()
                snapshot.value.fifo = try outbox.pendingItems()
            }
        }

        if snapshot.value.storage.hasManifest, let header, header.sourceKey != sleepSourceKey || !header.consistentSource {
            if let loadedTransition {
                let owned = await backgroundOwnsSleepUpload(loadedTransition)
                if try migrationMustWait(for: loadedTransition, backgroundOwned: owned) { return }
            }
            _ = try sleepResetEpochStore.reserveEpoch(after: header.baselineResetEpoch ?? 0)
            try sleepManifestStore.resetSynchronizationState()
            snapshot.value.storage = try sleepManifestStore.revisionForSync()
        }
        try validate()
        privateStorageAdmissionReady = true
        refreshPendingOutboxCount()
    }

    internal func recoverRejectedSleepBaseline(
        _ rejection: RejectedSleepBaselineOutboxItem
    ) async throws {
        privateStorageAdmissionReady = false
        if let expectedGeneration = rejection.expectedGeneration {
            try requireCurrentConnectionGeneration(expectedGeneration)
        }
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let sleepManifestStore else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        let snapshot = try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox)
        try await withSleepStorageOrigin {
            try await SleepBaselineRejectionRecovery.recover(
                itemID: rejection.itemID,
                minimumResetEpoch: rejection.minimumResetEpoch,
                outbox: outbox,
                manifestStore: sleepManifestStore,
                epochStore: sleepResetEpochStore,
                validate: {
                    try self.validateSleepOperationContext(snapshot, store: sleepManifestStore, outbox: outbox)
                }
            )
        }
        try validateSleepOperationContext(snapshot, store: sleepManifestStore, outbox: outbox)
        privateStorageAdmissionReady = true
        refreshPendingOutboxCount()
    }

    internal struct SleepOperationSnapshot {
        let generation: String
        let binding: String?
        let url: String
        let retryGeneration: UInt64
        let preferenceGeneration: UInt64
        let recovery: Bool
        let terminalRequest: Bool
        let publicationSuppressed: Bool
        let admissionOpen: Bool
        let automatic: Bool
        var storage: SleepSyncStorageRevision
        var fifo: [FileOutboxItem]
    }

    internal func sleepOperationSnapshot(
        store: SleepSyncManifestStoring,
        outbox: FileOutbox,
        automatic: Bool = false
    ) throws -> SleepOperationSnapshot {
        SleepOperationSnapshot(
            generation: settingsStore.receiverSettingsGenerationToken,
            binding: settingsStore.receiverBindingID,
            url: settingsStore.receiverURLString,
            retryGeneration: bootstrapRetryGeneration,
            preferenceGeneration: backgroundSyncPreferenceGeneration,
            recovery: terminalRecoveryRequestIsActive,
            terminalRequest: terminalTransitionRequestIsActive,
            publicationSuppressed: taskUIPublicationIsSuppressed,
            admissionOpen: connectionTerminalBarrier.admissionIsOpen,
            automatic: automatic,
            storage: try store.revisionForSync(),
            fifo: try outbox.pendingItems()
        )
    }

    private func validateSleepOperationContext(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        guard terminalTransitionRequestIsActive == snapshot.terminalRequest,
              backgroundSyncPreferenceGeneration == snapshot.preferenceGeneration,
              !snapshot.automatic || backgroundSyncEnabled else {
            throw CancellationError()
        }
        try validateSleepOperationAuthority(snapshot, store: store, outbox: outbox)
    }

    internal func validateSleepOperationAuthority(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        try Task.checkCancellation()
        guard sleepManifestStore === store, self.outbox === outbox,
              settingsStore.receiverSettingsGenerationToken == snapshot.generation,
              settingsStore.receiverBindingID == snapshot.binding,
              settingsStore.receiverURLString == snapshot.url,
              bootstrapRetryGeneration == snapshot.retryGeneration,
              terminalRecoveryRequestIsActive == snapshot.recovery,
              taskUIPublicationIsSuppressed == snapshot.publicationSuppressed,
              connectionTerminalBarrier.admissionIsOpen == snapshot.admissionOpen else { throw CancellationError() }
        try outbox.requireUploadAdmission()
    }

    private func validateSleepOperation(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        try validateSleepOperationContext(snapshot, store: store, outbox: outbox)
        guard try store.revisionForSync() == snapshot.storage,
              try outbox.pendingItems() == snapshot.fifo else { throw CancellationError() }
    }

    internal static func sleepStorageMayNeedRecovery(
        in store: SleepSyncManifestStoring?
    ) -> Bool {
        store?.recoveryMayBeNeeded ?? true
    }

    private func sleepStorageMayNeedRecovery() -> Bool {
        Self.sleepStorageMayNeedRecovery(in: sleepManifestStore)
    }

    internal func trustedPendingOutboxCount() -> Int? {
        guard let outbox else { return nil }
        return try? outbox.pendingQueueSnapshot().count
    }

    internal func sleepFinalizationHold(in outbox: FileOutbox) throws -> AcceptedFinalizationHold? {
        do {
            let hold = try outbox.acceptedFinalizationHold()
            if !taskUIPublicationIsSuppressed, hold != acceptedFinalizationHold {
                acceptedFinalizationHold = hold
            }
            guard hold?.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) == true else {
                return nil
            }
            return hold
        } catch {
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = nil }
            throw error
        }
    }

    internal func refreshPendingOutboxCount() {
        guard !taskUIPublicationIsSuppressed else { return }
        do {
            let queue = try outbox?.pendingQueueSnapshot() ?? (items: [], count: 0)
            let generation = settingsStore.receiverSettingsGenerationToken
            hasPublishedMailboxItem = usesMailboxTransport && queue.items.contains { item in
                guard let state = item.deliveryState, state.ownership?.receiverGeneration == generation else {
                    return false
                }
                return state.phase == .published || state.phase == .providerObserved
            }
            pendingOutboxCount = queue.count
            refreshBackgroundActivity(pendingItems: queue.items)
            acceptedFinalizationHold = try outbox?.acceptedFinalizationHold()
        } catch FileOutboxCompatibilityError.unverifiedDirectLedger {
            privateStorageAdmissionReady = false
            automaticSyncRuntime?.suspendUploadAdmission()
            noteDirectHold(.legacyLedger)
        } catch {
            outbox = nil
            privateStorageAdmissionReady = false
            hasPublishedMailboxItem = false
            pendingOutboxCount = 0
            acceptedFinalizationHold = nil
            hasPendingSleepTransition = sleepStorageMayNeedRecovery()
            hasPendingOutboxDeletion = true
            return
        }
        hasPendingSleepTransition = sleepStorageMayNeedRecovery()
        hasPendingOutboxDeletion = outbox?.destructiveRecoveryIsRequested ?? true
    }

    // Local restoration only: no provider lookup, key creation or delivery.
    // HTTP-backed connections retain their existing admission path.
    internal static func validatedMailboxBindingID(
        settingsStore: ReceiverSettingsStore,
        mailboxKeyStore: MailboxKeyStore,
        bearerToken: String
    ) throws -> String? {
        guard !receiverSettingsAreComplete(
            urlString: settingsStore.receiverURLString,
            bearerToken: bearerToken
        ) else { return nil }
        let generation = settingsStore.receiverSettingsGeneration
        // currentConnectionRecordV2 validates canonical storage, identity keys,
        // binding and the matching active transport configuration.
        guard let record = try settingsStore.currentConnectionRecordV2(),
              record.activation == .paired(activeTransport: .mailbox),
              case .available(let identity) = record.mailboxIdentity else {
            return nil
        }
        let keys = try mailboxKeyStore.publicSummary()
        guard keys.state == .active,
              keys.signingKeyID == identity.deviceSigningKeyID,
              keys.agreementKeyID == identity.deviceAgreementKeyID,
              record.localScope.bindingID == identity.opaqueBinding else {
            throw ProductionMailboxDeliveryError.invalidIdentity
        }
        guard record.localScope.generation == generation,
              settingsStore.receiverSettingsGeneration == generation,
              settingsStore.receiverBindingID == record.localScope.bindingID else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        return record.localScope.bindingID
    }

    internal static func receiverSettingsAreComplete(
        urlString: String,
        bearerToken: String
    ) -> Bool {
        URL(string: urlString) != nil
            && !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    internal static func makeDefaultOutbox() -> FileOutbox? {
        guard let directory = defaultOutboxDirectoryURL() else { return nil }
        return try? FileOutbox(directory: directory)
    }

    internal static func defaultOutboxDirectoryURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("Outbox", isDirectory: true)
    }

    internal static func makeDefaultCursorStore() -> FileSyncCursorStore? {
        guard let fileURL = defaultCursorStoreFileURL() else { return nil }
        return try? FileSyncCursorStore(fileURL: fileURL)
    }

    internal static func defaultCursorStoreFileURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("sync-cursors.json")
    }

    internal static func makeDefaultSleepManifestStore() -> FileSleepSyncManifestStore? {
        guard let fileURL = defaultSleepManifestFileURL() else { return nil }
        return try? FileSleepSyncManifestStore(fileURL: fileURL)
    }

    internal static func defaultSleepManifestFileURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("sleep-sync-manifest-v1.json")
    }

}
