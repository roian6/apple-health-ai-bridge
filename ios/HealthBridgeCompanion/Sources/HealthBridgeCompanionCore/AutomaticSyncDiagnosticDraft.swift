import Foundation

public final class AutomaticSyncDiagnosticDraft {
    public let runID: UUID
    private(set) var wasCancelled = false
    public private(set) var firstOperationalFailure: AutomaticSyncDiagnosticFailure?
    public private(set) var firstReadFailure: AutomaticSyncDiagnosticFailure?
    private var causalChain = AutomaticSyncCausalChain(lanes: [])
    private var activeLaneIndex: Int?
    private var queryStarted = false
    private var queryStart: ContinuousClock.Instant?

    func noteOpportunity(_ timing: AutomaticSyncOpportunityTiming) {
        causalChain.opportunity = timing
    }

    func noteSelection(_ plan: AutomaticReadPlan, highWater: Bool, held: Set<String>) {
        guard causalChain.opportunity != nil else { return }
        let blocked = held.intersection(plan.types).count
        causalChain.opportunity?.eligible = plan.types.count - blocked
        causalChain.opportunity?.dependency = blocked
        causalChain.opportunity?.waitingForCoverage = plan.waitingForCoverage.count
        for index in causalChain.lanes.indices {
            if let type = causalChain.lanes[index].typeCode, plan.waitingForCoverage.contains(type) {
                causalChain.lanes[index].timing = AutomaticSyncStageTiming(stage: .waitingForCoverage)
            }
        }
        causalChain.opportunity?.backpressure = highWater ? plan.types.count - blocked : 0
    }

    func noteLocked() {
        causalChain.opportunity?.locked += 1
        if let activeLaneIndex { causalChain.lanes[activeLaneIndex].timing?.stage = .locked }
    }
    private let wakeSource: AutomaticSyncDiagnosticWakeSource
    private let triggerReason: AutomaticSyncDiagnosticTriggerReason
    private let triggerLane: AutomaticSyncDiagnosticLane?
    private let triggerTypeCodes: [String]
    private var admissionResult: AutomaticSyncDiagnosticAdmissionResult = .notReached
    private var selectedLane: AutomaticSyncDiagnosticLane = .noWork
    private var pendingSnapshot: AutomaticSyncPendingSnapshot = .empty
    private var runOutcome: AutomaticSyncDiagnosticRunOutcome = .interrupted
    private var observerCompletionLatencyBucket: AutomaticSyncObserverCompletionLatencyBucket
    private var failure: AutomaticSyncDiagnosticFailure?
    private var remainingPendingLaneCount = 0
    private var pendingTypeCodesForDeferredPersistence: [String]?
    private var remainingPendingTypeCodesForDeferredPersistence: [String]?

