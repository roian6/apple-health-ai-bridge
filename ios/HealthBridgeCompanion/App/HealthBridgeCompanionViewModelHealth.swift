import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    func requestHealthPermissions() async {
        guard terminalUserActionAdmissionIsOpen else { return }
        defer { activateAutomaticSyncIfReady() }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                await self.performRequestHealthPermissionsWhileHoldingRequestGate()
            }
        } catch {
            return
        }
    }

    private func performRequestHealthPermissionsWhileHoldingRequestGate() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        guard !isRequestingHealthPermissions else { return }
        isRequestingHealthPermissions = true
        statusIsError = false
        healthPermissionNoticeIsError = false
        healthPermissionNotice = "Opening Apple Health permissions..."
        defer { isRequestingHealthPermissions = false }

        #if canImport(HealthKit)
        do {
            let requestedTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: enabledHealthPermissionTypeCodes
            )
            let authorizer = HealthStoreAuthorizer()
            try await authorizer.requestReadAuthorization(typeCodes: requestedTypeCodes)
            healthPermissionNotice = "Apple Health permission request completed for \(requestedTypeCodes.count) supported types currently available on this iPhone. Only data you allow in Apple Health can sync. Change individual access in Health > profile picture > Privacy > Apps > Health Bridge."
            healthPermissionRequestStore.recordCompletedRequest(
                runtimeTypeCodes: requestedTypeCodes
            )
            healthPermissionsRequested = true
            statusIsError = false
            if backgroundSyncEnabled {
                activateAutomaticSyncIfReady()
            }
        } catch {
            statusIsError = true
            statusMessage = "Apple Health permission failed."
            healthPermissionNoticeIsError = true
            healthPermissionNotice = "Apple Health permission failed: \(Self.userFriendlyErrorMessage(from: describe(error), context: .healthPermission))"
        }
        #else
        statusIsError = true
        statusMessage = "Apple Health is not available on this platform."
        healthPermissionNoticeIsError = true
        healthPermissionNotice = "Apple Health is not available on this platform."
        #endif
    }

    func sendConnectionTestBatch() async {
        do {
            try await runWithExclusiveDirectOutboxTransfer {
                await self.performSendConnectionTestBatch()
            }
        } catch is CancellationError {
            return
        } catch {
            statusIsError = true
            statusMessage = "Connection test could not acquire private storage access: \(describe(error))"
        }
    }

    private func performSendConnectionTestBatch() async {
        guard canSendConnectionTest, !Task.isCancelled else {
            statusIsError = true
            statusMessage = "Connection test stopped because receiver settings are no longer ready."
            return
        }
        guard let target = try? capturePayloadDeliveryTarget() else {
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return
        }

        do {
            statusIsError = false
            let uploadedDescription: String
            switch target.route {
            case .directHTTP(let url):
                statusMessage = "Sending receiver test to \(url.absoluteString)..."
                uploadedDescription = "Receiver accepted test batch via \(url.host() ?? url.absoluteString)"
            case .mailbox:
                statusMessage = "Queueing receiver test for encrypted iCloud mailbox publication..."
                uploadedDescription = "Receiver test batch"
            }
            let batch = ConnectionTestBatchFactory.make()
            let data = try encoder.encode(batch)
            let deliveryResult = try await uploadPayloadsWithOutbox([data], to: target)
            try requireCurrentConnectionGeneration(deliveryResult.connectionGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = deliveryResult.directUpload == nil && target.route != .mailbox
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: uploadedDescription,
                queuedDescription: "Receiver test batch queued behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
        } catch {
            statusIsError = true
            statusMessage = "Receiver test failed: \(describe(error))"
        }
    }

    @discardableResult
    func syncRecentStepCounts(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        let outcome = await performRecentStepCounts(
            executionMode: executionMode,
            pendingGenerationRetirements: pendingGenerationRetirements
        )
        return outcome.hasRecords
    }

    internal func performRecentStepCounts(
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> QuantitySyncOutcome {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return .failed
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading anchored Step Count changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization(["steps"])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.steps])
                }
            }
            let now = Date()
            let calendar = utcCalendar()
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let hasUploadedStepRecords = coreLaneUploadProofStore.hasUploadedRecords(
                lane: .steps,
                receiverBindingID: receiverBindingID
            )
            let storedAnchorCursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            )
            let sharedAnchor = CoreLaneSyncCursorPolicy.effectiveCursorValue(
                storedCursorValue: storedAnchorCursorValue,
                hasUploadedRecords: hasUploadedStepRecords
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                    sharedAnchor
                )
            )
            // Both routes finalize this bounded checkpoint only after receiver acceptance.
            // It must not establish the wider foreground checkpoint.
            let usesAutomaticFallback = !shouldPersistSharedProgress
            let checkpointKind = usesAutomaticFallback
                ? GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")
                : StepCountSyncBatchFactory.anchoredCursorKind
            let anchorCursorValue = usesAutomaticFallback ? try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID, sourceKey: sourceKey, cursorKind: checkpointKind
            ) : sharedAnchor
            let hasAnchorProgress = usesAutomaticFallback
                ? HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue)
                : hasUploadedStepRecords
            let storedBootstrapStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredStepSyncPolicy.bootstrapStartCursorKind
            )
            let queryPlan = AnchoredStepSyncPolicy.queryPlan(
                anchorCursorValue: anchorCursorValue,
                storedBootstrapStartValue: storedBootstrapStartValue,
                bootstrapLookbackDays: executionMode.cursorlessFallbackDays ?? AnchoredStepSyncPolicy.bootstrapLookbackDays,
                clampStoredBootstrapToLookback: executionMode == .automatic,
                now: now,
                calendar: calendar
            )
            if shouldPersistSharedProgress, let bootstrapStart = queryPlan.bootstrapStartToPersist {
                failureStage = .store
                try cursorStore.saveCursorValue(
                    HealthBridgeUTCFormatter.string(from: bootstrapStart),
                    receiverBindingID: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: AnchoredStepSyncPolicy.bootstrapStartCursorKind
                )
            }
            guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
            let observationOrder = try outbox.reserveDailyProjectionObservation(
                for: observationOwner(receiverBindingID), directTypes: target.route == .mailbox ? [] : ["steps"]
            )
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let changes: HealthKitAnchoredStepChanges
            if let readAnchoredStepChanges {
                changes = try await readAnchoredStepChanges(
                    anchorCursorValue, queryPlan.queryStart, now
                )
            } else {
                changes = try await HealthKitStepCountReader(calendar: calendar).readAnchoredStepChanges(
                    anchorCursorValue: anchorCursorValue,
                    predicateStart: queryPlan.queryStart,
                    receivedAt: now
                )
            }
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.steps.typeCode],
                hasRecords: !changes.stepSamples.isEmpty || !changes.deletedStepSamples.isEmpty,
                newestSampleEnd: changes.stepSamples.map(\.end).max(),
                executionMode: executionMode
            )
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let schedulesMailboxProjection = executionMode == .automatic && target.route == .mailbox
            failureStage = .store
            if schedulesMailboxProjection {
                guard try outbox.pendingItems().isEmpty else { return .failed }
            }
            guard !changes.stepSamples.isEmpty
                || !changes.deletedStepSamples.isEmpty
                || HealthKitAnchoredCursorPolicy.hasAdvanced(
                    from: anchorCursorValue,
                    to: changes.anchorCursorValue
                ) else {
                statusIsError = false
                statusMessage = "HealthKit step anchor is unchanged. Nothing sent."
                return .noPayload
            }
            let rawBatch = StepCountSyncBatchFactory.makeAnchoredStepBatch(
                changes: changes,
                generatedAt: now
            )
            let batch = try outbox.prepareProjectionRawBatches(
                [rawBatch], order: observationOrder, receiverBindingID: receiverBindingID,
                typeCode: "steps",
                fallbackStart: healthHistoryDepthStore.historyDepth.lowerBoundDate(now: now)
                    ?? queryPlan.queryStart ?? changes.windowStart,
                end: now, calendar: .current
            )[0]
            let uploadedRecords = !batch.samples.isEmpty

            guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                statusIsError = false
                statusMessage = "HealthKit returned no anchored step-count payload. Nothing sent."
                return .noPayload
            }
            guard uploadedRecords || hasAnchorProgress || !changes.deletedStepSamples.isEmpty else {
                statusIsError = false
                statusMessage = "HealthKit returned no readable Step Count records. Step cursor was not advanced so future Health permission changes can backfill history."
                return .noPayload
            }

            let uploadDescription = batch.samples.isEmpty && changes.deletedStepSamples.isEmpty
                ? "step anchor cursor-only sync"
                : "\(batch.samples.count) step add/update(s), \(changes.deletedStepSamples.count) step deletion(s)"
            statusMessage = target.uploadStatus(uploadDescription)
            failureStage = .encoding
            let payloads = try DirectBatchPacker.encodeRawQuantity(batch, byteLimit: target.byteLimit)
            // A valid step superseded by its deletion still needs a daily
            // turn after Mailbox ACK, without proving a shared upload.
            let hasSuppressedMailboxStep = schedulesMailboxProjection && usesAutomaticFallback
                && !rawBatch.supersededSampleIntervals.isEmpty
            let shouldPersistAnchorCursor = CoreLaneSyncCursorPolicy.shouldPersistCursor(
                uploadedRecords: uploadedRecords,
                hasUploadedRecords: hasAnchorProgress
            ) || hasSuppressedMailboxStep
            let cursorCheckpoint = shouldPersistAnchorCursor
                ? FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: checkpointKind,
                    cursorValue: changes.anchorCursorValue,
                    coreLaneUploadProof: shouldPersistSharedProgress && uploadedRecords ? .steps : nil
                )
                : nil
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            failureStage = .transport
            let deliveryResult = try await uploadPayloadsWithOutbox(
                payloads,
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                pendingGenerationRetirements: pendingGenerationRetirements
            ) {
                guard schedulesMailboxProjection, let cursorCheckpoint,
                      cursorCheckpoint.cursorValue != anchorCursorValue else { return }
                failureStage = .store
                try cursorStore.saveCursorValue(
                    "\(target.generation)\n\(cursorCheckpoint.cursorKind)\n\(cursorCheckpoint.cursorValue)",
                    receiverBindingID: receiverBindingID, sourceKey: sourceKey,
                    cursorKind: MailboxStepsProjectionTurn.cursorKind
                )
            }
            var canProjectBehindRaw = usesAutomaticFallback && target.route != .mailbox
            #if os(iOS)
            // A handed-off upload has no inline ACK pass. Start it immediately,
            // then journal daily coverage behind raw while the collector still
            // owns the FIFO. Only the daily ACK can retire this generation.
            if executionMode == .automatic, target.route != .mailbox,
               deliveryResult.directUpload == nil, await automaticDirectHandoff?() == true {
                canProjectBehindRaw = true
            }
            #endif
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            let resultDescription = batch.samples.isEmpty && changes.deletedStepSamples.isEmpty
                ? "Recorded step anchor cursor"
                : "Synced step changes: added/updated \(batch.samples.count), deleted \(changes.deletedStepSamples.count)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            return deliveryResult.directUpload == nil
                ? .queued(
                    hasRecords: uploadedRecords,
                    canProjectBehindRaw: canProjectBehindRaw
                )
                : .accepted(hasRecords: uploadedRecords)
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Step sync failed: \(describe(error))"
            return .failed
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
        return .failed
        #endif
    }

    @discardableResult
    func syncDailyActivityAggregates(
        typeCodes: [String] = DailyActivityAggregateSyncPolicy.defaultTypeCodes,
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        let outcome = await performDailyActivityAggregates(
            typeCodes: typeCodes,
            executionMode: executionMode,
            pendingGenerationRetirements: pendingGenerationRetirements
        )
        return outcome.hasRecords
    }

    #if canImport(HealthKit)
    private func readDailyStatistics(
        typeCodes: [String], start: Date, end: Date, calendar: Calendar
    ) async throws -> [HealthKitDailyActivityAggregate] {
        if let readDailyActivityAggregates, manualDirectForeground == nil {
            return try await readDailyActivityAggregates(typeCodes, start, end, calendar)
        }
        let reader = HealthKitGenericQuantityReader()
        return try await HealthKitGenericQuantityReader.collectDailyActivityAggregates(
            typeCodes: typeCodes, start: start, end: end
        ) { entry in
            guard self.canContinueManualDirect else { throw CancellationError() }
            if let read = self.readDailyActivityAggregates {
                return try await read([entry.typeCode], start, end, calendar)
            }
            return try await reader.readDailyActivityAggregates(entry: entry, start: start, end: end, calendar: calendar)
        }
    }
    #endif

    internal func performDailyActivityAggregates(
        typeCodes: [String],
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        projectionTurn: MailboxDailyProjectionTurn? = nil,
        validateDurableEnqueue: () throws -> Void = {}
    ) async -> QuantitySyncOutcome {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return .failed
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading HealthKit daily activity totals..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization(typeCodes)
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(typeCodes: typeCodes)
                }
            }
            let now = Date()
            let calendar = Calendar.current
            let observedHistory = healthHistoryDepthStore.historyDepth
            let end = now
            let startOfToday = calendar.startOfDay(for: now)
            let fallbackDays = executionMode.cursorlessFallbackDays ?? 14
            let fallbackStart = calendar.date(byAdding: .day, value: -fallbackDays, to: startOfToday)
                ?? now.addingTimeInterval(TimeInterval(-fallbackDays * 24 * 60 * 60))
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            try validateDurableEnqueue()
            let cursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: ForegroundSyncWindowPolicy.hasUsableCursorValue(
                    cursorValue,
                    before: end
                )
            )
            let replayStart = ForegroundSyncWindowPolicy.windowStart(
                fallbackStart: fallbackStart,
                end: end,
                cursorValue: cursorValue,
                replayOverlapDays: 3,
                alignToStartOfDay: true,
                calendar: calendar
            )
            guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
            let repairStart = try outbox.projectionRepairStart(
                receiverBindingID: receiverBindingID, sourceKey: sourceKey, typeCodes: typeCodes
            )
            let start = min(replayStart, repairStart ?? replayStart)
            if executionMode == .automatic, requiresHandoff, !canStartDirectRead { return .heldForProgress }
            let observationOrder = try outbox.reserveDailyProjectionObservation(
                for: observationOwner(receiverBindingID), directTypes: target.route == .mailbox ? [] : typeCodes
            )
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let aggregates: [HealthKitDailyActivityAggregate] = try await readDailyStatistics(
                typeCodes: typeCodes, start: start, end: end, calendar: calendar
            )
            guard canContinueManualDirect else { throw CancellationError() }
            noteAutomaticSyncQueryResult(
                checkedTypes: typeCodes,
                hasRecords: !aggregates.isEmpty,
                newestSampleEnd: nil, // Aggregate day boundaries are not newest-sample timestamps.
                executionMode: executionMode
            )
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            if target.route == .mailbox, stepsRawAndDailyCoverage != nil {
                failureStage = .store
                guard try outbox.pendingItems().isEmpty else { return .failed }
            }
            guard let aggregateBatch = DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
                aggregates: aggregates,
                typeCodes: typeCodes,
                windowStart: start,
                windowEnd: end,
                generatedAt: now
            ) else {
                statusIsError = false
                statusMessage = "No readable daily activity aggregate types are available. Nothing sent."
                return .failed
            }
            let hasValues = !aggregateBatch.samples.isEmpty
            try validateDurableEnqueue()
            if !hasValues, executionMode == .automatic { backgroundAutomaticSyncUnknownStatistics = true }
            try outbox.noteProjectionStatisticsWindow(
                batch: aggregateBatch, order: observationOrder, receiverBindingID: receiverBindingID,
                typeCodes: typeCodes, start: start, end: end, calendar: calendar,
                directGenerations: target.route == .mailbox ? [:] : pendingGenerationRetirements,
                history: observedHistory
            )
            var batch = aggregateBatch
            for typeCode in typeCodes {
                batch = try DailyProjectionObservation(
                    order: observationOrder, typeCode: typeCode,
                    statisticsWindow: HealthBridgeTimeWindow(
                        startTime: HealthBridgeUTCFormatter.string(from: start),
                        endTime: HealthBridgeUTCFormatter.string(from: end)
                    )
                ).appending(to: batch)
            }
            let coveredRetirements = try outbox.projectionRetirementsCovered(
                pendingGenerationRetirements, batch: batch, order: observationOrder,
                receiverBindingID: receiverBindingID
            )
            if executionMode == .automatic, coveredRetirements.count < pendingGenerationRetirements.count {
                backgroundAutomaticSyncUnknownStatistics = true
            }

            statusMessage = target.uploadStatus("\(batch.samples.count) daily activity total(s)")
            failureStage = .encoding
            let data = try encoder.encode(batch)
            let cursor = shouldPersistSharedProgress && hasValues
                ? batch.sync.cursors.first(where: {
                    $0.sourceKey == sourceKey
                        && $0.cursorKind == DailyActivityAggregateSyncPolicy.cursorKind
                })
                : nil
            let cursorCheckpoint = cursor.map {
                FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: $0.sourceKey,
                    cursorKind: $0.cursorKind,
                    cursorValue: $0.cursorValue
                )
            }
            failureStage = .transport
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                [data],
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                packQuantity: true,
                validateDurableEnqueue: validateDurableEnqueue,
                pendingGenerationRetirements: coveredRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                mailboxDailyProjectionWork: projectionTurn.map(MailboxDailyProjectionWork.projection)
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: "Synced \(batch.samples.count) daily activity total(s)",
                queuedDescription: "Queued \(batch.samples.count) daily activity total(s) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            if executionMode == .automatic, target.route != .mailbox {
                let covered = hasValues && coveredRetirements.count == pendingGenerationRetirements.count
                return .directObservation(
                    .sealedObservation(pendingGenerationRetirements, hasRecords: hasValues, eligible: covered), hasRecords: hasValues
                )
            }
            if !hasValues { return .noPayload }
            return deliveryResult.directUpload == nil
                ? .queued(hasRecords: true)
                : .accepted(hasRecords: true)
        } catch is AutomaticSyncProgressHold {
            return .heldForProgress
        } catch let failure as DurablePayloadEnqueueFailure where failure.underlyingError is AutomaticSyncProgressHold {
            return .heldForProgress
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Daily activity total sync failed: \(describe(error))"
            return .failed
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
        return .failed
        #endif
    }

    func syncRecentWorkouts() async {
        guard let target = try? capturePayloadDeliveryTarget() else {
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return
        }

        #if canImport(HealthKit)
        do {
            statusIsError = false
            statusMessage = "Reading workouts from HealthKit..."
            try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.workouts])
            let now = Date()
            let calendar = utcCalendar()
            let end = now
            let startOfToday = calendar.startOfDay(for: now)
            let fallbackStart = calendar.date(byAdding: .day, value: -14, to: startOfToday)
                ?? now.addingTimeInterval(-14 * 24 * 60 * 60)
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let cursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: "apple_health.phone",
                cursorKind: "foreground_workout_sync"
            )
            let start = ForegroundSyncWindowPolicy.windowStart(
                fallbackStart: fallbackStart,
                end: end,
                cursorValue: cursorValue,
                replayOverlapDays: 3,
                alignToStartOfDay: false,
                calendar: calendar
            )
            let workouts = try await HealthKitWorkoutReader().readWorkouts(start: start, end: end)
            try requireCurrentPayloadDeliveryTarget(target)
            let batch = WorkoutSyncBatchFactory.makeWorkoutBatch(
                workouts: workouts,
                windowStart: start,
                windowEnd: end,
                generatedAt: now
            )

            guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                statusIsError = false
                statusMessage = "HealthKit returned no workout sync payload for the selected sync window. Nothing sent."
                return
            }

            let uploadDescription = batch.workouts.isEmpty
                ? "workout cursor-only sync"
                : "\(batch.workouts.count) workouts"
            statusMessage = target.uploadStatus(uploadDescription)
            let data = try encoder.encode(batch)
            let cursor = batch.sync.cursors.first(where: {
                $0.sourceKey == "apple_health.phone"
                    && $0.cursorKind == "foreground_workout_sync"
            })
            let cursorCheckpoint = cursor.map {
                FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: $0.sourceKey,
                    cursorKind: $0.cursorKind,
                    cursorValue: $0.cursorValue
                )
            }
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                [data],
                to: target,
                cursorCheckpoint: cursorCheckpoint
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            let totalMinutes = batch.workouts.reduce(0) { $0 + $1.durationSeconds } / 60
            statusIsError = false
            let resultDescription = batch.workouts.isEmpty
                ? "Recorded workout sync cursor"
                : "Synced \(batch.workouts.count) workouts (\(totalMinutes) min)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
        } catch {
            statusIsError = true
            statusMessage = "Workout sync failed: \(describe(error))"
        }
        #else
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        #endif
    }

    @discardableResult
    func syncAnchoredWorkoutChanges(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return false
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading anchored workout changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization([HealthBridgeHealthType.workouts.typeCode])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.workouts])
                }
            }
            let now = Date()
            let calendar = utcCalendar()
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let hasUploadedWorkoutRecords = coreLaneUploadProofStore.hasUploadedRecords(
                lane: .workouts,
                receiverBindingID: receiverBindingID
            )
            let storedAnchorCursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: WorkoutSyncBatchFactory.anchoredCursorKind
            )
            let anchorCursorValue = CoreLaneSyncCursorPolicy.effectiveCursorValue(
                storedCursorValue: storedAnchorCursorValue,
                hasUploadedRecords: hasUploadedWorkoutRecords
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                    anchorCursorValue
                )
            )
            let storedBootstrapStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredWorkoutSyncPolicy.bootstrapStartCursorKind
            )
            let requestedHistoryStart: Date?
            if executionMode == .foreground {
                let depth = healthHistoryDepth.sanitized
                requestedHistoryStart = depth == .allAvailable
                    ? Date(timeIntervalSince1970: 0)
                    : depth.lowerBoundDate(now: now, calendar: calendar)
            } else {
                requestedHistoryStart = nil
            }
            let storedHistoryBackfillStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredWorkoutSyncPolicy.historicalBackfillCursorKind
            )
            let queryPlan = AnchoredWorkoutSyncPolicy.queryPlan(
                anchorCursorValue: anchorCursorValue,
                storedBootstrapStartValue: storedBootstrapStartValue,
                bootstrapLookbackDays: executionMode.cursorlessFallbackDays ?? AnchoredWorkoutSyncPolicy.bootstrapLookbackDays,
                clampStoredBootstrapToLookback: executionMode == .automatic,
                requestedHistoryStart: requestedHistoryStart,
                storedHistoryBackfillStartValue: storedHistoryBackfillStartValue,
                now: now,
                calendar: calendar
            )
            if shouldPersistSharedProgress, let bootstrapStart = queryPlan.bootstrapStartToPersist {
                try cursorStore.saveCursorValue(
                    HealthBridgeUTCFormatter.string(from: bootstrapStart),
                    receiverBindingID: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: AnchoredWorkoutSyncPolicy.bootstrapStartCursorKind
                )
            }
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let workoutReader = HealthKitWorkoutReader()
            let changes: HealthKitAnchoredWorkoutChanges
            if let readAnchoredWorkoutChanges {
                changes = try await readAnchoredWorkoutChanges(anchorCursorValue, queryPlan.queryStart, now)
            } else {
                changes = try await workoutReader.readAnchoredWorkoutChanges(
                    anchorCursorValue: anchorCursorValue,
                    predicateStart: queryPlan.queryStart,
                    receivedAt: now
                )
            }
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.workouts.typeCode],
                hasRecords: !changes.workouts.isEmpty || !changes.deletedWorkouts.isEmpty,
                newestSampleEnd: changes.workouts.map(\.end).max(),
                executionMode: executionMode
            )
            try requireCurrentPayloadDeliveryTarget(target)
            var payloads: [Data] = []
            var historicalWorkoutCount = 0
            var acknowledgedCoverageCandidate: Date?
            if let backfillStart = queryPlan.historicalBackfillStart,
               HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue) {
                failureStage = .read
                guard canContinueManualDirect else { throw CancellationError() }
                let historicalWorkouts: [HealthKitWorkoutSummary]
                if let readWorkoutHistory {
                    historicalWorkouts = try await readWorkoutHistory(backfillStart, now)
                } else {
                    historicalWorkouts = try await workoutReader.readWorkouts(start: backfillStart, end: now)
                }
                let backfillBatch = WorkoutSyncBatchFactory.makeWorkoutBatch(
                    workouts: historicalWorkouts,
                    windowStart: backfillStart,
                    windowEnd: now,
                    generatedAt: now,
                    cursorKind: AnchoredWorkoutSyncPolicy.historicalBackfillCursorKind
                )
                if !backfillBatch.workouts.isEmpty {
                    failureStage = .encoding
                    payloads += try WorkoutSyncBatchFactory.encodePayloads(backfillBatch, using: encoder)
                    historicalWorkoutCount = backfillBatch.workouts.count
                    acknowledgedCoverageCandidate = backfillStart
                }
            }
            let uploadedHistoricalWorkouts = historicalWorkoutCount > 0
            guard !changes.workouts.isEmpty
                || !changes.deletedWorkouts.isEmpty
                || uploadedHistoricalWorkouts
                || HealthKitAnchoredCursorPolicy.hasAdvanced(
                    from: anchorCursorValue,
                    to: changes.anchorCursorValue
                ) else {
                statusIsError = false
                statusMessage = "HealthKit workout anchor is unchanged. Nothing sent."
                return false
            }
            let batch = WorkoutSyncBatchFactory.makeAnchoredWorkoutBatch(
                changes: changes,
                generatedAt: now
            )
            let uploadedRecords = !batch.workouts.isEmpty
            if uploadedRecords, executionMode == .foreground, let bootstrapStart = queryPlan.queryStart {
                acknowledgedCoverageCandidate = bootstrapStart
            }

            if uploadedRecords || !batch.deletedRecords.isEmpty {
                failureStage = .encoding
                payloads += try WorkoutSyncBatchFactory.encodePayloads(batch, using: encoder)
            } else if !uploadedHistoricalWorkouts {
                guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                    statusIsError = false
                    statusMessage = "HealthKit returned no anchored workout payload. Nothing sent."
                    return false
                }
                guard hasUploadedWorkoutRecords else {
                    statusIsError = false
                    statusMessage = "HealthKit returned no readable Workout records. Workout cursor was not advanced so future Health permission changes can backfill history."
                    return false
                }
                failureStage = .encoding
                payloads += try WorkoutSyncBatchFactory.encodePayloads(batch, using: encoder)
            }

            let uploadDescription = uploadedHistoricalWorkouts
                ? "workout history backfill and anchor sync"
                : batch.workouts.isEmpty && batch.deletedRecords.isEmpty
                    ? "workout anchor cursor-only sync"
                    : "\(batch.workouts.count) workout add/update(s), \(batch.deletedRecords.count) workout deletion(s)"
            statusMessage = target.uploadStatus(uploadDescription)
            let anchorCountsAsUploaded = uploadedRecords || uploadedHistoricalWorkouts
            let shouldPersistAnchorCursor = shouldPersistSharedProgress
                && CoreLaneSyncCursorPolicy.shouldPersistCursor(
                    uploadedRecords: anchorCountsAsUploaded,
                    hasUploadedRecords: hasUploadedWorkoutRecords
                )
            let cursorCheckpoint = shouldPersistAnchorCursor
                ? FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: WorkoutSyncBatchFactory.anchoredCursorKind,
                    cursorValue: changes.anchorCursorValue,
                    coreLaneUploadProof: anchorCountsAsUploaded ? .workouts : nil,
                    workoutHistoryStart: acknowledgedCoverageCandidate
                )
                : nil
            failureStage = .transport
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                payloads,
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                pendingGenerationRetirements: pendingGenerationRetirements
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            let resultDescription = uploadedHistoricalWorkouts
                ? "Synced workout history backfill (\(historicalWorkoutCount) record(s)) and anchor changes"
                : batch.workouts.isEmpty && batch.deletedRecords.isEmpty
                    ? "Recorded workout anchor cursor"
                    : "Synced workout changes: added/updated \(batch.workouts.count), deleted \(batch.deletedRecords.count)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            return uploadedRecords || uploadedHistoricalWorkouts
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Anchored workout sync failed: \(describe(error))"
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

    private enum ErrorContext {
        case healthPermission
    }

    private static func userFriendlyErrorMessage(from diagnostic: String, context: ErrorContext) -> String {
        let message = diagnostic.lowercased()
        switch context {
        case .healthPermission:
            if message.contains("healthkit") || message.contains("apple health") {
                return "Apple Health permission could not be opened. Try again."
            }
            return "Permission request failed. Try again."
        }
    }

    internal func describe(_ error: Error) -> String {
        if let sizeError = error as? BatchSizeError { return sizeError.localizedDescription }
        if let missing = error as? FileOutbox.MissingObservationOrder { return missing.localizedDescription }
        if let pairing = error as? ReceiverPairingStateError { return pairing.localizedDescription }
        if let compatibility = error as? FileOutboxCompatibilityError { return compatibility.localizedDescription }
        if error is MailboxAckCheckpointWrite {
            return describe(BackgroundSyncSettingsStoreError.persistenceFailed)
        }
        if let mailboxError = error as? ProductionMailboxItemDeliveryError {
            return describe(mailboxError.phase)
        }
        if error is SleepStorageOperationFailure {
            return "Private Sleep synchronization state could not be persisted. Retry when private storage is available."
        }
        if let preflightError = error as? ReceiverPairingPreflightError {
            switch preflightError {
            case .mailboxKey(let failure):
                switch failure {
                case .keyMaterialLost:
                    return "Mailbox connection key material is unreadable or incomplete. | domain=ReceiverPairingPreflightError | code=mailbox_key_lost"
                case .keysRevoked:
                    return "Mailbox connection key material is revoked. | domain=ReceiverPairingPreflightError | code=mailbox_key_revoked"
                case .staleIdentity:
                    return "Mailbox connection key identity is stale. | domain=ReceiverPairingPreflightError | code=mailbox_key_stale_identity"
                case .malformedState:
                    return "Mailbox connection key state is malformed. | domain=ReceiverPairingPreflightError | code=mailbox_key_malformed"
                case .rollbackDetected:
                    return "Mailbox connection key rollback protection rejected the stored state. | domain=ReceiverPairingPreflightError | code=mailbox_key_rollback_detected"
                case .keychainLocked:
                    return "Mailbox connection key is unavailable while this iPhone is locked. | domain=ReceiverPairingPreflightError | code=mailbox_key_locked"
                case .keychainAccessDenied:
                    return "Mailbox connection key access was denied. | domain=ReceiverPairingPreflightError | code=mailbox_key_access_denied"
                case .keychainUnavailable:
                    return "Mailbox connection key storage is unavailable. | domain=ReceiverPairingPreflightError | code=mailbox_key_unavailable"
                }
            }
        }
        if let recoveryError = error as? MailboxKeyRecoveryError {
            switch recoveryError {
            case .receiverActivationNotUnpaired:
                return "Recovery requires an unpaired receiver activation."
            case .pairingOrTerminalTransitionPending:
                return "Recovery requires pairing and connection transitions to be clear."
            case .outboxStatusUnavailable:
                return "Recovery requires readable queued-upload status."
            case .outboxNotEmpty:
                return "Recovery requires an empty queued-upload store."
            case .operationActive:
                return "Recovery requires pairing and sync operations to be idle."
            case .lifecycleNotLost:
                return "Recovery is allowed only when mailbox connection key material is provably lost."
            }
        }
        if let barrierError = error as? ReceiverPairingCommitBarrierError {
            let detail: String
            switch barrierError {
            case .cancelled:
                detail = "Pairing commit was cancelled."
            case .generationInvalidationFailed:
                detail = "Saved connection generation could not be advanced."
            case .backgroundPayloadCancellationNotFinalized:
                detail = "Background upload cleanup is incomplete."
            case .outboxUnavailable:
                detail = "Queued-upload storage is unavailable."
            case .outboxUnreadable:
                detail = "Queued-upload storage could not be read."
            case .outboxIdentityAdmissionNotReady:
                detail = "Queued-upload identity admission is not ready."
            case .outboxNotEmpty:
                detail = acceptedFinalizationRecoveryMessage ?? "Queued uploads remain pending."
            case .outboxClearIntentActive:
                detail = "Queued-upload deletion is still pending."
            }
            return "\(detail) | domain=ReceiverPairingCommitBarrierError | code=\(barrierError.rawValue)"
        }
        if let receiverError = error as? ReceiverClientError {
            switch receiverError {
            case .emptyBearerToken:
                return "Connection key is missing. | domain=ReceiverClientError | code=missing_key"
            case .nonHTTPResponse:
                return "Health Bridge returned a non-HTTP response. | domain=ReceiverClientError | code=non_http_response"
            case .sleepBaselineResetEpochConflict(let minimumResetEpoch):
                return "Health Bridge requires a Sleep reset epoch above \(minimumResetEpoch). | domain=ReceiverClientError | code=sleep_epoch_conflict"
            case .unsuccessfulStatusCode(let statusCode, _):
                if statusCode == 401 {
                    return "Health Bridge rejected the saved connection key. Reconnect from a fresh setup link. | domain=ReceiverClientError | code=http_401"
                }
                if statusCode == 403 {
                    return "Health Bridge refused this saved connection. Reconnect from setup link or check server access. | domain=ReceiverClientError | code=http_403"
                }
                return "Health Bridge returned HTTP \(statusCode). | domain=ReceiverClientError | code=http_\(statusCode)"
            }
        }
        if let outboxError = error as? ReceiverOutboxIdentityError {
            switch outboxError {
            case .missingReceiverIdentity:
                return "Reconnect before sending queued uploads. | domain=ReceiverOutboxIdentityError | code=missing_receiver_identity"
            case .unknownReceiverIdentity:
                return "Queued uploads cannot be verified for this server. Reset private sync state before reconnecting. | domain=ReceiverOutboxIdentityError | code=unknown_receiver_identity"
            case .oldestItemBelongsToDifferentReceiver:
                return "Queued uploads belong to a different server. Reset private sync state before reconnecting. | domain=ReceiverOutboxIdentityError | code=different_receiver_identity"
            case .receiverTransitionRequiresEmptyOutbox:
                if let message = acceptedFinalizationRecoveryMessage {
                    return "\(message) Review Recovery in Settings. | domain=ReceiverOutboxIdentityError | code=transition_requires_empty_outbox"
                }
                return "Send queued uploads or reset private sync state before disconnecting or changing the server. | domain=ReceiverOutboxIdentityError | code=transition_requires_empty_outbox"
            }
        }
        if let authorizationError = error as? HealthKitAuthorizationError {
            switch authorizationError {
            case .healthDataUnavailable:
                return "Apple Health data is not available on this device. | domain=HealthKitAuthorizationError | code=health_data_unavailable"
            case .emptyReadTypeSet:
                return "No supported Apple Health data types are available to request on this device. | domain=HealthKitAuthorizationError | code=empty_read_type_set"
            }
        }
        if let stepError = error as? HealthKitStepCountReaderError {
            switch stepError {
            case .healthDataUnavailable:
                return "Apple Health Step Count data is not available on this device. | domain=HealthKitStepCountReaderError | code=health_data_unavailable"
            case .stepCountTypeUnavailable:
                return "Apple Health Step Count is not available on this device. | domain=HealthKitStepCountReaderError | code=step_count_type_unavailable"
            case .invalidWindow:
                return "Step Count sync range was invalid. | domain=HealthKitStepCountReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Step Count sync cursor could not be read. | domain=HealthKitStepCountReaderError | code=anchor_unavailable"
            }
        }
        if let workoutError = error as? HealthKitWorkoutReaderError {
            switch workoutError {
            case .healthDataUnavailable:
                return "Apple Health Workout data is not available on this device. | domain=HealthKitWorkoutReaderError | code=health_data_unavailable"
            case .invalidWindow:
                return "Workout sync range was invalid. | domain=HealthKitWorkoutReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Workout sync cursor could not be read. | domain=HealthKitWorkoutReaderError | code=anchor_unavailable"
            }
        }
        if let sleepError = error as? HealthKitSleepReaderError {
            switch sleepError {
            case .healthDataUnavailable:
                return "Apple Health Sleep data is not available on this device. | domain=HealthKitSleepReaderError | code=health_data_unavailable"
            case .sleepAnalysisTypeUnavailable:
                return "Apple Health Sleep Analysis is not available on this device. | domain=HealthKitSleepReaderError | code=sleep_type_unavailable"
            case .invalidWindow:
                return "Sleep sync range was invalid. | domain=HealthKitSleepReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Sleep sync cursor could not be read. | domain=HealthKitSleepReaderError | code=anchor_unavailable"
            }
        }
        if let quantityError = error as? HealthKitGenericQuantityReaderError {
            switch quantityError {
            case .healthDataUnavailable:
                return "Apple Health data is not available on this device. | domain=HealthKitGenericQuantityReaderError | code=health_data_unavailable"
            case .invalidWindow:
                return "Health data sync range was invalid. | domain=HealthKitGenericQuantityReaderError | code=invalid_window"
            case .emptyReadableTypeSet:
                return "No supported Apple Health data types are available for this sync. | domain=HealthKitGenericQuantityReaderError | code=empty_read_type_set"
            case .anchorUnavailable:
                return "Apple Health did not return an anchored quantity cursor. | domain=HealthKitGenericQuantityReaderError | code=anchor_unavailable"
            case .unsupportedCumulativeStatistics(let identifier):
                return "Apple Health does not support daily totals for \(identifier). Raw quantity sync remains supported. | domain=HealthKitGenericQuantityReaderError | code=unsupported_cumulative_statistics"
            }
        }
        let nsError = error as NSError
        var details = [error.localizedDescription]
        details.append("domain=\(nsError.domain)")
        details.append("code=\(nsError.code)")
        if let failureReason = nsError.localizedFailureReason, !failureReason.isEmpty {
            details.append("reason=\(failureReason)")
        }
        if let recoverySuggestion = nsError.localizedRecoverySuggestion, !recoverySuggestion.isEmpty {
            details.append("suggestion=\(recoverySuggestion)")
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details.append("underlying=\(underlying.domain)/\(underlying.code): \(underlying.localizedDescription)")
        }
        return details.joined(separator: " | ")
    }

}
