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

    private func dailyCoverage(_ pending: [String: Int]) throws -> [String: FileOutbox.DailyCoverage] {
        guard let outbox, let binding = settingsStore.receiverBindingID else { return [:] }
        return try outbox.dailyCoverage(
            receiverBindingID: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            pending: pending, history: healthHistoryDepthStore.historyDepth, now: directRetryNow(),
            calendar: .current, unlockedAt: protectedDataUnlockedAt
        )
    }

    func provenActivity(_ types: [String]) async throws -> Set<String> {
        guard let binding = settingsStore.receiverBindingID, let cursorStore else { return [] }
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        var active = try cursorStore.provenActivity(types, binding: binding, source: source)
        for lane in CoreLaneUploadProofStore.Lane.allCases {
            let type = lane == .steps ? HealthBridgeHealthType.steps.typeCode : HealthBridgeHealthType.workouts.typeCode
            if types.contains(type), coreLaneUploadProofStore.hasUploadedRecords(lane: lane, receiverBindingID: binding) {
                active.insert(type)
            }
        }
        let sleep = HealthBridgeHealthType.sleepAnalysis.typeCode
        let generation = automaticSyncConnectionGeneration
        if types.contains(sleep), let sleepSourceKey,
           let manifest = try await sleepManifestStore?.loadHeaderForSync(validate: {
               try self.requireCurrentConnectionGeneration(generation)
           }), manifest.sourceKey == sleepSourceKey, manifest.receiverSettingsGeneration == generation,
           manifest.hasCommittedSleepActivity {
            active.insert(sleep)
        }
        return active
    }

    func automaticReadJobs(_ continuation: [String], pending: [String: Int]) async throws -> [AutomaticReadJob] {
        guard protectedDataAvailable(), let outbox, let binding = settingsStore.receiverBindingID else { return [] }
        let deadlines = manualDirectPrepass || usesMailboxTransport ? [:] : backgroundSyncStore.readDeadlines(pending, now: directRetryNow())
        let lanes = continuation.filter { deadlines[$0] == nil && automaticDirectReentryTypes?.contains($0) != false }
        let eligible = Set(automaticSyncSelectedEligibleTypeCodes()).intersection(lanes)
        let generation = automaticSyncConnectionGeneration
        let proven = try await provenActivity(Array(eligible))
        try requireCurrentConnectionGeneration(generation)
        guard self.outbox === outbox, binding == settingsStore.receiverBindingID else { throw CancellationError() }
        let state = try outbox.repairState(binding: binding, connection: automaticSyncConnectionGeneration)
        let waiting = Set(try dailyCoverage(pending).filter { $0.value == .waitingForCoverage }.keys)
        dailyCandidates = eligible.intersection(proven.union(state.outstanding)).filter(usesDailyActivityProjection)
        provenNutrition = proven.subtracting(automaticDirectPendingTypes ?? []).filter(NutritionCompatibility.isNutrition)
        rawConfirmed = backgroundSyncStore.readyRepairProofs(state.rawAcknowledged, pending: pending)
            .filter { dailyCandidates.contains($0.key) && !waiting.contains($0.key) }
        if usesMailboxTransport, eligible.contains("steps"), let receipt = try mailboxStepsProjectionTurn() {
            dailyCandidates.insert("steps")
            if !receipt.yieldsToRaw { rawConfirmed["steps"] = pending["steps"] }
        }
        let reserveSteps = usesMailboxTransport && rawConfirmed["steps"] != nil && trustedPendingOutboxCount() == 0
        let plan = backgroundSyncStore.readPlan(raw: lanes.filter { rawConfirmed[$0] == nil },
            daily: dailyCandidates, proven: proven, waiting: waiting, emptyFIFORepair: reserveSteps ? "steps" : nil)
        if automaticDirectReentryTypes == nil {
            let held = automaticDirectPendingTypes ?? []
            stages(.pending, Set(pending.keys))
            stages(.waiting, waiting.union(deadlines.keys))
            stages(.dependency, Set(lanes).intersection(held))
            let pressure = try !usesMailboxTransport && directHighWater()
            outbox.automaticSyncDiagnosticDraft?.noteSelection(plan, highWater: pressure, held: held)
        }
        if activeLaunch { automaticDirectDeferredTypes.formUnion(plan.types) }
        return plan.jobs
    }

    func processAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int],
        daily: Bool = false
    ) async -> AutomaticSyncTypeResult {
        guard protectedDataAvailable() else { return .protectedDataUnavailable }
        automaticReadPhase = .idle
        defer { automaticReadPhase = .idle }
        if daily, rawConfirmed[typeCode] == nil {
            return .deferredCovering([:])
        }
        if activeLaunch { automaticDirectDeferredTypes.remove(typeCode) }
        if directPacker != nil { collectingGenerations = pendingGenerations }
        let scope = automaticSyncConnectionGeneration
        stage(.selected, typeCode)
        let attempt = HealthKitQueryAttempt()
        let result = await HealthKitQueryAttempt.$current.withValue(attempt) {
            await collectAutomaticSyncType(typeCode, pendingGenerations: pendingGenerations, daily: daily)
        }
        if result.query == .failed { stage(.queryFailed, typeCode) }
        if readInterruptedByProtection {
            stage(.locked, typeCode)
            return .protectedDataUnavailable
        }
        #if os(iOS)
        _ = await automaticDirectHandoff?()
        #endif
        guard scope == automaticSyncConnectionGeneration else { return .blocked }
        if Task.isCancelled { return attempt.executed ? .interruptedRead : .blocked }
        return result.recordingAttempt(attempt.executed)
    }

    private func collectAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int],
        daily: Bool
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
        let runtimeEligibleTypeCodes = Set(automaticSyncSelectedEligibleTypeCodes())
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
                if try automaticMailboxHeldTypeCodes([typeCode], in: outbox).contains(typeCode) {
                    return .deferredCovering(exactGeneration)
                }
            } else if try outbox.hasPendingGenerationRetirements(exactGeneration) {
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
        guard isRuntimeEligible else { return .noPayloadCovering(exactGeneration) }
        if automaticDirectPendingTypes != nil, NutritionCompatibility.isNutrition(typeCode) {
            // A sibling query can fill the entire grant. Check support at a proven
            // lane's fair turn, but let independent reads precede discovery.
            let deferDiscovery = !provenNutrition.contains(typeCode) && automaticDirectReentryTypes == nil
                && (activeLaunch || requiresHandoff)
                && pendingGenerations.keys.contains { !NutritionCompatibility.isNutrition($0) }
            if deferDiscovery || (requiresHandoff && !hasCapabilityBudget) {
                return deferAutomaticDirectTypes(exactGeneration)
            }
        }
        statusIsError = false
        backgroundAutomaticSyncFailure = nil
        backgroundAutomaticSyncQuerySucceeded = false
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
        if daily {
            return await collectRepair(typeCode, pending: generation, in: outbox)
        }
        let pendingBefore = trustedPendingOutboxCount()
        var enqueuedMailboxWork = false
        var sleepPagePending = false
        switch typeCode {
        case HealthBridgeHealthType.steps.typeCode:
            return await collectRawSteps(generation: generation)
        case HealthBridgeHealthType.workouts.typeCode:
            _ = await syncAnchoredWorkoutChanges(
                executionMode: .automatic,
                pendingGenerationRetirements: exactGeneration
            )
        case HealthBridgeHealthType.sleepAnalysis.typeCode:
            let sleepOwner = (
                settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                settingsStore.receiverURLString, bootstrapRetryGeneration,
                backgroundSyncPreferenceGeneration
            )
            _ = await syncRecentSleepSessions(
                executionMode: .automatic,
                pendingGenerationRetirements: exactGeneration,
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
            let admission = await syncBackgroundAutomaticQuantityMetrics(
                typeCodes: [typeCode],
                historyDepth: usesDailyActivityProjection(typeCode) ? healthHistoryDepthStore.historyDepth : .lastDays(1),
                pendingGenerationRetirements: exactGeneration
            )
            switch admission {
            case .enqueuedMailboxWork:
                enqueuedMailboxWork = true
            case .heldForReceiverSupport:
                return .unknownAvailabilityCovering(exactGeneration)
            case .heldForProgress:
                return .deferredCovering(exactGeneration)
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
                return .retryableReadFailureCovering(exactGeneration)
            }
            return .blocked
        }
        guard !statusIsError else { return .blocked }
        let pendingAfter = trustedPendingOutboxCount()
        let staged = directPacker?.files.contains { $0.ledger.types.contains(typeCode) } == true
        if automaticDirectPendingTypes != nil, usesDailyActivityProjection(typeCode),
           staged || (pendingAfter ?? 0) > (pendingBefore ?? 0) {
            // Query statistics only after this lane's raw progress has been committed.
            return deferAutomaticDirectTypes(exactGeneration)
        }
        if staged { return .stagedQuantityCovering(exactGeneration) }
        do {
            if try outbox.hasPendingGenerationRetirements(exactGeneration) {
                return .payloadEnqueuedCovering(exactGeneration)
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
            return .payloadEnqueuedCovering(exactGeneration)
        }
        // An inline ACK can drain the queue before we check for another
        // Sleep page. Only the last page covers this generation.
        if sleepPagePending { return .deferredCovering(exactGeneration) }
        guard backgroundAutomaticSyncQuerySucceeded else { return .blocked }
        return confirmUnchangedRaw(typeCode, generation: generation)
    }

    private func confirmUnchangedRaw(_ type: String, generation: Int) -> AutomaticSyncTypeResult {
        guard dailyCandidates.contains(type) else {
            return type == "steps" ? .deferredCovering([type: generation]) : .noPayloadCovering([type: generation])
        }
        guard let binding = settingsStore.receiverBindingID, let outbox else { return .blocked }
        do {
            try Task.checkCancellation()
            if usesMailboxTransport {
                try requireNoPendingAutomaticMailboxProgressHold(typeCode: type, outbox: outbox)
            }
            if try dailyCoverage([type: generation])[type] != .waitingForCoverage {
                try outbox.confirmUnchangedRaw(type: type, binding: binding,
                    connection: automaticSyncConnectionGeneration, generation: generation)
                rawConfirmed[type] = generation
            }
            return .deferredCovering([type: generation])
        } catch is AutomaticSyncProgressHold {
            return .deferredCovering([type: generation])
        } catch {
            noteBackgroundAutomaticSyncFailure(stage: .store, error: error, executionMode: .automatic)
            return .blocked
        }
    }

    internal enum QuantitySyncOutcome {
        case directObservation(AutomaticSyncTypeResult, hasRecords: Bool)
        case noPayload
        case heldForProgress
        case accepted(hasRecords: Bool)
        case queued(hasRecords: Bool)
        case failed

        var hasRecords: Bool {
            switch self {
            case .noPayload, .heldForProgress, .failed: return false
            case .accepted(let hasRecords), .queued(let hasRecords),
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

    private func collectRawSteps(generation: Int) async -> AutomaticSyncTypeResult {
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let pendingGenerationRetirements = ["steps": generation]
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

            let receipt = mailbox ? try mailboxStepsProjectionTurn() : nil
            let raw = await performRecentStepCounts(executionMode: .automatic)
            try requireCurrentConnectionGeneration(expectedGeneration)
            if readInterruptedByProtection { return .protectedDataUnavailable }
            if let receipt, receipt.yieldsToRaw, HealthKitQueryAttempt.current?.executed == true,
               try mailboxStepsProjectionTurn()?.yieldsToRaw == true {
                try requireCurrentReceiverSyncProgressScope(receipt.scope)
                try receipt.save(receipt.acknowledgedValue)
            }
            switch raw {
            case .heldForProgress: return .deferredCovering(pendingGenerationRetirements)
            case .noPayload, .accepted: return confirmUnchangedRaw("steps", generation: generation)
            case .directObservation(let result, _): return result
            case .queued:
                if mailbox { return .payloadEnqueued }
                return deferAutomaticDirectTypes(pendingGenerationRetirements)
            case .failed: return automaticReadFailureResult(pendingGenerationRetirements)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(stage: .unknown, error: error, executionMode: .automatic)
            return .blocked
        }
    }

    private func collectRepair(_ type: String, pending: Int, in outbox: FileOutbox) async -> AutomaticSyncTypeResult {
        guard let generation = rawConfirmed[type], generation <= pending,
              let binding = settingsStore.receiverBindingID else { return .deferredCovering([:]) }
        let connection = automaticSyncConnectionGeneration
        let mailbox = usesMailboxTransport
        let steps = type == "steps"
        do {
            if steps, mailbox, trustedPendingOutboxCount() != 0 { return .deferredCovering([type: generation]) }
            let receipt = mailbox && steps ? try mailboxStepsProjectionTurn() : nil
            let current = {
                try outbox.mailboxDailyProjectionTurn(typeCode: type, receiverIdentity: binding, connectionGeneration: connection)
            }
            let turn = mailbox && !steps ? try current() : nil
            // A newer no-change read cannot broaden a signed raw receipt.
            let covered = turn?.observerGeneration ?? generation
            guard covered <= generation else { return .deferredCovering([:]) }
            let exact = [type: covered]
            if directPacker != nil { collectingGenerations[type] = generation }
            let result = await performDailyActivityAggregates(
                typeCodes: [type], executionMode: .automatic,
                pendingGenerationRetirements: receipt == nil ? exact : [:],
                stepsRawAndDailyCoverage: steps ? receipt == nil : nil,
                projectionTurn: turn,
                validateDurableEnqueue: {
                    guard mailbox else { return }
                    try self.requireCurrentConnectionGeneration(connection)
                    try self.requireNoPendingAutomaticMailboxProgressHold(typeCode: type, outbox: outbox)
                    if !steps, try current() != turn { throw AutomaticSyncProgressHold() }
                }
            )
            try requireCurrentConnectionGeneration(connection)
            if readInterruptedByProtection { return .protectedDataUnavailable }
            if let receipt {
                try requireCurrentReceiverSyncProgressScope(receipt.scope)
                switch result {
                case .failed: try receipt.save(receipt.acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix)
                case .heldForProgress: break
                default: try receipt.save("")
                }
            }
            switch result {
            case .directObservation(let observation, _): return observation
            case .heldForProgress: return .deferredCovering(exact)
            case .noPayload: return .unknownAvailabilityCovering(exact)
            case .accepted, .queued: return .payloadEnqueuedCovering(exact)
            case .failed: return automaticReadFailureResult(exact)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(stage: .store, error: error, executionMode: .automatic)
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

    private func automaticReadFailureResult(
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
        if automaticSyncDiagnosticsRevoked {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            diagnostic.noteCompletion(.interrupted)
            return
        }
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
                publishDiagnostic(diagnostic.record)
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
        guard protectedDataAvailable(), !automaticSyncDiagnosticsRevoked else { return }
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

        if usesMailboxTransport && automaticMailboxThermallyDeferred {
            diagnostic.notePrerequisitesUnavailable()
            let message = "Automatic mailbox sync deferred due to thermal pressure."
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt, finishedAt: Date(), succeeded: false, summary: message, outcome: .skipped
            )
            backgroundSyncStatus = message
            return
        }
        automaticSyncDiagnosticStore.noteEvent(.trigger)
        defer { rawConfirmed = [:]; dailyCandidates = []; provenNutrition = [] }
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
            let eligible = automaticSyncSelectedEligibleTypeCodes()
            if try usesMailboxTransport || !directHighWater() {
                let discovery = backgroundSyncStore.discovery(
                    for: reason, eligible: eligible, pending: Set(pendingGenerations.keys), now: startedAt
                )
                var recovery = Set<String>()
                if let binding = settingsStore.receiverBindingID, let outbox {
                    recovery = try outbox.repairState(binding: binding, connection: expectedGeneration)
                        .outstanding.intersection(eligible)
                }
                try backgroundSyncStore.reconcile(discovery + recovery, now: startedAt)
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
        // A later successful read or publication cannot undo a failed FIFO phase.
        func noteMailboxResult(_ result: AutomaticSyncMailboxReconciliationResult) {
            switch result {
            case .completed: break
            case .failed, .terminalHold: diagnostic.noteTransportFailure()
            case .cancelled: diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            }
        }
        if settingsStore.activeTransport == .mailbox,
           pendingOutbox > 0 || pendingMailboxCheckpointWrite != nil
               || currentMailboxDeliveryFailures.contains(where: { $0.itemOwnership != nil }) {
            #if os(iOS)
            if let directOpportunity { automaticSyncRuntime?.deferObservers(directOpportunity.observerIDs) }
            #endif
            noteMailboxResult(await reconcileAutomaticMailbox(at: .beforePayloadGeneration))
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
                // Only an active launch can reopen collection after making
                // upload progress. All other passes retain one dependency retry.
                var retriedDependencies = false
                while !Task.isCancelled {
                    let collection = try await collectAutomaticDirectTypes(
                        processPendingTypes, reentryTypes: reentryTypes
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
                        if activeLaunch {
                            guard !requiresHandoff, !collection.deferredTypes.isEmpty,
                                  remaining < queued || !retriedDependencies else { break }
                            let next = directProcessingSnapshot()
                            let ready = next.ready.intersection(collection.deferredTypes)
                            guard next.work == .pending, !ready.isEmpty, try !directHighWater() else { break }
                            if remaining >= queued { retriedDependencies = true }
                            reentryTypes = ready
                            continue
                        }
                        if statusIsError { break }
                    }
                    if retriedDependencies || collection.deferredTypes.isEmpty { break }
                    retriedDependencies = true
                }
                finishedDirectCollection = true
            } else if automaticMailboxThermallyDeferred {
                processedAllPending = false
            } else {
                try await preparePrivateStorageForUploadAdmission()
                processedAllPending = try await processPendingTypes()
                try Task.checkCancellation()
                try requireCurrentConnectionGeneration(expectedGeneration)
                guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled else {
                    throw CancellationError()
                }
                if (trustedPendingOutboxCount() ?? 0) > 0 {
                    noteMailboxResult(await reconcileAutomaticMailbox(at: .afterDurableEnqueue))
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
        guard !automaticSyncDiagnosticsRevoked else { return }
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
            && (try? dailyCoverage(remaining).values.filter { $0 == .waitingForCoverage }.count) == remaining.count
        // A retained generation need not be a failed read. Require evidence of
        // progress so an entirely blocked pass still reports an interruption.
        let partial = incomplete && !failed && !Task.isCancelled && !diagnostic.wasCancelled && reason != .manualSync && (
            collectedNewPayloads || pendingOutboxCount < pendingOutbox
                || observerGenerationSnapshot.keys.contains { remaining[$0] == nil }
                || diagnostic.record.causalChain?.lanes.contains {
                    $0.query == .records || $0.query == .noRecords || $0.delivery == .accepted
                } == true
        )
        let outcome: BackgroundSyncRunOutcome
        if waitingForCoverage && remaining == observerGenerationSnapshot { outcome = .waitingForCoverage }
        else if partial { outcome = .partial }
        else if waitingForCoverage { outcome = .waitingForCoverage }
        else if failed || incomplete { outcome = .interrupted }
        else { outcome = .completed }
        let summary: String
        if outcome == .waitingForCoverage {
            summary = "Daily coverage is incomplete. Automatic sync will check again when eligible."
        } else if incomplete {
            summary = "Background refresh deferred with durable work remaining; pending_outbox=\(pendingOutboxCount)."
        } else {
            summary = "Background refresh \(failed ? "finished with errors" : "completed"); pending_outbox=\(pendingOutboxCount)."
        }
        let recorded = recordBackgroundSyncRunIfAllowed(
            startedAt: startedAt,
            finishedAt: Date(),
            succeeded: outcome == .completed || outcome == .partial,
            summary: summary,
            outcome: outcome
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
        guard protectedDataAvailable(), !readInterruptedByProtection else {
            automaticReadPhase = .inaccessible
            outbox?.automaticSyncDiagnosticDraft?.noteLocked()
            throw CancellationError()
        }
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
        guard !automaticSyncDiagnosticsRevoked else { return }
        automaticSyncDiagnosticStore.noteEvent(.read)
        stages(hasRecords ? .queryRecords : .queryEmpty, Set(checkedTypes))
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