    public init(
        reason: AutomaticSyncReason,
        runID: UUID = UUID()
    ) {
        self.runID = runID
        switch reason {
        case .observer(let typeCode):
            wakeSource = .healthKitObserver
            triggerReason = .observer
            triggerLane = AutomaticSyncDiagnosticLane(typeCode: typeCode)
            triggerTypeCodes = [GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)]
            observerCompletionLatencyBucket = .pending
        case .observerBatch(let typeCodes):
            wakeSource = .observerRetry
            triggerReason = .observerBatch
            triggerLane = Self.triggerLane(for: typeCodes)
            triggerTypeCodes = GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes)
            observerCompletionLatencyBucket = .notApplicable
        case .scheduledRefresh, .directProcessing:
            wakeSource = reason == .directProcessing ? .directProcessing : .backgroundAppRefresh
            triggerReason = .scheduledRefresh
            triggerLane = nil
            triggerTypeCodes = []
            observerCompletionLatencyBucket = .notApplicable
        case .launchCatchUp:
            wakeSource = .launchCatchUp
            triggerReason = .launchCatchUp
            triggerLane = nil
            triggerTypeCodes = []
            observerCompletionLatencyBucket = .notApplicable
        case .manualSync:
            wakeSource = .launchCatchUp
            triggerReason = .launchCatchUp
            triggerLane = nil
            triggerTypeCodes = []
            observerCompletionLatencyBucket = .notApplicable
        }
    }

    public init(
        observerFailureLane: BackgroundRecoveryLane, runID: UUID,
        completionLatency: TimeInterval, durableState: BackgroundRecoveryDurableState
    ) {
        self.runID = runID
        wakeSource = .healthKitObserver
        triggerReason = .observerError
        triggerLane = AutomaticSyncDiagnosticLane(rawValue: observerFailureLane.rawValue)
        triggerTypeCodes = []
        observerCompletionLatencyBucket = .bucket(for: completionLatency)
        causalChain.observerFailureRetention = durableState
    }

    public func notePrerequisitesUnavailable() {
        admissionResult = .prerequisitesUnavailable
        runOutcome = .skipped
    }

    public func noteDurableStateUnavailable() {
        if admissionResult == .accepted {
            // The gate admitted this run, but its accepted marker could not be persisted.
            causalChain.durableAdmission = .failed
        } else {
            admissionResult = .durableStateUnavailable
        }
        runOutcome = .skipped
        failure = AutomaticSyncDiagnosticFailure(
            stage: .store,
            category: .operationFailed
        )
    }

    public func notePending(_ snapshot: AutomaticSyncPendingSnapshot) {
        pendingSnapshot = snapshot
        remainingPendingLaneCount = snapshot.pendingLaneCount
        if let recovery = snapshot.recovery {
            causalChain.initialRecoveryPending = recovery
            causalChain.remainingRecoveryPending = recovery
        }
    }

    func notePendingForDeferredPersistence(
        typeCodes: [String], recovery: BackgroundObserverPendingDiagnostic? = nil
    ) {
        pendingTypeCodesForDeferredPersistence = typeCodes
        if let recovery {
            causalChain.initialRecoveryPending = recovery
            causalChain.remainingRecoveryPending = recovery
        }
    }

    public func noteAdmission() {
        admissionResult = .accepted
    }

    public func notePlan(_ lanes: [AutomaticSyncDiagnosticLane]) {
        let evidence = lanes.map { lane in
            AutomaticSyncLaneEvidence(
                lane: lane,
                typeCode: triggerTypeCodes.count == 1
                    && AutomaticSyncDiagnosticLane(typeCode: triggerTypeCodes[0]) == lane
                    ? triggerTypeCodes[0]
                    : nil
            )
        }
        notePlan(evidence)
    }

    public func notePlan(typeCodes: [String]) {
        let canonical = GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes)
        notePlan(canonical.map {
            AutomaticSyncLaneEvidence(
                lane: AutomaticSyncDiagnosticLane(typeCode: $0),
                typeCode: $0
            )
        })
    }

    private func notePlan(_ evidence: [AutomaticSyncLaneEvidence]) {
        let previous = causalChain
        let lanes = evidence.map(\.lane)
        selectedLane = lanes.count == 1 ? lanes[0] : lanes.isEmpty ? .noWork : .mixed
        causalChain = AutomaticSyncCausalChain(
            lanes: evidence,
            durableAdmission: causalChain.durableAdmission
        )
        causalChain.opportunity = previous.opportunity
        causalChain.observerFailureRetention = previous.observerFailureRetention
        causalChain.initialRecoveryPending = previous.initialRecoveryPending
        causalChain.remainingRecoveryPending = previous.remainingRecoveryPending
        activeLaneIndex = nil
    }

    public func noteAttempt(_ lane: AutomaticSyncDiagnosticLane) {
        activeLaneIndex = causalChain.lanes.firstIndex {
            !$0.attempted && $0.lane == lane
        }
        queryStarted = false
        if let activeLaneIndex { causalChain.lanes[activeLaneIndex].attempted = true }
    }

    public func noteAttempt(typeCode: String) {
        let canonical = GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)
        activeLaneIndex = causalChain.lanes.firstIndex {
            !$0.attempted && $0.typeCode == canonical
        }
        if activeLaneIndex == nil, causalChain.opportunity == nil {
            // The compact summary has one lane per type. A no-change raw
            // query has no file of its own to displace on daily collection.
            activeLaneIndex = causalChain.lanes.firstIndex {
                $0.typeCode == canonical && $0.query == .noRecords && $0.delivery == .notRun
            }
        }
        if activeLaneIndex == nil, causalChain.opportunity != nil, causalChain.lanes.count < 128,
           let prior = causalChain.lanes.first(where: { $0.typeCode == canonical }) {
            // A post-ACK reentry has its own query, seal and delivery. Never
            // associate a second file with the already accepted observation.
            activeLaneIndex = causalChain.lanes.count
            causalChain.lanes.append(AutomaticSyncLaneEvidence(lane: prior.lane, typeCode: canonical))
        }
        if activeLaneIndex == nil {
            noteAttempt(AutomaticSyncDiagnosticLane(typeCode: canonical))
            return
        }
        queryStarted = false
        if let activeLaneIndex { causalChain.lanes[activeLaneIndex].attempted = true }
    }

    public func noteQueryStarted() {
        queryStarted = true
        guard causalChain.opportunity != nil, let index = activeLaneIndex else { return }
        if causalChain.lanes[index].timing?.stage == .sealed, causalChain.lanes.count < 128 {
            // Raw Steps and its daily projection can both seal in one turn.
            let raw = causalChain.lanes[index]
            activeLaneIndex = causalChain.lanes.count
            var projection = AutomaticSyncLaneEvidence(lane: raw.lane, typeCode: raw.typeCode)
            projection.attempted = true
            causalChain.lanes.append(projection)
        }
        guard let activeLaneIndex else { return }
        queryStart = .now
        causalChain.lanes[activeLaneIndex].timing = AutomaticSyncStageTiming(stage: .querying)
    }

    public func noteQuery(_ outcome: AutomaticSyncQueryOutcome, newestSampleAge: TimeInterval?, now: Date = Date()) {
        guard let activeLaneIndex else { return }
        queryStarted = false
        causalChain.lanes[activeLaneIndex].noteQuery(outcome, newestSampleAge: newestSampleAge, now: now)
        if var timing = causalChain.lanes[activeLaneIndex].timing {
            timing.queryMS = AutomaticSyncStageTiming.elapsed(since: queryStart)
            if timing.stage != .locked {
                timing.stage = outcome == .cancelled || outcome == .failed ? .interrupted : .queried
            }
            causalChain.lanes[activeLaneIndex].timing = timing
        }
    }

    private var stagedQuantities: [String: (Int, ContinuousClock.Instant?)] = [:]

    func stageQuantity() {
        guard let index = activeLaneIndex, let type = causalChain.lanes[index].typeCode else { return }
        stagedQuantities[type] = (index, queryStart)
    }

    public func noteQueued(itemIDs: [UUID], complete: Bool, now: Date = Date(), types: Set<String> = []) {
        let staged = types.compactMap { stagedQuantities.removeValue(forKey: $0) }
        if staged.isEmpty {
            noteQueued(itemIDs, complete, now, activeLaneIndex, queryStart)
        } else {
            for (index, start) in staged { noteQueued(itemIDs, complete, now, index, start) }
        }
    }

    private func noteQueued(_ itemIDs: [UUID], _ complete: Bool, _ now: Date,
                            _ activeLaneIndex: Int?, _ queryStart: ContinuousClock.Instant?) {
        guard let activeLaneIndex else { return }
        causalChain.lanes[activeLaneIndex].noteQueued(itemIDs: itemIDs, complete: complete, now: now)
        if complete, !itemIDs.isEmpty {
            causalChain.lanes[activeLaneIndex].timing?.queryToSealMS = AutomaticSyncStageTiming.elapsed(since: queryStart)
            causalChain.lanes[activeLaneIndex].timing?.stage = .sealed
        }
        causalChain.truncated = causalChain.truncated || causalChain.lanes[activeLaneIndex].truncated
    }

    public func noteDelivery(_ outcome: AutomaticSyncDeliveryOutcome, now: Date = Date()) {
        guard let activeLaneIndex else { return }
        causalChain.lanes[activeLaneIndex].noteDelivery(outcome, now: now)
    }

    public func noteDelivery(itemID: UUID, outcome: AutomaticSyncDeliveryOutcome, now: Date = Date()) {
        causalChain.noteDelivery(itemID: itemID, outcome: outcome, now: now)
    }

    public func noteLaneFailure(_ failure: AutomaticSyncDiagnosticFailure) {
        let cancelled = failure.category == .cancellation
        if !cancelled, firstOperationalFailure == nil, failure.stage != .read || queryStarted {
            firstOperationalFailure = failure
        }
        if queryStarted, failure.stage == .read, !cancelled, firstReadFailure == nil {
            firstReadFailure = failure
        }
        guard let activeLaneIndex else { return }
        if queryStarted {
            noteQuery(cancelled ? .cancelled : .failed, newestSampleAge: nil)
        }
        if failure.stage == .transport {
            noteDelivery(cancelled ? .cancelled : .failed)
        } else if failure.stage == .store, causalChain.lanes[activeLaneIndex].outbox == .notRun {
            causalChain.lanes[activeLaneIndex].outbox = .failed
        }
    }

    public func checkpoint(using store: AutomaticSyncDiagnosticStore) {
        // Observer diagnostics remain memory-only until HealthKit acknowledgement.
        guard !defersPersistenceUntilObserverAcknowledgement else { return }
        _ = store.recordFinal(record)
    }

    /// Called only after the settings-store accepted-marker write succeeds.
    public func noteRunAccepted() {
        causalChain.durableAdmission = .persisted
        runOutcome = .accepted
    }

    public func noteCompletion(
        _ outcome: AutomaticSyncDiagnosticRunOutcome
    ) {
        runOutcome = outcome
        defaultUnknownFailureIfNeeded(for: outcome)
    }

    public func noteCompletion(
        _ outcome: AutomaticSyncDiagnosticRunOutcome,
        remainingPendingSnapshot: AutomaticSyncPendingSnapshot
    ) {
        runOutcome = outcome
        remainingPendingLaneCount = remainingPendingSnapshot.pendingLaneCount
        if let recovery = remainingPendingSnapshot.recovery { causalChain.remainingRecoveryPending = recovery }
        defaultUnknownFailureIfNeeded(for: outcome)
    }

    func noteCompletionForDeferredPersistence(
        _ outcome: AutomaticSyncDiagnosticRunOutcome,
        remainingPendingTypeCodes: [String],
        recovery: BackgroundObserverPendingDiagnostic? = nil
    ) {
        runOutcome = outcome
        remainingPendingTypeCodesForDeferredPersistence = remainingPendingTypeCodes
        if let recovery { causalChain.remainingRecoveryPending = recovery }
        defaultUnknownFailureIfNeeded(for: outcome)
    }

    // A drain can send a file from an earlier opportunity. Its failure
    // belongs to this run even when no current read lane owns the file.
    func noteTransportFailure() {
        if firstOperationalFailure == nil {
            firstOperationalFailure = .classified(stage: .transport, isCancellation: false)
        }
    }

    func preserveOperationalFailure() {
        // Do not attribute an earlier failure to the final successful lane.
        if let firstOperationalFailure { failure = firstOperationalFailure }
    }

    public func noteFailure(_ failure: AutomaticSyncDiagnosticFailure) {
        noteLaneFailure(failure)
        // Cancellation stops the run even when its first failure is stronger evidence.
        if failure.category == .cancellation { wasCancelled = true }
        self.failure = firstOperationalFailure ?? failure
    }

    func prepareDeferredPendingSnapshots(
        using store: AutomaticSyncDiagnosticStore
    ) {
        let remainingRecovery = causalChain.remainingRecoveryPending
        if let pendingTypeCodesForDeferredPersistence {
            notePending(
                store.pendingSnapshot(
                    pendingTypeCodes: pendingTypeCodesForDeferredPersistence,
                    recovery: causalChain.initialRecoveryPending
                )
            )
        }
        if let remainingPendingTypeCodesForDeferredPersistence {
            remainingPendingLaneCount = store.pendingSnapshot(
                pendingTypeCodes: remainingPendingTypeCodesForDeferredPersistence,
                recovery: remainingRecovery
            ).pendingLaneCount
            causalChain.remainingRecoveryPending = remainingRecovery
        }
    }

    func noteObserverCompletionLatency(_ latency: TimeInterval) {
        guard wakeSource == .healthKitObserver else { return }
        observerCompletionLatencyBucket = .bucket(for: latency)
    }

    func noteObserverAcknowledged() {
        guard wakeSource == .healthKitObserver else { return }
        observerCompletionLatencyBucket = .notApplicable
    }

    var defersPersistenceUntilObserverAcknowledgement: Bool {
        wakeSource == .healthKitObserver && observerCompletionLatencyBucket == .pending
    }

    public var record: AutomaticSyncDiagnosticRecord {
        AutomaticSyncDiagnosticRecord(
            runID: runID,
            wakeSource: wakeSource,
            triggerReason: triggerReason,
            triggerLane: triggerLane,
            admissionResult: admissionResult,
            selectedLane: selectedLane,
            pendingLaneCount: pendingSnapshot.pendingLaneCount,
            oldestPendingLane: pendingSnapshot.oldestPendingLane,
            oldestPendingLaneAgeBucket: pendingSnapshot.oldestPendingLaneAgeBucket,
            runOutcome: runOutcome,
            observerCompletionLatencyBucket: observerCompletionLatencyBucket,
            failure: failure,
            remainingPendingLaneCount: remainingPendingLaneCount,
            causalChain: causalChain
        )
    }

    private func defaultUnknownFailureIfNeeded(
        for outcome: AutomaticSyncDiagnosticRunOutcome
    ) {
        guard outcome == .failed, failure == nil else { return }
        failure = .unknown
    }

    private static func triggerLane(
        for typeCodes: [String]
    ) -> AutomaticSyncDiagnosticLane? {
        let lanes = Set(typeCodes.map { AutomaticSyncDiagnosticLane(typeCode: $0) })
        if lanes.count > 1 { return .mixed }
        return lanes.first
    }
}
