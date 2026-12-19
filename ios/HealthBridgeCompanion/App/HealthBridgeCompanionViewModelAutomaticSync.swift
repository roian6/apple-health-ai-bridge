import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    internal func directHighWater() throws -> Bool {
        guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
        let items = try outbox.pendingItems()
        let staged = directPacker?.files ?? []
        guard let scope = try settingsStore.directUploadSnapshot() else { throw CancellationError() }
        let rejected = try outbox.rejectedDirectPredecessors(generation: scope.generation)
        var blockedSequences = Set<String>()
        var count = staged.count
        var bytes = staged.reduce(0) { $0 + $1.payload.count }
        var heldCount = 0
        var heldBytes = 0
        if AutomaticReadPlan.highWater(files: count, bytes: bytes) { return true }
        for item in items {
            guard let size = try item.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return true }
            if item.receiverIdentity == scope.binding, let predecessor = rejected[item.id] {
                // Exempt at most four physical files and 8 MB. Charge every
                // excess byte, but a blocked tail has only one possible head,
                // even if a single atomic read produced eight or more pieces.
                if heldCount < 4, size <= 8_000_000 - heldBytes {
                    heldCount += 1
                    heldBytes += size
                    continue
                }
                if blockedSequences.insert(predecessor).inserted { count += 1 }
            } else {
                count += 1
            }
            bytes += size
            if AutomaticReadPlan.highWater(files: count, bytes: bytes) { return true }
        }
        return false
    }

    private func projectionPriorities(_ pending: [String: Int]) throws -> [String: AutomaticReadPriority] {
        guard let outbox, let binding = settingsStore.receiverBindingID else { return [:] }
        return try outbox.projectionProbePriorities(
            receiverBindingID: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            pending: pending, history: healthHistoryDepthStore.historyDepth, now: directRetryNow(),
            calendar: .current, unlockedAt: protectedDataUnlockedAt
        )
    }

    func selectAutomaticReads(_ continuation: [String], pending: [String: Int]) throws -> [String] {
        guard automaticDirectPendingTypes != nil, let outbox else { return continuation }
        var priorities = try backgroundSyncStore.speculativeReads(pending)
        priorities.merge(try projectionPriorities(pending)) { _, current in current }
        // A post-ACK reentry is part of the same opportunity. It may resolve a
        // dependency but must never refill the speculative budget.
        let deadlines = backgroundSyncStore.readDeadlines(pending, now: directRetryNow())
        let candidates = continuation.filter { type in
            guard deadlines[type] == nil else { return false }
            guard let reentry = automaticDirectReentryTypes else { return true }
            if type == "steps", let acknowledged = automaticDirectRawStepsGeneration,
               let live = pending[type], live < acknowledged { return false }
            return reentry.contains(type) && (priorities[type] != .probe || selectedProbes?.contains(type) == true)
        }
        let highWater = try directHighWater()
        let plan = AutomaticReadPlan(continuation: candidates, priorities: priorities, highWater: highWater)
        if selectedProbes == nil {
            stages(.pending, Set(pending.keys))
            stages(.waiting, plan.waitingForCoverage.union(deadlines.keys))
            stages(.dependency, Set(candidates).intersection(automaticDirectPendingTypes ?? []))
            stages(highWater ? .pressure : .budget, Set(candidates).subtracting(plan.ordered).subtracting(plan.waitingForCoverage))
            selectedProbes = plan.probes
            let deferred = requiresHandoff ? Set(plan.ordered)
                : Set(plan.ordered.filter { NutritionCompatibility.isNutrition($0) || $0 == "steps" })
            reservedDirectTurn = highWater && requiresHandoff ? nil : backgroundSyncStore.reserveDeferredTurn(
                plan.ordered, eligible: deferred.union(plan.probes).subtracting(automaticDirectPendingTypes ?? [])
            )
            outbox.automaticSyncDiagnosticDraft?.noteSelection(
                plan, highWater: highWater, held: automaticDirectPendingTypes ?? []
            )
        }
        var ordered = plan.ordered
        if let reservedDirectTurn, ordered.contains(reservedDirectTurn) {
            ordered = [reservedDirectTurn] + ordered.filter { $0 != reservedDirectTurn }
        }
        guard requiresHandoff else { return ordered }
        // A single read may consume all remaining files. Give an aged
        // dependency the first available slot before any such read starts.
        // Fresh discovery still yields to independent work.
        let independent = ordered.filter { !NutritionCompatibility.isNutrition($0) || $0 == reservedDirectTurn }
        return independent + ordered.filter { NutritionCompatibility.isNutrition($0) && $0 != reservedDirectTurn }
    }

    func processAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int]
    ) async -> AutomaticSyncTypeResult {
        if selectedProbes?.contains(typeCode) == true,
           (try? directHighWater()) != false, let generation = pendingGenerations[typeCode] {
            return .deferredCovering([typeCode: generation])
        }
        if directPacker != nil { collectingGenerations = pendingGenerations }
        let scope = automaticSyncConnectionGeneration
        stage(.selected, typeCode)
        let result = await collectAutomaticSyncType(typeCode, pendingGenerations: pendingGenerations)
        if result.query == .failed { stage(.queryFailed, typeCode) }
        if automaticReadWasLocked { stage(.locked, typeCode) }
        #if os(iOS)
        _ = await automaticDirectHandoff?()
        #endif
        guard !Task.isCancelled, scope == automaticSyncConnectionGeneration else { return .blocked }
        // An attempted limited-window lane goes to the back even if it is
        // still waiting on raw progress. Foreground reentry keeps its turn.
        if requiresHandoff { backgroundSyncStore.finishDeferredTurn(typeCode) }
        return result
    }

    private func collectAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int]
    ) async -> AutomaticSyncTypeResult {
        guard !Task.isCancelled,
              terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              backgroundSyncEnabled else {
            return .blocked
        }
        guard let generation = pendingGenerations[typeCode] else {
            return .noPayload
        }
        let exactGeneration = [typeCode: generation]
        // Manual reads use the serial FIFO. Until the receipt is resolved,
        // preserve observer debt and let Sync Now drain independent sealed files.
        if manualDirectPrepass && manualDirectReceiptHeld {
            return .deferredCovering(exactGeneration)
        }
        #if os(iOS)
        if automaticReadWasLocked, !UIApplication.shared.isProtectedDataAvailable {
            outbox?.automaticSyncDiagnosticDraft?.noteLocked()
            return .deferredCovering(exactGeneration)
        }
        #endif
        let runtimeEligibleTypeCodes = Set(automaticSyncSelectedEligibleTypeCodes())
        let plannedRetirementGenerations: [String: Int]
        if usesMailboxTransport, runtimeEligibleTypeCodes.contains(typeCode),
           typeCode != HealthBridgeHealthType.steps.typeCode,
           HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode) {
            plannedRetirementGenerations = pendingGenerations.filter {
                runtimeEligibleTypeCodes.contains($0.key)
                    && HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains($0.key)
                    && $0.key != HealthBridgeHealthType.steps.typeCode
            }
        } else {
            plannedRetirementGenerations = exactGeneration
        }
        var retirementGenerations = plannedRetirementGenerations
        var generationsClearedWithoutCollection: [String: Int] = [:]
        guard let outbox else { return .blocked }
        let usesMailbox = settingsStore.activeTransport == .mailbox
        let isRuntimeEligible: Bool
        do {
            if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode,
               try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                return .deferredCovering(exactGeneration)
            }
            if let reentryTypes = automaticDirectReentryTypes, !reentryTypes.contains(typeCode) {
                return .deferredCovering(exactGeneration)
            }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            outbox.automaticSyncDiagnosticDraft?.noteAttempt(typeCode: typeCode)
            #endif
            isRuntimeEligible = runtimeEligibleTypeCodes.contains(typeCode)
            if let pendingTypes = automaticDirectPendingTypes, pendingTypes.contains(typeCode) {
                return deferAutomaticDirectTypes(exactGeneration)
            }
            if usesMailbox {
                let heldTypeCodes = try automaticMailboxHeldTypeCodes(
                    Set(retirementGenerations.keys), in: outbox
                )
                retirementGenerations = retirementGenerations.filter {
                    !heldTypeCodes.contains($0.key)
                }
                generationsClearedWithoutCollection = retirementGenerations.filter {
                    !runtimeEligibleTypeCodes.contains($0.key)
                }
                retirementGenerations = retirementGenerations.filter {
                    runtimeEligibleTypeCodes.contains($0.key)
                }
                if retirementGenerations.isEmpty {
                    if !generationsClearedWithoutCollection.isEmpty {
                        return .noPayloadCovering(
                            plannedRetirementGenerations,
                            clearing: generationsClearedWithoutCollection
                        )
                    }
                    return .payloadEnqueuedCovering(plannedRetirementGenerations)
                }
            } else if try outbox.hasPendingGenerationRetirements(plannedRetirementGenerations) {
                return .payloadEnqueued
            }
            if !usesMailbox,
               !isRuntimeEligible,
               try outbox.hasPendingGenerationRetirement(
                   typeCode: typeCode,
                   generation: generation
               ) {
                return .payloadEnqueued
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        guard usesMailbox || isRuntimeEligible else {
            return .noPayloadCovering(exactGeneration)
        }
        let handledRetirementGenerations = usesMailbox
            ? plannedRetirementGenerations
            : retirementGenerations
        if automaticDirectPendingTypes != nil, NutritionCompatibility.isNutrition(typeCode),
           requiresHandoff ? !hasCapabilityBudget : automaticDirectReentryTypes == nil && typeCode != reservedDirectTurn {
            // Receiver admission is a dependency, not part of independent collection.
            return deferAutomaticDirectTypes(exactGeneration)
        }
        statusIsError = false
        backgroundAutomaticSyncFailure = nil
        backgroundAutomaticSyncQuerySucceeded = false
        backgroundAutomaticSyncUnknownStatistics = false
        #if os(iOS)
        // A later scene exit must not append an earlier foreground pack
        // to the FIFO captured by Sleep across its suspensions.
        if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode, directPacker?.files.isEmpty == false {
            do { try drainForegroundPack?() } catch {
                noteBackgroundAutomaticSyncFailure(stage: .store, error: error, executionMode: .automatic)
                return .blocked
            }
        }
        #endif
        let pendingBefore = trustedPendingOutboxCount()
        var enqueuedMailboxWork = false
        var sleepPagePending = false
        switch typeCode {
        case HealthBridgeHealthType.steps.typeCode:
            return await processAutomaticStepRepresentations(pendingGeneration: generation)
        case HealthBridgeHealthType.workouts.typeCode:
            _ = await syncAnchoredWorkoutChanges(
                executionMode: .automatic,
                pendingGenerationRetirements: retirementGenerations
            )
        case HealthBridgeHealthType.sleepAnalysis.typeCode:
            let sleepOwner = (
                settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                settingsStore.receiverURLString, bootstrapRetryGeneration,
                backgroundSyncPreferenceGeneration
            )
            _ = await syncRecentSleepSessions(
                executionMode: .automatic,
                pendingGenerationRetirements: retirementGenerations,
                onPagePending: { sleepPagePending = true }
            )
            guard !Task.isCancelled, terminalPayloadActionAdmissionIsOpen,
                  backgroundSyncEnabled,
                  sleepOwner == (
                    settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                    settingsStore.receiverURLString, bootstrapRetryGeneration,
                    backgroundSyncPreferenceGeneration
                  ) else { return .blocked }
        default:
            let groupedDaily = HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode)
            let admission = await syncBackgroundAutomaticQuantityMetrics(
                typeCodes: groupedDaily ? retirementGenerations.keys.sorted() : [typeCode],
                historyDepth: groupedDaily ? healthHistoryDepthStore.historyDepth : .lastDays(1),
                pendingGenerationRetirements: retirementGenerations
            )
            switch admission {
            case .directObservation(let observation):
                return observation
            case .enqueuedMailboxWork:
                enqueuedMailboxWork = true
            case .heldForReceiverSupport:
                return .unknownAvailabilityCovering(handledRetirementGenerations)
            case .heldForProgress:
                return .deferredCovering(
                    handledRetirementGenerations,
                    clearing: generationsClearedWithoutCollection
                )
            case .attempted:
                break
            }
        }
        do {
            if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode,
               try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                return .deferredCovering(exactGeneration)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        if let failure = backgroundAutomaticSyncFailure {
            if !backgroundAutomaticSyncQuerySucceeded,
               failure.stage == .read,
               failure.category != .cancellation {
                statusIsError = false
                return .retryableReadFailureCovering(handledRetirementGenerations)
            }
            return .blocked
        }
        guard !statusIsError else { return .blocked }
        let pendingAfter = trustedPendingOutboxCount()
        let staged = directPacker?.files.contains { $0.ledger.types.contains(typeCode) } == true
        if automaticDirectPendingTypes != nil, usesDailyActivityProjection(typeCode),
           staged || (pendingAfter ?? 0) > (pendingBefore ?? 0) {
            // Query statistics only after this lane's raw progress has been committed.
            return deferAutomaticDirectTypes(retirementGenerations)
        }
        if staged { return .stagedQuantityCovering(handledRetirementGenerations) }
        do {
            if try outbox.hasPendingGenerationRetirements(retirementGenerations) {
                return .payloadEnqueuedCovering(
                    handledRetirementGenerations,
                    clearing: generationsClearedWithoutCollection
                )
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        guard let pendingAfter else { return .blocked }
        if enqueuedMailboxWork || pendingAfter > (pendingBefore ?? pendingAfter) {
            return .payloadEnqueuedCovering(
                handledRetirementGenerations,
                clearing: generationsClearedWithoutCollection
            )
        }
        // An inline ACK can drain the queue before we check for another
        // Sleep page. Only the last page covers this generation.
        if sleepPagePending { return .deferredCovering(exactGeneration) }
        if backgroundAutomaticSyncUnknownStatistics {
            return .unknownAvailabilityCovering(handledRetirementGenerations)
        }
        guard backgroundAutomaticSyncQuerySucceeded else { return .blocked }
        let clearedGenerations = retirementGenerations.merging(
            generationsClearedWithoutCollection,
            uniquingKeysWith: { current, _ in current }
        )
        if clearedGenerations == handledRetirementGenerations {
            return .noPayloadCovering(handledRetirementGenerations)
        }
        return .noPayloadCovering(
            handledRetirementGenerations,
            clearing: clearedGenerations
        )
    }

    internal enum QuantitySyncOutcome {
        case directObservation(AutomaticSyncTypeResult, hasRecords: Bool)
        case noPayload
        case heldForProgress
        case accepted(hasRecords: Bool)
        case queued(hasRecords: Bool, canProjectBehindRaw: Bool = false)
        case failed

        var hasRecords: Bool {
            switch self {
            case .noPayload, .heldForProgress, .failed: return false
            case .accepted(let hasRecords), .queued(let hasRecords, _),
                 .directObservation(_, let hasRecords): return hasRecords
            }
        }
    }

    internal struct MailboxStepsProjectionTurn {
        static let cursorKind = "mailbox_steps_projection_turn"
        static let rawYieldSuffix = "\nraw"

        let store: FileSyncCursorStore
        let scope: ReceiverSyncProgressScope
        let acknowledgedValue: String
        let yieldsToRaw: Bool

        func save(_ value: String) throws {
            try store.saveCursorValue(
                value, receiverBindingID: scope.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: Self.cursorKind
            )
        }
    }

    private func processAutomaticStepRepresentations(
        pendingGeneration: Int
    ) async -> AutomaticSyncTypeResult {
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let dailyGeneration = automaticDirectRawStepsGeneration ?? pendingGeneration
        let pendingGenerationRetirements = [HealthBridgeHealthType.steps.typeCode: dailyGeneration]
        do {
            guard let pendingBeforeRead = trustedPendingOutboxCount() else { return .blocked }
            let mailbox = settingsStore.activeTransport == .mailbox
            if mailbox {
                // The opportunity reconciles the FIFO head before collection. A
                // publication, failed ACK, or unrelated head cannot open this lane.
                guard pendingBeforeRead == 0 else {
                    return .deferredCovering(pendingGenerationRetirements)
                }
            } else if pendingBeforeRead > 0, automaticDirectPendingTypes == nil {
                // Direct collection normally classifies dependencies under its held gate.
                guard let outbox else { return .blocked }
                // Accept queued Steps before selecting its next anchor; leave other lanes alone
                // until this lane has a successful read to deliver.
                let hasQueuedSteps = try outbox.pendingItems().contains { item in
                    let batch = try JSONDecoder().decode(
                        HealthBridgeBatchV1.self,
                        from: Data(contentsOf: item.fileURL)
                    )
                    return batch.healthTypes.contains {
                        $0.typeCode == HealthBridgeHealthType.steps.typeCode
                    }
                }
                if hasQueuedSteps {
                    let flushed = try await flushAutomaticPendingOutbox()
                    try requireCurrentConnectionGeneration(expectedGeneration)
                    guard flushed, !statusIsError, trustedPendingOutboxCount() == 0 else {
                        return .blocked
                    }
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)

            let mailboxTurn = mailbox ? try mailboxStepsProjectionTurn() : nil
            let acknowledgedMailboxTurn = mailboxTurn?.yieldsToRaw == false
            if let mailboxTurn, mailboxTurn.yieldsToRaw {
                // Offer raw one attempt. A failed raw read must leave daily eligible;
                // a newly enqueued raw payload still has to clear FIFO before daily can run.
                try mailboxTurn.save(mailboxTurn.acknowledgedValue)
            }
            // A raw ACK from this opportunity covers only the generation that produced it.
            let hasRawTurn = try !mailbox && automaticDirectPendingTypes != nil && outbox?.hasRawStepsTurn(
                binding: settingsStore.receiverBindingID ?? "", connection: expectedGeneration, generation: dailyGeneration
            ) == true
            if dailyGeneration != pendingGeneration {
                // An observer advanced during the raw POST. Only the proven
                // generation owns this daily file and its retirement.
                guard hasRawTurn, dailyGeneration < pendingGeneration else {
                    return .deferredCovering(["steps": pendingGeneration])
                }
                collectingGenerations["steps"] = dailyGeneration
            }
            if !acknowledgedMailboxTurn, !hasRawTurn, automaticDirectRawStepsGeneration != pendingGeneration {
                let raw = await performRecentStepCounts(executionMode: .automatic)
                try requireCurrentConnectionGeneration(expectedGeneration)
                switch raw {
                case .heldForProgress:
                    return .deferredCovering(pendingGenerationRetirements)
                case .noPayload, .accepted:
                    break
                case .directObservation(let result, _):
                    return result
                case .queued(_, let canProjectBehindRaw):
                    if mailbox { return .payloadEnqueued }
                    guard automaticDirectPendingTypes != nil else { return .blocked }
                    if !canProjectBehindRaw || !canStartDirectRead {
                        automaticDirectRawStepsGeneration = pendingGeneration
                        return deferAutomaticDirectTypes(pendingGenerationRetirements)
                    }
                case .failed:
                    return automaticStepReadFailureResult(pendingGenerationRetirements)
                }
            }

            // Reconcile older deliveries only after this lane reached a successful read.
            // A read failure must not consume another selected lane's pending transition.
            guard let pendingCount = trustedPendingOutboxCount() else { return .blocked }
            if mailbox {
                guard pendingCount == 0 else {
                    return .deferredCovering(pendingGenerationRetirements)
                }
            } else if pendingCount > 0, automaticDirectPendingTypes == nil {
                let flushed = try await flushAutomaticPendingOutbox()
                try requireCurrentConnectionGeneration(expectedGeneration)
                guard flushed, !statusIsError, trustedPendingOutboxCount() == 0 else {
                    return .blocked
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)

            if requiresHandoff, !canStartDirectRead {
                return .deferredCovering(pendingGenerationRetirements)
            }
            if !mailbox, let binding = settingsStore.receiverBindingID, automaticDirectPendingTypes != nil {
                try outbox?.offerDailyStepsTurn(
                    binding: binding, connection: expectedGeneration, generation: dailyGeneration
                )
            }
            // The daily retirement follows the raw read. For Direct fallback
            // and background handoff, FIFO ensures the raw payload is accepted first.
            // A priority Mailbox turn repairs acknowledged work but has not read any
            // newly available raw changes, so it cannot retire the pending generation.
            let daily = await performDailyActivityAggregates(
                typeCodes: [HealthBridgeHealthType.steps.typeCode],
                executionMode: .automatic,
                pendingGenerationRetirements: acknowledgedMailboxTurn ? [:] : pendingGenerationRetirements,
                stepsRawAndDailyCoverage: !acknowledgedMailboxTurn
            )
            try requireCurrentConnectionGeneration(expectedGeneration)
            if let mailboxTurn {
                try requireCurrentReceiverSyncProgressScope(mailboxTurn.scope)
                switch daily {
                case .heldForProgress:
                    return .deferredCovering(pendingGenerationRetirements)
                case .noPayload, .accepted, .queued, .directObservation:
                    // Even empty statistics enqueue a durable observation.
                    try mailboxTurn.save("")
                case .failed:
                    try mailboxTurn.save(mailboxTurn.acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix)
                }
            }
            switch daily {
            case .directObservation(let result, _):
                return result
            case .heldForProgress:
                return .deferredCovering(pendingGenerationRetirements)
            case .noPayload:
                return .unknownAvailabilityCovering(pendingGenerationRetirements)
            case .accepted, .queued:
                return .payloadEnqueued
            case .failed:
                return automaticStepReadFailureResult(pendingGenerationRetirements)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .unknown, error: error, executionMode: .automatic
            )
            return .blocked
        }
    }

    private func mailboxStepsProjectionTurn() throws -> MailboxStepsProjectionTurn? {
        let (store, scope) = try captureReceiverSyncProgressScope()
        let binding = scope.receiverBindingID
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        guard let turn = try store.cursorValue(
            receiverBindingID: binding, sourceKey: source, cursorKind: MailboxStepsProjectionTurn.cursorKind
        ), !turn.isEmpty else { return nil }
        for kind in [
            StepCountSyncBatchFactory.anchoredCursorKind,
            GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps"),
        ] {
            guard let acknowledged = try store.cursorValue(
                receiverBindingID: binding, sourceKey: source, cursorKind: kind
            ) else { continue }
            let acknowledgedValue = "\(scope.connectionGeneration)\n\(kind)\n\(acknowledged)"
            let yieldsToRaw = turn == acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix
            guard turn == acknowledgedValue || yieldsToRaw else { continue }
            return MailboxStepsProjectionTurn(
                store: store, scope: scope, acknowledgedValue: acknowledgedValue, yieldsToRaw: yieldsToRaw
            )
        }
        return nil
    }

    private func automaticStepReadFailureResult(
        _ pendingGenerations: [String: Int]
    ) -> AutomaticSyncTypeResult {
        if let failure = backgroundAutomaticSyncFailure,
           failure.stage == .read, failure.category != .cancellation {
            statusIsError = false
            return .retryableReadFailureCovering(pendingGenerations)
        }
        return .blocked
    }

    internal func performBackgroundRefreshSync(
        reason: AutomaticSyncReason,
        diagnostic: AutomaticSyncDiagnosticDraft,
        bootstrapBeforeRun: Bool = false,
        capturedGeneration: String? = nil,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async {
        let finalization = BackgroundRefreshFinalizationOwner()
        let expectedGeneration = capturedGeneration ?? settingsStore.receiverSettingsGenerationToken
        let startedAt = Date()
        await finalization.run {
            if bootstrapBeforeRun, !Task.isCancelled,
               self.terminalPayloadActionAdmissionIsOpen {
                await self.bootstrap()
            }
            if reason == .directProcessing || bootstrapBeforeRun, !Task.isCancelled {
                self.noteBackgroundRefreshHandlerStarted(source: diagnostic.record.wakeSource.rawValue)
            }
            await self.performBackgroundRefreshWork(
                reason: reason,
                diagnostic: diagnostic,
                expectedGeneration: expectedGeneration,
                processPendingTypes: processPendingTypes
            )
        } finalize: {
            await self.finalizeBackgroundRefresh(
                diagnostic: diagnostic, startedAt: startedAt,
                expectedGeneration: expectedGeneration
            )
        }
    }

    private func finalizeBackgroundRefresh(
        diagnostic: AutomaticSyncDiagnosticDraft,
        startedAt: Date,
        expectedGeneration: String
    ) async {
        let cancelled = Task.isCancelled || diagnostic.wasCancelled
        if cancelled {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            let pendingTypeCodes = (try? backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations().keys.sorted()) ?? []
            if diagnostic.defersPersistenceUntilObserverAcknowledgement {
                diagnostic.noteCompletionForDeferredPersistence(
                    .interrupted,
                    remainingPendingTypeCodes: pendingTypeCodes
                )
            } else {
                diagnostic.noteCompletion(
                    .interrupted,
                    remainingPendingSnapshot: automaticSyncDiagnosticStore.pendingSnapshot(
                        pendingTypeCodes: pendingTypeCodes
                    )
                )
            }
            if terminalPayloadActionAdmissionIsOpen,
               settingsStore.receiverSettingsGenerationToken == expectedGeneration {
                recordBackgroundSyncRunIfAllowed(
                    startedAt: startedAt, finishedAt: Date(), succeeded: false,
                    summary: "Background refresh was cancelled or expired; pending work was retained.",
                    outcome: .interrupted
                )
                backgroundSyncStatus = "Background refresh was cancelled or expired; pending work remains eligible."
            }
        }
        noteAutomaticSyncPending(diagnostic, initial: false)
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            if automaticSyncDiagnosticStore.recordFinal(diagnostic.record) {
                automaticSyncLaneDiagnosticLine = automaticSyncDiagnosticStore.latestRecord?
                    .latestLaneSummary ?? "No automatic-sync lane diagnostic recorded."
            } else {
                automaticSyncLaneDiagnosticLine =
                    "Automatic-sync diagnostic finalization is unavailable; sync remained fail-open."
            }
        }
    }

    private func noteOpportunityTiming(
        _ draft: AutomaticSyncDiagnosticDraft, pendingReads: Int, now: Date
    ) {
        #if os(iOS)
        guard automaticSyncDiagnosticStore.timingEnabled, let items = try? outbox?.pendingItems() else { return }
        let application = UIApplication.shared
        let state: AutomaticSyncOpportunityTiming.AppState
        switch application.applicationState {
        case .active: state = .active
        case .inactive: state = .inactive
        case .background: state = .background
        @unknown default: state = .unknown
        }
        let budget = directApplicationState().remaining
        let oldestFile = items.compactMap { try? $0.fileURL.resourceValues(forKeys: [.creationDateKey]).creationDate }.min()
        refreshBackgroundActivity()
        let active = min(items.count, inFlightCount)
        draft.noteOpportunity(AutomaticSyncOpportunityTiming(
            app: state, protectedDataAvailable: application.isProtectedDataAvailable,
            budgetSeconds: budget >= 0 && budget < 86400 ? UInt32(budget) : nil,
            queued: items.count - active, inFlight: active,
            oldestRead: AutomaticSyncOpportunityTiming.age(try? backgroundSyncStore.oldestPendingRead(), now: now, count: pendingReads),
            oldestSealed: AutomaticSyncOpportunityTiming.age(oldestFile, now: now, count: items.count)
        ))
        #endif
    }

    private func performBackgroundRefreshWork(
        reason: AutomaticSyncReason,
        diagnostic: AutomaticSyncDiagnosticDraft,
        expectedGeneration: String,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async {
        let startedAt = Date()
        guard !Task.isCancelled,
              settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            return
        }
        guard terminalPayloadActionAdmissionIsOpen else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            return
        }
        guard automaticSyncReady else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped until pairing recovery is complete.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped until pairing recovery is complete."
            return
        }
        guard backgroundSyncEnabled else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because eventual sync is disabled.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped because eventual sync is disabled."
            return
        }

        guard canSendConnectionTest else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because receiver settings are incomplete.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped because receiver settings are incomplete."
            return
        }

        automaticSyncDiagnosticStore.noteEvent(.trigger)
        selectedProbes = nil
        defer { selectedProbes = nil }
        let observerGenerationSnapshot: [String: Int]
        do {
            if !usesMailboxTransport,
               try backgroundSyncStore.hasSleepSuccessor() || sleepManifestStore?.revisionForSync().hasPendingJournal == true,
               let outbox, try sleepFinalizationHold(in: outbox) == nil {
                try backgroundSyncStore.ensureSleepRead()
            }
            retryObserverRecoveryMarker(scope: expectedGeneration)
            try backgroundSyncStore.recoverMissedObserver(
                scope: expectedGeneration, eligible: automaticSyncSelectedEligibleTypeCodes()
            )
            let pendingGenerations = try backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations()
            if try usesMailboxTransport || !directHighWater() {
                try backgroundSyncStore.admitStaleTypes(
                    for: reason,
                    eligible: automaticSyncSelectedEligibleTypeCodes(),
                    pending: pendingGenerations,
                    now: startedAt
                )
            }
            observerGenerationSnapshot = try backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations()
        } catch {
            diagnostic.noteDurableStateUnavailable()
            noteAutomaticSyncPending(diagnostic, initial: true)
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because durable change tracking is unavailable.",
                outcome: .skipped
            )
            hasTransientPrivateStorageFailure = true
            statusIsError = true
            statusMessage = "Background refresh deferred because durable Apple Health change tracking is unreadable: \(describe(error))"
            backgroundSyncStatus = statusMessage
            return
        }
        diagnostic.notePending(automaticSyncDiagnosticStore.pendingSnapshot(
            pendingTypeCodes: Array(observerGenerationSnapshot.keys),
            now: startedAt
        ))
        diagnostic.notePlan(typeCodes: observerGenerationSnapshot.keys.sorted())
        noteOpportunityTiming(diagnostic, pendingReads: observerGenerationSnapshot.count, now: startedAt)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        outbox?.automaticSyncDiagnosticDraft = diagnostic
        defer {
            if outbox?.automaticSyncDiagnosticDraft === diagnostic {
                outbox?.automaticSyncDiagnosticDraft = nil
            }
        }
        #endif
        diagnostic.noteAdmission()
        guard recordBackgroundSyncRunIfAllowed(
            startedAt: startedAt,
            finishedAt: nil,
            succeeded: false,
            summary: "Background refresh accepted.",
            outcome: .accepted
        ) else {
            diagnostic.noteDurableStateUnavailable()
            backgroundSyncStatus = "Background refresh stopped because its start marker could not be persisted."
            return
        }
        diagnostic.noteRunAccepted()
        // ACK-only recovery has no new lane or HTTP response to clear a
        // previous transport error. Start the admitted Direct run clean.
        if !usesMailboxTransport { statusIsError = false }
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            persistAcceptedAutomaticSyncDiagnostic(diagnostic)
        }
        let pendingOutbox = trustedPendingOutboxCount()
        guard let pendingOutbox else {
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
            diagnostic.noteCompletion(.failed)
            return
        }
        if settingsStore.activeTransport == .mailbox,
           pendingOutbox > 0 || pendingMailboxCheckpointWrite != nil
               || currentMailboxDeliveryFailures.contains(where: { $0.itemOwnership != nil }) {
            _ = await reconcileMailboxDeliveryIfNeeded(at: .beforePayloadGeneration)
        }
        sealedSequences = 0
        sealedFiles = 0
        inlineRemaining = 24
        inlineDeadline = nil
        defer { inlineDeadline = nil; inlineRemaining = nil }
        var processedAllPending: Bool?
        var collectedNewPayloads = false
        var finishedDirectCollection = false
        var handedOff = false
        do {
            try requireCurrentConnectionGeneration(expectedGeneration)
            if settingsStore.activeTransport == .directHTTP {
                var reentryTypes: Set<String>?
                var acknowledgedRawStepsGeneration: Int?
                // One collection pass is independent of receiver availability.
                // One bounded reentry resolves raw-before-projection dependencies after ACK.
                for _ in 0..<2 {
                    let collection = try await collectAutomaticDirectTypes(
                        processPendingTypes, reentryTypes: reentryTypes,
                        acknowledgedRawStepsGeneration: acknowledgedRawStepsGeneration
                    )
                    collectedNewPayloads = collectedNewPayloads || collection.enqueuedPayloads
                    handedOff = collection.handedOff
                    processedAllPending = try collection.processing.get()
                    // An owned background task must never be cancelled by our inline flush.
                    if handedOff || requiresHandoff { break }
                    reentryTypes = collection.deferredTypes
                    try Task.checkCancellation()
                    try requireCurrentConnectionGeneration(expectedGeneration)
                    guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled else {
                        throw CancellationError()
                    }
                    guard let queued = trustedPendingOutboxCount() else { throw CompanionPrivateStorageError.outboxUnavailable }
                    if queued > 0 {
                        let flushed = try await flushAutomaticPendingOutbox(reschedulePendingUploads: false)
                        try Task.checkCancellation()
                        try requireCurrentConnectionGeneration(expectedGeneration)
                        guard flushed, let remaining = trustedPendingOutboxCount() else { break }
                        if remaining > 0 || statusIsError {
                            // An unrelated hold cannot consume the reserved daily
                            // turn. Reenter only for a proven raw generation.
                            guard let raw = collection.rawStepsGeneration,
                                  collection.deferredTypes.contains("steps"),
                                  let binding = settingsStore.receiverBindingID,
                                  try outbox?.hasRawStepsTurn(binding: binding, connection: expectedGeneration,
                                                              generation: raw) == true else { break }
                            reentryTypes = ["steps"]
                        }
                        acknowledgedRawStepsGeneration = collection.rawStepsGeneration
                    }
                    if collection.deferredTypes.isEmpty { break }
                }
                finishedDirectCollection = true
            } else {
                try await preparePrivateStorageForUploadAdmission()
                processedAllPending = try await processPendingTypes()
                try Task.checkCancellation()
                try requireCurrentConnectionGeneration(expectedGeneration)
                guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled else {
                    throw CancellationError()
                }
                if (trustedPendingOutboxCount() ?? 0) > 0 {
                    _ = await reconcileMailboxDeliveryIfNeeded(at: .afterDurableEnqueue)
                }
            }
        } catch {
            let cancelled = error is CancellationError
            diagnostic.noteFailure(.classified(
                stage: cancelled ? .unknown : .store,
                isCancellation: cancelled
            ))
        }
        if (!handedOff || scheduleDirectBackgroundUploads == nil),
           collectedNewPayloads || (finishedDirectCollection && !statusIsError) || (requiresHandoff && !usesMailboxTransport),
           settingsStore.receiverSettingsGenerationToken == expectedGeneration,
           (trustedPendingOutboxCount() ?? 0) > 0 {
            await schedulePendingBackgroundOutboxUploadsAndWaitIfAllowed()
        }
        let remaining: [String: Int]
        do {
            remaining = try backgroundSyncStore.loadPendingObserverTypeCodeGenerations()
        } catch {
            remaining = observerGenerationSnapshot
            privateStorageAdmissionReady = false
            hasTransientPrivateStorageFailure = true
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
        }
        let pendingTypeCodes = remaining.keys.sorted()
        if finishedDirectCollection, !Task.isCancelled {
            switch directProcessingWork {
            case .held(let reason):
                noteDirectHold(reason)
                diagnostic.noteTransportFailure()
            case .unavailable:
                diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
            case .pending, .empty: break
            }
        }
        diagnostic.preserveOperationalFailure()
        let failed = statusIsError || diagnostic.record.failure != nil
        let incomplete = processedAllPending == false || !pendingTypeCodes.isEmpty
        let waitingForCoverage = !failed && !usesMailboxTransport && !remaining.isEmpty
            && trustedPendingOutboxCount() == 0
            && (try? projectionPriorities(remaining).values.filter { $0 == .waitingForCoverage }.count) == remaining.count
        let summary: String
        if waitingForCoverage {
            summary = "Daily coverage is incomplete. Automatic sync will check again when eligible."
        } else if incomplete {
            summary = "Background refresh deferred with durable work remaining; pending_outbox=\(pendingOutboxCount)."
        } else {
            summary = "Background refresh \(failed ? "finished with errors" : "completed"); pending_outbox=\(pendingOutboxCount)."
        }
        let recorded = recordBackgroundSyncRunIfAllowed(
            startedAt: startedAt,
            finishedAt: Date(),
            succeeded: !failed && !incomplete,
            summary: summary,
            outcome: waitingForCoverage ? .waitingForCoverage : incomplete ? .interrupted : .completed
        )
        if !recorded {
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
        }
        if !statusIsError, diagnostic.record.failure?.stage == .store {
            statusIsError = true
            statusMessage = "Automatic sync could not finish saving its progress."
        }
        let diagnosticOutcome: AutomaticSyncDiagnosticRunOutcome = (failed || !recorded)
            ? .failed
            : incomplete ? .deferred : .completed
        if diagnostic.defersPersistenceUntilObserverAcknowledgement {
            diagnostic.noteCompletionForDeferredPersistence(
                diagnosticOutcome,
                remainingPendingTypeCodes: pendingTypeCodes
            )
        } else {
            diagnostic.noteCompletion(
                diagnosticOutcome,
                remainingPendingSnapshot: automaticSyncDiagnosticStore.pendingSnapshot(
                    pendingTypeCodes: pendingTypeCodes
                )
            )
        }
        backgroundSyncStatus = recorded ? summary : "Background refresh could not persist its outcome."
    }

    internal func noteAutomaticSyncQueryStarted(executionMode: HealthBridgeSyncExecutionMode) throws {
        guard canContinueManualDirect else { throw CancellationError() }
        guard executionMode == .automatic else { return }
        try Task.checkCancellation()
        #if os(iOS)
        if requiresHandoff, directApplicationState().remaining <= 0.5 { throw CancellationError() }
        #endif
        outbox?.automaticSyncDiagnosticDraft?.noteQueryStarted()
    }

    internal func noteAutomaticSyncQueryResult(
        checkedTypes: [String],
        hasRecords: Bool,
        newestSampleEnd: Date?,
        executionMode: HealthBridgeSyncExecutionMode
    ) {
        guard executionMode == .automatic else { return }
        backgroundAutomaticSyncQuerySucceeded = true
        automaticSyncDiagnosticStore.noteEvent(.read)
        stages(hasRecords ? .queryRecords : .queryEmpty, Set(checkedTypes))
        if !Task.isCancelled, automaticSyncRuntimeIsReady {
            backgroundSyncStore.noteSuccessfulCheck(for: checkedTypes)
        }
        guard let diagnostic = outbox?.automaticSyncDiagnosticDraft else { return }
        let completedAt = Date()
        diagnostic.noteQuery(
            hasRecords ? .records : .noRecords,
            newestSampleAge: newestSampleEnd.map { completedAt.timeIntervalSince($0) },
            now: completedAt
        )
        diagnostic.checkpoint(using: automaticSyncDiagnosticStore)
    }

    internal func noteBackgroundAutomaticSyncFailure(
        _ failure: AutomaticSyncDiagnosticFailure,
        executionMode: HealthBridgeSyncExecutionMode
    ) {
        guard executionMode == .automatic else { return }
        backgroundAutomaticSyncFailure = failure
        outbox?.automaticSyncDiagnosticDraft?.noteLaneFailure(failure)
    }

}
