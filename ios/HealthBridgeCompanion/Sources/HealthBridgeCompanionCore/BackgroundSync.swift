import Foundation

public enum BackgroundQuantitySyncStatus: Equatable, Sendable {
    case noWork
    case succeeded(typeCodes: [String])
    case failed(typeCodes: [String])

    public var summaryFragment: String? {
        switch self {
        case .noWork:
            return nil
        case .succeeded(let typeCodes):
            return "quantities=ok(\(Self.typeCodeList(typeCodes)))"
        case .failed(let typeCodes):
            return "quantities=failed(\(Self.typeCodeList(typeCodes)))"
        }
    }

    public var isFailure: Bool {
        switch self {
        case .failed:
            return true
        case .noWork, .succeeded:
            return false
        }
    }

    private static func typeCodeList(_ typeCodes: [String]) -> String {
        let normalized = Array(Set(typeCodes)).sorted()
        return normalized.isEmpty ? "none" : normalized.joined(separator: ",")
    }
}

public struct BackgroundDeliveryRegistrationPlan: Equatable, Sendable {
    public let observedHealthTypes: [HealthBridgeHealthType]

    public init(observedHealthTypes: [HealthBridgeHealthType]) {
        self.observedHealthTypes = observedHealthTypes
    }
}

public enum AutomaticSyncReason: Equatable, Sendable {
    case observer(typeCode: String)
    case observerBatch(typeCodes: [String])
    case scheduledRefresh
    case directProcessing
    case launchCatchUp
    case manualSync

    public var observerTypeCodes: [String] {
        switch self {
        case .observer(let typeCode):
            return [typeCode]
        case .observerBatch(let typeCodes):
            return typeCodes
        case .scheduledRefresh, .directProcessing, .launchCatchUp, .manualSync:
            return []
        }
    }
}

public enum AutomaticSyncTriggerPolicy {
    public static func selectedTypeCodes(
        for reason: AutomaticSyncReason,
        selectedEligibleTypeCodes: [String],
        pendingGenerations: [String: Int]
    ) -> [String] {
        let pendingTypeCodes = Array(pendingGenerations.keys)
        switch reason {
        case .scheduledRefresh, .directProcessing, .launchCatchUp, .observer, .observerBatch:
            return GenericQuantityCoveragePolicy.canonicalTypeCodes(
                for: pendingTypeCodes + selectedEligibleTypeCodes
            )
        case .manualSync:
            return GenericQuantityCoveragePolicy.canonicalTypeCodes(
                for: pendingTypeCodes
            )
        }
    }

    public static func admitsForegroundLaunchReconciliation(
        prerequisitesAreReady: Bool,
        opportunityWasConsumed: Bool
    ) -> Bool {
        prerequisitesAreReady
            && !opportunityWasConsumed
    }
}

enum AutomaticReadPriority {
    case changed, probe, waitingForCoverage
}

struct AutomaticReadPlan {
    static let maximumProbes = 2
    static let fileLimit = 8
    let ordered: [String]
    let probes: Set<String>
    let waitingForCoverage: Set<String>
    let deferredProbes: Int

    static func highWater(files: Int, bytes: Int) -> Bool {
        files >= fileLimit || bytes >= 8_000_000
    }

    init(continuation: [String], priorities: [String: AutomaticReadPriority], highWater: Bool) {
        let changed = continuation.filter { priorities[$0, default: .changed] == .changed }
        let candidates = continuation.filter { priorities[$0] == .probe }
        let selected = candidates.prefix(highWater ? 0 : Self.maximumProbes)
        ordered = changed + selected
        probes = Set(selected)
        waitingForCoverage = Set(continuation.filter { priorities[$0] == .waitingForCoverage })
        deferredProbes = candidates.count - selected.count
    }
}

public struct AutomaticSyncTypeResult: Equatable, Sendable {
    enum Query: Equatable, Sendable { case notRun, completed, ambiguous, failed, interrupted }
    enum Upload: Equatable, Sendable { case none, sealed }
    enum Coverage: Equatable, Sendable { case unresolved, eligible, awaitingProof }

    let query: Query
    fileprivate let inaccessible: Bool
    let upload: Upload
    let coverage: Coverage
    fileprivate enum Disposition: Equatable, Sendable {
        case noPayload
        case retryableReadFailure
        case unknownAvailability
        case payloadEnqueued
        case deferred
        case blocked
    }

    fileprivate let disposition: Disposition
    fileprivate let coveredGenerations: [String: Int]?
    fileprivate let clearedGenerations: [String: Int]?

    private init(
        disposition: Disposition,
        coveredGenerations: [String: Int]? = nil,
        clearedGenerations: [String: Int]? = nil,
        query: Query? = nil, upload: Upload? = nil, coverage: Coverage? = nil,
        inaccessible: Bool = false
    ) {
        self.inaccessible = inaccessible
        self.query = query ?? {
            switch disposition {
            case .noPayload, .payloadEnqueued: return .completed
            case .unknownAvailability: return .ambiguous
            case .retryableReadFailure: return .failed
            case .blocked, .deferred: return .notRun
            }
        }()
        self.upload = upload ?? (disposition == .payloadEnqueued ? .sealed : .none)
        self.coverage = coverage ?? (disposition == .noPayload ? .eligible :
            disposition == .payloadEnqueued ? .awaitingProof : .unresolved)
        self.disposition = disposition
        self.coveredGenerations = coveredGenerations
        self.clearedGenerations = clearedGenerations
    }

    public static let noPayload = Self(disposition: .noPayload)
    public static let retryableReadFailure = Self(disposition: .retryableReadFailure)
    public static let payloadEnqueued = Self(disposition: .payloadEnqueued)
    public static let blocked = Self(disposition: .blocked)
    static let interruptedRead = Self(disposition: .blocked, query: .interrupted)
    static let protectedDataUnavailable = Self(disposition: .deferred, inaccessible: true)

    public static func noPayloadCovering(
        _ generations: [String: Int]
    ) -> Self {
        Self(disposition: .noPayload, coveredGenerations: generations)
    }

    public static func noPayloadCovering(
        _ generations: [String: Int],
        clearing clearedGenerations: [String: Int]
    ) -> Self {
        Self(
            disposition: .noPayload,
            coveredGenerations: generations,
            clearedGenerations: clearedGenerations
        )
    }

    public static func retryableReadFailureCovering(
        _ generations: [String: Int]
    ) -> Self {
        Self(disposition: .retryableReadFailure, coveredGenerations: generations)
    }

    public static func unknownAvailabilityCovering(_ generations: [String: Int]) -> Self {
        Self(disposition: .unknownAvailability, coveredGenerations: generations)
    }

    static func sealedObservation(_ generations: [String: Int], hasRecords: Bool, eligible: Bool) -> Self {
        Self(disposition: .payloadEnqueued, coveredGenerations: generations,
             query: hasRecords ? .completed : .ambiguous, upload: .sealed,
             coverage: eligible ? .awaitingProof : .unresolved)
    }

    // A foreground pack reserves this lane but cannot claim a durable upload.
    static func stagedQuantityCovering(_ generations: [String: Int]) -> Self {
        Self(disposition: .payloadEnqueued, coveredGenerations: generations, upload: Upload.none)
    }

    public static func payloadEnqueuedCovering(_ generations: [String: Int]) -> Self {
        Self(disposition: .payloadEnqueued, coveredGenerations: generations)
    }

    public static func payloadEnqueuedCovering(
        _ generations: [String: Int],
        clearing clearedGenerations: [String: Int]
    ) -> Self {
        Self(
            disposition: .payloadEnqueued,
            coveredGenerations: generations,
            clearedGenerations: clearedGenerations
        )
    }

    public static func deferredCovering(_ generations: [String: Int]) -> Self {
        Self(disposition: .deferred, coveredGenerations: generations)
    }

    public static func deferredCovering(
        _ generations: [String: Int],
        clearing clearedGenerations: [String: Int]
    ) -> Self {
        Self(
            disposition: .deferred,
            coveredGenerations: generations,
            clearedGenerations: clearedGenerations
        )
    }
}

public final class AutomaticSyncEngine: @unchecked Sendable {
    public typealias CancelOwner = @Sendable () -> Void
    public typealias FinishOwner = @MainActor @Sendable () -> Void
    public typealias StartOwner = @MainActor @Sendable (
        _ cancelOwner: @escaping CancelOwner
    ) -> FinishOwner

    public struct Opportunity: Equatable, Sendable {
        public let reason: AutomaticSyncReason
        public let diagnosticRunID: UUID
        public let bootstrapBeforeRun: Bool
        public let processingRequestIDs: Set<UUID>
        let observerIDs: Set<UUID>
        // Coalescing can select launchCatchUp as the diagnostic reason while
        // a refresh, observer or processing grant shares the same pass.
        let requiresBackgroundDelivery: Bool

        fileprivate init(
            reason: AutomaticSyncReason,
            diagnosticRunID: UUID,
            bootstrapBeforeRun: Bool,
            processingRequestIDs: Set<UUID> = [],
            observerIDs: Set<UUID>? = nil,
            requiresBackgroundDelivery: Bool = false
        ) {
            self.requiresBackgroundDelivery = requiresBackgroundDelivery || (reason != .launchCatchUp && reason != .manualSync)
            self.observerIDs = observerIDs ?? (reason.observerTypeCodes.isEmpty ? [] : [diagnosticRunID])
            self.processingRequestIDs = processingRequestIDs
            self.reason = reason
            self.diagnosticRunID = diagnosticRunID
            self.bootstrapBeforeRun = bootstrapBeforeRun
        }

        fileprivate func coalescing(_ newer: Self) -> Self {
            let existingTypeCodes = reason.observerTypeCodes
            let newerTypeCodes = newer.reason.observerTypeCodes
            let coalescedReason: AutomaticSyncReason
            let coalescedRunID: UUID
            if !existingTypeCodes.isEmpty, newerTypeCodes.isEmpty {
                coalescedReason = newer.reason
                coalescedRunID = newer.diagnosticRunID
            } else if existingTypeCodes.isEmpty || newerTypeCodes.isEmpty {
                coalescedReason = reason
                coalescedRunID = diagnosticRunID
            } else {
                coalescedReason = .observerBatch(
                    typeCodes: Array(Set(existingTypeCodes + newerTypeCodes)).sorted()
                )
                coalescedRunID = diagnosticRunID
            }
            return Self(
                reason: coalescedReason,
                diagnosticRunID: coalescedRunID,
                bootstrapBeforeRun: bootstrapBeforeRun || newer.bootstrapBeforeRun,
                processingRequestIDs: processingRequestIDs.union(newer.processingRequestIDs),
                observerIDs: observerIDs.union(newer.observerIDs),
                requiresBackgroundDelivery: requiresBackgroundDelivery || newer.requiresBackgroundDelivery
            )
        }
    }

    public typealias ProcessType = @MainActor @Sendable (
        _ typeCode: String,
        _ pendingGenerations: [String: Int]
    ) async throws -> AutomaticSyncTypeResult
    public typealias ProcessPendingTypes = @MainActor @Sendable () async throws -> Bool
    public typealias PerformOpportunity = @MainActor @Sendable (
        _ opportunity: Opportunity,
        _ processPendingTypes: @escaping ProcessPendingTypes
    ) async throws -> Void

    public typealias SelectReads = @MainActor @Sendable (
        _ continuation: [String], _ generations: [String: Int]
    ) throws -> [String]

    public typealias LocalBoundary = @MainActor @Sendable ([String: Int], AutomaticSyncTypeResult) -> Void
    private let localBoundary: LocalBoundary
    private let selectReads: SelectReads?
    private let canStartAutomaticRead: @MainActor @Sendable () -> Bool
    private let pendingStore: BackgroundSyncSettingsStore
    private let processType: ProcessType
    private let performOpportunity: PerformOpportunity
    private let startOwner: StartOwner
    @MainActor private var activeTask: Task<Result<Void, Error>, Never>?
    // Keep each contribution until dispatch so cancelling a grant removes
    // exactly its bootstrap, delivery requirement and diagnostic reason.
    private typealias Request = (key: UUID, opportunity: Opportunity)
    @MainActor private var current: [Request] = []
    @MainActor private var trailing: [Request] = []
    @MainActor private var grantWaiters: [UUID: FollowerResultWaiter] = [:]
    @MainActor private var pass: Task<Void, Error>?
    @MainActor private var executionRevoked = false

    @MainActor
    private func revokePass() {
        executionRevoked = true
        pass?.cancel()
    }

    @MainActor var isRunning: Bool { activeTask != nil }
    @MainActor var activeReason: AutomaticSyncReason? { combined?.reason }
    @MainActor var includesLaunch: Bool { current.contains { $0.opportunity.reason == .launchCatchUp } }
    @MainActor var hasGrant: Bool { current.contains { grantWaiters[$0.key] != nil } }
    @MainActor private var combined: Opportunity? {
        guard let first = current.first else { return nil }
        return current.dropFirst().reduce(first.opportunity) { $0.coalescing($1.opportunity) }
    }
    private let ownsExecution: @MainActor @Sendable () -> Bool
    private let launchIsCurrent: @MainActor @Sendable () -> Bool

    @MainActor
    private final class OwnerCompletion {
        private var finishOwner: FinishOwner?

        func install(_ finishOwner: @escaping FinishOwner) {
            self.finishOwner = finishOwner
        }

        func finish() {
            let finishOwner = finishOwner
            self.finishOwner = nil
            finishOwner?()
        }
    }

    private final class FollowerResultWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<Void, Error>?, Never>?
        private var result: Result<Void, Error>?
        private var isCancelled = false

        func wait() async -> Result<Void, Error>? {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(returning: result)
                } else if isCancelled {
                    lock.unlock()
                    continuation.resume(returning: nil)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func complete(_ result: Result<Void, Error>) {
            lock.lock()
            guard !isCancelled, self.result == nil else {
                lock.unlock()
                return
            }
            let continuation = continuation
            self.continuation = nil
            if continuation == nil {
                self.result = result
            }
            lock.unlock()
            continuation?.resume(returning: result)
        }

        func cancel() {
            lock.lock()
            guard !isCancelled, result == nil else {
                lock.unlock()
                return
            }
            isCancelled = true
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: nil)
        }
    }

    public init(
        pendingStore: BackgroundSyncSettingsStore,
        processType: @escaping ProcessType,
        performOpportunity: PerformOpportunity? = nil,
        startOwner: StartOwner? = nil,
        selectReads: SelectReads? = nil,
        localBoundary: @escaping LocalBoundary = { _, _ in },
        ownsExecution: @escaping @MainActor @Sendable () -> Bool = { true },
        launchIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        canStartAutomaticRead: @escaping @MainActor @Sendable () -> Bool = { true }
    ) {
        self.canStartAutomaticRead = canStartAutomaticRead
        self.localBoundary = localBoundary
        self.ownsExecution = ownsExecution
        self.launchIsCurrent = launchIsCurrent
        self.selectReads = selectReads
        self.pendingStore = pendingStore
        self.processType = processType
        self.performOpportunity = performOpportunity ?? { _, processPendingTypes in
            _ = try await processPendingTypes()
        }
        self.startOwner = startOwner ?? { _ in {} }
    }

    @MainActor
    public func requestRun() async throws {
        let typeCodes = try pendingStore
            .loadPendingObserverTypeCodeGenerations().keys.sorted()
        try await requestRun(reason: .observerBatch(typeCodes: typeCodes))
    }

    @MainActor
    public func requestRun(
        reason: AutomaticSyncReason,
        diagnosticRunID: UUID = UUID(),
        bootstrapBeforeRun: Bool = false,
        processingRequestID: UUID? = nil
    ) async throws {
        let grant = bootstrapBeforeRun || processingRequestID != nil
        if grant || reason == .launchCatchUp { try Task.checkCancellation() }
        if reason == .launchCatchUp, !launchIsCurrent() { throw CancellationError() }
        // Diagnostic IDs are caller supplied and may be shared across requests.
        let key = UUID()
        if grant { grantWaiters[key] = FollowerResultWaiter() }
        let request = requestRunTask(key: key, for: Opportunity(
            reason: reason,
            diagnosticRunID: diagnosticRunID,
            bootstrapBeforeRun: bootstrapBeforeRun,
            processingRequestIDs: processingRequestID.map { [$0] } ?? []
        ))
        if let waiter = grantWaiters[key] {
            let result = await withTaskCancellationHandler {
                await waiter.wait()
            } onCancel: {
                Task { @MainActor in await self.cancelGrant(key) }
            }
            guard let result else { throw CancellationError() }
            try result.get()
            return
        }
        guard request.ownsTask else {
            let waiter = FollowerResultWaiter()
            Task { @MainActor in
                waiter.complete(await request.task.value)
            }
            let result = await withTaskCancellationHandler {
                await waiter.wait()
            } onCancel: {
                waiter.cancel()
            }
            try Task.checkCancellation()
            guard let result else { throw CancellationError() }
            try result.get()
            return
        }
        let result = await withTaskCancellationHandler {
            await request.task.value
        } onCancel: {
            request.task.cancel()
        }
        try result.get()
    }

    @MainActor
    public func requestRunWithoutWaiting(
        reason: AutomaticSyncReason,
        diagnosticRunID: UUID,
        processingRequestID: UUID? = nil
    ) {
        _ = requestRunTask(for: Opportunity(
            reason: reason,
            diagnosticRunID: diagnosticRunID,
            bootstrapBeforeRun: false,
            processingRequestIDs: processingRequestID.map { [$0] } ?? []
        ))
    }

    @MainActor
    private func cancelGrant(_ id: UUID) async {
        guard let waiter = grantWaiters.removeValue(forKey: id) else { return }
        trailing.removeAll { $0.key == id }
        if let index = current.firstIndex(where: { $0.key == id }) {
            current.remove(at: index)
            if current.isEmpty || !ownsExecution() {
                revokePass()
                _ = await pass?.result
            }
        }
        waiter.cancel()
    }

    @MainActor
    func sceneLeftActive() {
        trailing.removeAll { $0.opportunity.reason == .launchCatchUp }
        current.removeAll { $0.opportunity.reason == .launchCatchUp }
        if !ownsExecution() { revokePass() }
    }

    @MainActor
    func expireAssertion() {
        // The assertion's deadline cannot revoke a queued system grant.
        trailing.removeAll { !$0.opportunity.reason.observerTypeCodes.isEmpty }
        if pass == nil { current.removeAll { !$0.opportunity.reason.observerTypeCodes.isEmpty } }
        if !hasGrant { revokePass() }
    }

    @MainActor
    public func cancelActiveOwner() {
        trailing.removeAll()
        activeTask?.cancel()
    }

    @MainActor
    public func cancelAndWait() async {
        cancelActiveOwner()
        _ = await activeTask?.value
    }

    @MainActor
    private func requestRunTask(
        key: UUID = UUID(), for opportunity: Opportunity
    ) -> (task: Task<Result<Void, Error>, Never>, ownsTask: Bool) {
        if let activeTask {
            // Until dispatch, fold the whole burst into the same snapshot.
            // Once dispatched only one trailing observer set is needed.
            if !opportunity.observerIDs.isEmpty {
                if pass == nil, let index = current.firstIndex(where: { !$0.opportunity.observerIDs.isEmpty }) {
                    current[index].opportunity = current[index].opportunity.coalescing(opportunity)
                    return (activeTask, false)
                }
                if let index = trailing.firstIndex(where: { !$0.opportunity.observerIDs.isEmpty }) {
                    trailing[index].opportunity = trailing[index].opportunity.coalescing(opportunity)
                    return (activeTask, false)
                }
            }
            trailing.append((key, opportunity))
            return (activeTask, false)
        }
        current = [(key, opportunity)]
        let ownerCompletion = OwnerCompletion()
        let task = Task { @MainActor () -> Result<Void, Error> in
            defer { ownerCompletion.finish() }
            var result: Result<Void, Error> = .success(())
            repeat {
                let work = Task { @MainActor in
                    guard let opportunity = self.combined else { return }
                    guard self.ownsExecution() || Task.isCancelled else { throw CancellationError() }
                    try await self.performOpportunity(opportunity) {
                        try await self.processStableSnapshot(reason: opportunity.reason)
                    }
                }
                self.executionRevoked = false
                self.pass = work
                result = await withTaskCancellationHandler {
                    await work.result
                } onCancel: {
                    work.cancel()
                }
                self.pass = nil
                for request in self.current {
                    self.grantWaiters.removeValue(forKey: request.key)?.complete(result)
                }
                self.current = self.trailing
                self.trailing.removeAll()
            } while !Task.isCancelled && !self.current.isEmpty
            self.current.removeAll()
            self.activeTask = nil
            for waiter in self.grantWaiters.values { waiter.cancel() }
            self.grantWaiters.removeAll()
            return result
        }
        activeTask = task
        ownerCompletion.install(startOwner { task.cancel() })
        return (task, true)
    }

    @MainActor
    private func processStableSnapshot(reason: AutomaticSyncReason) async throws -> Bool {
        let pending = try pendingStore.loadPendingObserverTypeCodeGenerations()
        // Scheduled refresh is already spaced by the system. Give each such
        // opportunity a turn even if an observer failed just before it.
        let ready = reason == .manualSync || reason == .scheduledRefresh || reason == .directProcessing
            ? pending
            : pendingStore.readyGenerations(pending)
        let continuation = pendingStore.automaticSyncTypeCodesInContinuationOrder(Array(ready.keys))
        let typeCodes = reason == .manualSync
            ? ready.keys.sorted()
            : try selectReads?(continuation, ready) ?? continuation
        let selected = Set(typeCodes)
        let snapshot = ready.filter { selected.contains($0.key) }
        var handled: Set<String> = []
        var allAvailable = ready.count == snapshot.count
        for typeCode in typeCodes where !handled.contains(typeCode) {
            try Task.checkCancellation()
            guard let generation = snapshot[typeCode] else { continue }
            // Manual preflight can also lose foreground admission while suspended.
            guard canStartAutomaticRead() else { return false }
            let result = try await processType(typeCode, snapshot)
            guard activeTask?.isCancelled != true else { throw CancellationError() }
            // An expired read spent its turn, but its result cannot retire work.
            // Preserve the existing blocked-lane rotation on a live pass.
            if reason != .manualSync, !result.inaccessible, !executionRevoked || result.query != .notRun {
                try pendingStore.advanceAutomaticSyncContinuation(after: typeCode, in: typeCodes)
            }
            guard !executionRevoked else { throw CancellationError() }
            guard !result.inaccessible else { return false }
            let coveredGenerations = (result.coveredGenerations ?? [typeCode: generation])
                .filter { snapshot[$0.key] == $0.value }
            handled.formUnion(coveredGenerations.keys)
            if reason != .manualSync {
                if result.disposition != .deferred { pendingStore.finishDeferredTurn(typeCode) }
                switch result.disposition {
                case .retryableReadFailure, .unknownAvailability:
                    pendingStore.noteReadFailure(for: Array(coveredGenerations.keys))
                case .noPayload, .payloadEnqueued:
                    pendingStore.clearReadFailures(for: Array(coveredGenerations.keys))
                case .deferred, .blocked:
                    break
                }
            }
            let clearedGenerations = (
                result.clearedGenerations
                    ?? (result.coverage == .eligible ? coveredGenerations : [:])
            ).filter { snapshot[$0.key] == $0.value }
            if !clearedGenerations.isEmpty {
                try pendingStore.clearPendingObserverTypeCodes(
                    matching: clearedGenerations,
                    typeCodes: clearedGenerations.keys.sorted()
                )
            }
            // Resolve only the observed generations covered by this local result.
            // Publication has returned and any no-change retirement is durable.
            localBoundary(coveredGenerations, result)
            if result.coverage == .unresolved && result.upload == .sealed {
                // A sealed fence still needs a future read. Never clear on ACK.
                allAvailable = false
            }
            switch result.disposition {
            case .noPayload:
                break
            case .retryableReadFailure:
                break
            case .unknownAvailability:
                allAvailable = false
            case .deferred:
                allAvailable = false
            case .payloadEnqueued:
                break
            case .blocked:
                return false
            }
            try Task.checkCancellation()
        }
        return allAvailable
    }
}

public enum HealthBridgeSyncExecutionMode: Equatable, Sendable {
    case foreground
    case automatic

    public var shouldRequestReadAuthorization: Bool {
        self == .foreground
    }

    public var cursorlessFallbackDays: Int? {
        self == .automatic ? 1 : nil
    }

    public var shouldAttemptInlineDirectDelivery: Bool {
        true
    }

    public func shouldPersistSharedProgress(hadUsableCursor: Bool) -> Bool {
        self == .foreground || hadUsableCursor
    }
}

public enum HealthBridgeBackgroundSync {
    public static var appRefreshIdentifier: String {
        HealthBridgeAppIdentity.appRefreshIdentifier
    }
    public static let defaultMinimumInterval: TimeInterval = 15 * 60
    public static let defaultObservedHealthTypes: [HealthBridgeHealthType] = [.steps, .workouts, .sleepAnalysis]
    public static let dailyActivityTypeCodes = [
        "basal_energy",
        "distance_walking_running",
        "energy",
        "exercise_time",
        "flights_climbed",
        "stand_time",
        "steps",
    ]

    public static var supportedAutomaticQuantityTypeCodes: [String] {
        GenericQuantityCoveragePolicy.supportedQuantityEntries().map(\.typeCode)
    }

    public static var supportedUnifiedReadTypeCodes: [String] {
        Array(Set(
            HealthBridgeHealthType.dedicatedSyncTypes.map(\.typeCode)
                + supportedAutomaticQuantityTypeCodes
        )).sorted()
    }

    public static var observedHealthTypes: [HealthBridgeHealthType] {
        defaultObservedHealthTypes
    }

    public static var allKnownBackgroundDeliveryHealthTypes: [HealthBridgeHealthType] {
        appendUnique(
            defaultObservedHealthTypes,
            automaticQuantityHealthTypes(typeCodes: supportedAutomaticQuantityTypeCodes)
        )
    }

    public static func observedHealthTypes(
        automaticQuantityTypeCodes: [String]
    ) -> [HealthBridgeHealthType] {
        appendUnique(
            defaultObservedHealthTypes,
            automaticQuantityHealthTypes(typeCodes: automaticQuantityTypeCodes)
        )
    }

    public static func backgroundDeliveryRegistrationPlan(
        automaticQuantityTypeCodes: [String]
    ) -> BackgroundDeliveryRegistrationPlan {
        BackgroundDeliveryRegistrationPlan(
            observedHealthTypes: observedHealthTypes(
                automaticQuantityTypeCodes: automaticQuantityTypeCodes
            )
        )
    }

    public static func refreshSummary(
        succeeded: Bool,
        stepsSucceeded: Bool,
        dailyActivitySucceeded: Bool,
        workoutsSucceeded: Bool,
        sleepSucceeded: Bool,
        pendingOutboxCount: Int,
        quantityStatus: BackgroundQuantitySyncStatus = .noWork
    ) -> String {
        var laneParts = [
            "steps=\(stepsSucceeded ? "ok" : "failed")",
            "daily_activity=\(dailyActivitySucceeded ? "ok" : "failed")",
            "workouts=\(workoutsSucceeded ? "ok" : "failed")",
            "sleep=\(sleepSucceeded ? "ok" : "failed")",
        ]
        if let quantityFragment = quantityStatus.summaryFragment {
            laneParts.append(quantityFragment)
        }
        laneParts.append("pending_outbox=\(pendingOutboxCount)")
        return "Background refresh \(succeeded ? "completed" : "finished with errors"): "
            + laneParts.joined(separator: ", ")
            + "."
    }

    public static func nextEarliestBeginDate(
        enabled: Bool,
        now: Date = Date(),
        minimumInterval: TimeInterval = defaultMinimumInterval
    ) -> Date? {
        guard enabled else { return nil }
        return now.addingTimeInterval(minimumInterval)
    }

    private static func automaticQuantityHealthTypes(
        typeCodes: [String]
    ) -> [HealthBridgeHealthType] {
        GenericQuantityCoveragePolicy.coveragePlan(availableTypeCodes: typeCodes)
            .availableEntries
            .map(HealthKitTypeCatalog.healthType(from:))
    }

    private static func appendUnique(
        _ base: [HealthBridgeHealthType],
        _ additions: [HealthBridgeHealthType]
    ) -> [HealthBridgeHealthType] {
        var seen = Set(base.map(\.typeCode))
        var result = base
        for healthType in additions where !seen.contains(healthType.typeCode) {
            result.append(healthType)
            seen.insert(healthType.typeCode)
        }
        return result
    }
}

public enum BackgroundUploadCancellationPolicy {
    public static func canBeginDirectTransfer(
        cancellationWasFullyFinalized: Bool,
        hasPendingUploadTasks: Bool
    ) -> Bool {
        cancellationWasFullyFinalized && !hasPendingUploadTasks
    }
}

public enum BackgroundUploadCancellationCertificationPolicy {
    public static func canCertifyFullyFinalized(
        barrierFinalized: Bool,
        eventCycleFinalized: Bool,
        finalTaskSetIsEmpty: Bool,
        finalCoordinatorIsIdle: Bool,
        coordinatorGenerationIsStable: Bool,
        introducedTaskAfterWait: Bool
    ) -> Bool {
        barrierFinalized
            && eventCycleFinalized
            && finalTaskSetIsEmpty
            && finalCoordinatorIsIdle
            && coordinatorGenerationIsStable
            && !introducedTaskAfterWait
    }
}

public enum AutomaticSyncMailboxReconciliationPoint: Equatable, Sendable {
    case beforePayloadGeneration
    case afterDurableEnqueue
}

public enum AutomaticSyncMailboxDeliveryPhase: Equatable, Sendable {
    case advanceOrReconcileFIFOHead
    case publishFIFOHead
}

public enum AutomaticSyncBackgroundOpportunityPolicy {
    public static func deliveryPhase(
        usesMailboxTransport: Bool,
        at point: AutomaticSyncMailboxReconciliationPoint
    ) -> AutomaticSyncMailboxDeliveryPhase? {
        guard usesMailboxTransport else { return nil }
        switch point {
        case .beforePayloadGeneration:
            return .advanceOrReconcileFIFOHead
        case .afterDurableEnqueue:
            return .publishFIFOHead
        }
    }
}

public enum AutomaticSyncMailboxReconciliationResult: Equatable, Sendable {
    case completed(pendingCount: Int)
    case terminalHold(pendingCount: Int)
    case failed
    case cancelled

    public var lifecycleOutcome: BackgroundSyncRunOutcome {
        switch self {
        case .completed:
            return .completed
        case .terminalHold, .failed, .cancelled:
            return .interrupted
        }
    }

    public var lifecycleSucceeded: Bool {
        if case .completed = self { return true }
        return false
    }

    public var isTerminalHold: Bool {
        if case .terminalHold = self { return true }
        return false
    }

    public var shouldScheduleRetry: Bool {
        switch self {
        case .completed, .failed:
            return true
        case .terminalHold, .cancelled:
            return false
        }
    }

    public var pendingCount: Int? {
        switch self {
        case .completed(let pendingCount), .terminalHold(let pendingCount):
            return pendingCount
        case .failed, .cancelled:
            return nil
        }
    }
}

@MainActor
public enum AutomaticSyncDisableCoordinator {
    public static func disable(
        publishDisabled: () -> Void,
        stopObserverDelivery: () -> Void,
        persistDisabled: () throws -> Void,
        cancelForegroundPayloads: () async -> Void,
        cancelBackgroundPayloads: () async -> Void
    ) async throws {
        publishDisabled()
        stopObserverDelivery()
        let persistenceResult = Result { try persistDisabled() }
        await cancelForegroundPayloads()
        await cancelBackgroundPayloads()
        try persistenceResult.get()
    }
}

public enum BackgroundSyncRunOutcome: String, Equatable, Sendable {
    case waitingForCoverage
    case partial
    case accepted
    case skipped
    case interrupted
    case completed
}

public struct BackgroundSyncLastRun: Equatable {
    public let startedAt: String
    public let finishedAt: String?
    public let outcome: BackgroundSyncRunOutcome
    public let succeeded: Bool
    public let summary: String

    public init(
        startedAt: String,
        finishedAt: String?,
        succeeded: Bool,
        summary: String,
        outcome: BackgroundSyncRunOutcome = .completed
    ) {
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outcome = outcome
        self.succeeded = succeeded
        self.summary = summary
    }

    public var userVisibleSummary: String {
        switch outcome {
        case .waitingForCoverage:
            return "Waiting for a later check of incomplete daily coverage."
        case .partial:
            return succeeded ? "Last sync made progress. More data remains to sync." : "Last background sync was interrupted."
        case .accepted:
            return "Last background sync started but did not finish."
        case .skipped:
            return "Last background sync was skipped."
        case .interrupted:
            return "Last background sync was interrupted."
        case .completed:
            return succeeded
                ? "Last background sync completed."
                : "Last background sync did not complete."
        }
    }
}

public struct BackgroundDeliveryRegistrationStatus: Equatable {
    public let attemptedAt: String
    public let succeeded: Bool
    public let summary: String

    public init(attemptedAt: String, succeeded: Bool, summary: String) {
        self.attemptedAt = attemptedAt
        self.succeeded = succeeded
        self.summary = summary
    }
}

public struct BackgroundTaskScheduleStatus: Equatable {
    public let attemptedAt: String
    public let status: String
    public let summary: String

    public init(attemptedAt: String, status: String, summary: String) {
        self.attemptedAt = attemptedAt
        self.status = status
        self.summary = summary
    }
}

public struct BackgroundWakeEvent: Equatable {
    public let enteredAt: String
    public let source: String
    public let summary: String

    public init(enteredAt: String, source: String, summary: String) {
        self.enteredAt = enteredAt
        self.source = source
        self.summary = summary
    }
}

public enum BackgroundSyncSettingsStoreError: Error, Equatable {
    case persistenceFailed
}

public protocol BackgroundSyncDisableIntentStoring: AnyObject {
    var isDisableIntentPending: Bool { get }
    func markDisableIntentPending() throws
    func clearDisableIntent() throws
}

public final class FileBackgroundSyncDisableIntentStore: BackgroundSyncDisableIntentStoring {
    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public convenience init(fileManager: FileManager = .default) {
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        self.init(
            fileURL: applicationSupport
                .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
                .appendingPathComponent("automatic-sync-disable-intent", isDirectory: false),
            fileManager: fileManager
        )
    }

    public var isDisableIntentPending: Bool {
        fileManager.fileExists(atPath: fileURL.path)
    }

    public func markDisableIntentPending() throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("disabled\n".utf8).write(to: fileURL, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }

    public func clearDisableIntent() throws {
        guard isDisableIntentPending else { return }
        try fileManager.removeItem(at: fileURL)
    }
}

private final class EphemeralBackgroundSyncDisableIntentStore:
    BackgroundSyncDisableIntentStoring
{
    private var pending = false

    var isDisableIntentPending: Bool { pending }

    func markDisableIntentPending() {
        pending = true
    }

    func clearDisableIntent() {
        pending = false
    }
}

public protocol BackgroundObserverDirtinessStoring: AnyObject {
    func loadGenerations() throws -> [String: Int]
    func saveGenerations(_ generations: [String: Int]) throws
}

private func canonicalObserverGenerations(_ generations: [String: Int]) -> [String: Int] {
    var result: [String: Int] = [:]
    for (typeCode, value) in generations where value > 0 {
        let lane = GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)
        result[lane] = max(result[lane] ?? 0, value)
    }
    return result
}

public final class FileBackgroundObserverDirtinessStore:
    BackgroundObserverDirtinessStoring
{
    fileprivate struct Snapshot: Codable {
        let version: Int
        let generations: [String: Int]
        let retiredGenerations: [String: Int]?
        var probes: [String: Int]?
        var pendingSince: [String: Date]?
        var sleepSuccessor: Bool?
    }

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public convenience init(fileManager: FileManager = .default) {
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        self.init(
            fileURL: applicationSupport
                .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
                .appendingPathComponent("observer-dirtiness.json", isDirectory: false),
            fileManager: fileManager
        )
    }

    fileprivate func loadSnapshot() throws -> Snapshot {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return Snapshot(version: 1, generations: [:], retiredGenerations: nil)
        }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.version == 1, snapshot.generations.values.allSatisfy({ $0 > 0 }),
              snapshot.retiredGenerations?.values.allSatisfy({ $0 > 0 }) != false else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
        return snapshot
    }

    public func loadGenerations() throws -> [String: Int] {
        try loadSnapshot().generations
    }

    public func saveGenerations(_ generations: [String: Int]) throws {
        let previous = try loadSnapshot()
        let pending = canonicalObserverGenerations(generations)
        let old = canonicalObserverGenerations(previous.generations)
        let retired = canonicalObserverGenerations(previous.retiredGenerations ?? [:])
            .merging(old.filter { pending[$0.key] == nil }, uniquingKeysWith: max)
        guard pending.allSatisfy({ $0.value > (retired[$0.key] ?? 0) && $0.value >= (old[$0.key] ?? 0) }) else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
        try saveGenerations(pending, retired: retired)
    }

    fileprivate func saveGenerations(
        _ generations: [String: Int], retired: [String: Int], probes: Set<String> = [], now: Date = Date(),
        fullSleepPage: Bool = false
    ) throws {
        if generations.isEmpty && retired.isEmpty {
            guard fileManager.fileExists(atPath: fileURL.path) else { return }
            try fileManager.removeItem(at: fileURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let previous = try loadSnapshot()
        var reserved = (previous.probes ?? [:]).filter { generations[$0.key] == $0.value }
        for type in probes { reserved[type] = generations[type] }
        let sleep = HealthBridgeHealthType.sleepAnalysis.typeCode
        let successor = generations[sleep] != nil && (fullSleepPage || previous.sleepSuccessor == true)
        if successor { reserved[sleep] = nil }
        let since = Dictionary(uniqueKeysWithValues: generations.keys.map {
            ($0, previous.pendingSince?[$0] ?? now)
        })
        let data = try encoder.encode(
            Snapshot(version: 1, generations: generations, retiredGenerations: retired.isEmpty ? nil : retired,
                     probes: reserved.isEmpty ? nil : reserved, pendingSince: since,
                     sleepSuccessor: successor ? true : nil)
        )
        try writePrivateData(data, to: fileURL)
    }

    fileprivate func writePrivateData(_ data: Data, to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.write(to: fileURL, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableFileURL = fileURL
        try mutableFileURL.setResourceValues(resourceValues)
        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: fileURL.path
        )
        #endif
    }
}

private final class UserDefaultsBackgroundObserverDirtinessStore:
    BackgroundObserverDirtinessStoring
{
    private let userDefaults: UserDefaults
    private let key: String

    init(userDefaults: UserDefaults, key: String) {
        self.userDefaults = userDefaults
        self.key = key
    }

    func loadGenerations() throws -> [String: Int] {
        guard let value = userDefaults.object(forKey: key) else { return [:] }
        guard let generations = value as? [String: Int], generations.values.allSatisfy({ $0 > 0 }) else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
        return generations
    }

    func saveGenerations(_ generations: [String: Int]) throws {
        if generations.isEmpty {
            userDefaults.removeObject(forKey: key)
        } else {
            userDefaults.set(generations, forKey: key)
        }
        guard userDefaults.synchronize() else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
    }
}

public final class BackgroundSyncSettingsStore {
    private final class WakeEventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let userDefaults: UserDefaults
        private let dateFormatter: ISO8601DateFormatter

        init(userDefaults: UserDefaults) {
            self.userDefaults = userDefaults
            self.dateFormatter = ISO8601DateFormatter()
            self.dateFormatter.formatOptions = [.withInternetDateTime]
            self.dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        }

        func record(at enteredAt: Date, source: String, summary: String) {
            lock.lock()
            defer { lock.unlock() }
            userDefaults.set(
                dateFormatter.string(from: enteredAt),
                forKey: Key.lastWakeEnteredAt
            )
            userDefaults.set(source, forKey: Key.lastWakeSource)
            userDefaults.set(summary, forKey: Key.lastWakeSummary)
            _ = userDefaults.synchronize()
        }
    }

    private enum Key {
        static let isEnabled = "healthBridge.backgroundSync.enabled"
        static let lastStartedAt = "healthBridge.backgroundSync.lastStartedAt"
        static let lastFinishedAt = "healthBridge.backgroundSync.lastFinishedAt"
        static let lastOutcome = "healthBridge.backgroundSync.lastOutcome"
        static let lastSucceeded = "healthBridge.backgroundSync.lastSucceeded"
        static let lastSummary = "healthBridge.backgroundSync.lastSummary"
        static let lastSkippedStartedAt =
            "healthBridge.backgroundSync.lastSkippedStartedAt"
        static let lastSkippedFinishedAt =
            "healthBridge.backgroundSync.lastSkippedFinishedAt"
        static let lastSkippedSummary =
            "healthBridge.backgroundSync.lastSkippedSummary"
        static let lastRegistrationAttemptedAt = "healthBridge.backgroundDelivery.lastRegistrationAttemptedAt"
        static let lastRegistrationSucceeded = "healthBridge.backgroundDelivery.lastRegistrationSucceeded"
        static let lastRegistrationSummary = "healthBridge.backgroundDelivery.lastRegistrationSummary"
        static let lastTaskScheduleAttemptedAt = "healthBridge.bgTask.lastScheduleAttemptedAt"
        static let lastTaskScheduleStatus = "healthBridge.bgTask.lastScheduleStatus"
        static let lastTaskScheduleSummary = "healthBridge.bgTask.lastScheduleSummary"
        static let directSchedule = "healthBridge.directProcessing.lastSchedule"
        static let lastWakeEnteredAt = "healthBridge.backgroundWake.lastEnteredAt"
        static let lastWakeSource = "healthBridge.backgroundWake.lastSource"
        static let lastWakeSummary = "healthBridge.backgroundWake.lastSummary"
        static let pendingObserverTypeCodeGenerations =
            "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations"
        static let retiredObserverGenerations = "healthBridge.backgroundSync.retiredObserverGenerations"
        static let sleepSuccessor = "healthBridge.backgroundSync.sleepSuccessor"
        static let missedObserver = "healthBridge.backgroundSync.missedObserver"
        static let automaticSchedule = "healthBridge.backgroundSync.schedule"
        static let automaticSyncContinuationTypeCode =
            "healthBridge.backgroundSync.nextScheduledWorkLaneID"
        static let mailboxAckScanCheckpoint =
            "healthBridge.backgroundSync.mailboxAckScanCheckpoint"
        static let mailboxAckScanCheckpointGeneration =
            "healthBridge.backgroundSync.mailboxAckScanCheckpointGeneration"
    }

    private let userDefaults: UserDefaults
    private let disableIntentStore: any BackgroundSyncDisableIntentStoring
    private let observerDirtinessStore: any BackgroundObserverDirtinessStoring
    private let observerDirtinessUsesUserDefaults: Bool
    private let dateFormatter: ISO8601DateFormatter
    private let wakeEventRecorder: WakeEventRecorder
    let observerRecovery: ObserverRecovery

    public convenience init() {
        self.init(
            userDefaults: .standard,
            disableIntentStore: FileBackgroundSyncDisableIntentStore(),
            observerDirtinessStore: FileBackgroundObserverDirtinessStore()
        )
    }

    public init(
        userDefaults: UserDefaults,
        disableIntentStore: (any BackgroundSyncDisableIntentStoring)? = nil,
        observerDirtinessStore: (any BackgroundObserverDirtinessStoring)? = nil
    ) {
        self.userDefaults = userDefaults
        self.wakeEventRecorder = WakeEventRecorder(userDefaults: userDefaults)
        self.observerRecovery = ObserverRecovery(userDefaults)
        self.disableIntentStore = disableIntentStore
            ?? EphemeralBackgroundSyncDisableIntentStore()
        if let observerDirtinessStore {
            self.observerDirtinessStore = observerDirtinessStore
            self.observerDirtinessUsesUserDefaults = false
        } else {
            self.observerDirtinessStore = UserDefaultsBackgroundObserverDirtinessStore(
                userDefaults: userDefaults,
                key: Key.pendingObserverTypeCodeGenerations
            )
            self.observerDirtinessUsesUserDefaults = true
        }
        self.dateFormatter = ISO8601DateFormatter()
        self.dateFormatter.formatOptions = [.withInternetDateTime]
        self.dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    }

    public var isEnabled: Bool {
        !disableIntentStore.isDisableIntentPending
            && userDefaults.bool(forKey: Key.isEnabled)
    }

    public var lastRun: BackgroundSyncLastRun? {
        guard
            let startedAt = userDefaults.string(forKey: Key.lastStartedAt),
            let summary = userDefaults.string(forKey: Key.lastSummary)
        else {
            return nil
        }
        let outcome = userDefaults.string(forKey: Key.lastOutcome)
            .flatMap(BackgroundSyncRunOutcome.init(rawValue:))
            ?? .completed
        return BackgroundSyncLastRun(
            startedAt: startedAt,
            finishedAt: userDefaults.string(forKey: Key.lastFinishedAt),
            succeeded: userDefaults.bool(forKey: Key.lastSucceeded),
            summary: summary,
            outcome: outcome
        )
    }

    public var lastRegistration: BackgroundDeliveryRegistrationStatus? {
        guard
            let attemptedAt = userDefaults.string(forKey: Key.lastRegistrationAttemptedAt),
            let summary = userDefaults.string(forKey: Key.lastRegistrationSummary)
        else {
            return nil
        }
        return BackgroundDeliveryRegistrationStatus(
            attemptedAt: attemptedAt,
            succeeded: userDefaults.bool(forKey: Key.lastRegistrationSucceeded),
            summary: summary
        )
    }

    public var lastSkippedRun: BackgroundSyncLastRun? {
        guard
            let startedAt = userDefaults.string(forKey: Key.lastSkippedStartedAt),
            let finishedAt = userDefaults.string(forKey: Key.lastSkippedFinishedAt),
            let summary = userDefaults.string(forKey: Key.lastSkippedSummary)
        else {
            return nil
        }
        return BackgroundSyncLastRun(
            startedAt: startedAt,
            finishedAt: finishedAt,
            succeeded: false,
            summary: summary,
            outcome: .skipped
        )
    }

    public var lastTaskSchedule: BackgroundTaskScheduleStatus? {
        guard
            let attemptedAt = userDefaults.string(forKey: Key.lastTaskScheduleAttemptedAt),
            let status = userDefaults.string(forKey: Key.lastTaskScheduleStatus),
            let summary = userDefaults.string(forKey: Key.lastTaskScheduleSummary)
        else {
            return nil
        }
        return BackgroundTaskScheduleStatus(
            attemptedAt: attemptedAt,
            status: status,
            summary: summary
        )
    }

    var lastDirectProcessingSchedule: BackgroundTaskScheduleStatus? {
        guard let record = userDefaults.dictionary(forKey: Key.directSchedule) as? [String: String],
              let attemptedAt = record["attemptedAt"], let status = record["status"],
              let summary = record["summary"] else { return nil }
        return BackgroundTaskScheduleStatus(attemptedAt: attemptedAt, status: status, summary: summary)
    }

    public var lastWakeEvent: BackgroundWakeEvent? {
        guard
            let enteredAt = userDefaults.string(forKey: Key.lastWakeEnteredAt),
            let source = userDefaults.string(forKey: Key.lastWakeSource),
            let summary = userDefaults.string(forKey: Key.lastWakeSummary)
        else {
            return nil
        }
        return BackgroundWakeEvent(
            enteredAt: enteredAt,
            source: source,
            summary: summary
        )
    }

    public func loadPendingObserverTypeCodeGenerations() throws -> [String: Int] {
        try observerGenerationState().pending
    }

    private func observerGenerationState() throws -> (pending: [String: Int], retired: [String: Int]) {
        let file = observerDirtinessStore as? FileBackgroundObserverDirtinessStore
        let snapshot = try file?.loadSnapshot()
        var persisted = try snapshot?.generations ?? observerDirtinessStore.loadGenerations()
        let defaultsRetired: [String: Int]
        if let value = userDefaults.object(forKey: Key.retiredObserverGenerations) {
            guard let floors = value as? [String: Int], floors.values.allSatisfy({ $0 > 0 }) else {
                throw BackgroundSyncSettingsStoreError.persistenceFailed
            }
            defaultsRetired = floors
        } else {
            defaultsRetired = [:]
        }
        let retired = canonicalObserverGenerations((snapshot?.retiredGenerations ?? [:]).merging(defaultsRetired, uniquingKeysWith: max))
        if !observerDirtinessUsesUserDefaults {
            let legacyStore = UserDefaultsBackgroundObserverDirtinessStore(
                userDefaults: userDefaults,
                key: Key.pendingObserverTypeCodeGenerations
            )
            for (typeCode, generation) in try legacyStore.loadGenerations() {
                let canonical = GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)
                if generation > (retired[canonical] ?? 0) {
                    persisted[typeCode] = max(generation, persisted[typeCode] ?? 0)
                }
            }
        }
        let pending = canonicalObserverGenerations(persisted).filter { $0.value > (retired[$0.key] ?? 0) }
        return (pending, retired)
    }

    public var pendingObserverTypeCodeGenerations: [String: Int] {
        (try? loadPendingObserverTypeCodeGenerations()) ?? [:]
    }

    public var pendingObserverTypeCodes: [String] {
        pendingObserverTypeCodeGenerations.keys.sorted()
    }

    public func mailboxAckScanCheckpoint(
        receiverGeneration: String
    ) -> String? {
        guard userDefaults.string(forKey: Key.mailboxAckScanCheckpointGeneration)
            == receiverGeneration else {
            return nil
        }
        return userDefaults.string(forKey: Key.mailboxAckScanCheckpoint)
    }

    public func persistMailboxAckScanCheckpoint(
        _ checkpoint: String,
        receiverGeneration: String
    ) throws {
        userDefaults.set(checkpoint, forKey: Key.mailboxAckScanCheckpoint)
        userDefaults.set(
            receiverGeneration,
            forKey: Key.mailboxAckScanCheckpointGeneration
        )
        guard userDefaults.synchronize() else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
    }

    public func markPendingObserverTypeCodes(_ typeCodes: [String]) throws {
        try markPending(typeCodes, speculative: false, now: Date())
    }

    // The watchdog can only write the scope marker. Generation and schedule
    // mutations stay with the admission owner, outside this short lock.
    final class ObserverRecovery: @unchecked Sendable {
        struct Ticket: Hashable, Sendable {
            let scope: String
            fileprivate let epoch: UInt64
        }

        private let defaults: UserDefaults
        private let lock = NSLock()
        private var epoch: UInt64 = 0
        private var revision: UInt64 = 0

        fileprivate init(_ defaults: UserDefaults) { self.defaults = defaults }

        func ticket(for scope: String) -> Ticket {
            lock.withLock { Ticket(scope: scope, epoch: epoch) }
        }

        func revokeTickets() {
            lock.withLock { epoch &+= 1 }
        }

        func recordWithRetry(_ ticket: Ticket) -> Bool {
            if record(ticket) { return true }
            return record(ticket)
        }

        fileprivate func record(_ ticket: Ticket) -> Bool {
            lock.withLock {
                guard ticket.epoch == epoch else { return false }
                revision &+= 1
                defaults.set(ticket.scope, forKey: Key.missedObserver)
                return defaults.synchronize() && defaults.string(forKey: Key.missedObserver) == ticket.scope
            }
        }

        fileprivate func current(_ scope: String) -> UInt64? {
            lock.withLock { defaults.string(forKey: Key.missedObserver) == scope ? revision : nil }
        }

        fileprivate func retire(_ scope: String, matching saved: UInt64) throws {
            try lock.withLock {
                // A new timeout during journal I/O needs its own recovery.
                guard revision == saved, defaults.string(forKey: Key.missedObserver) == scope else { return }
                defaults.removeObject(forKey: Key.missedObserver)
                guard defaults.synchronize() else {
                    defaults.set(scope, forKey: Key.missedObserver)
                    throw BackgroundSyncSettingsStoreError.persistenceFailed
                }
            }
        }
    }

    @discardableResult
    func recordMissedObserver(scope: String) -> Bool {
        observerRecovery.record(observerRecovery.ticket(for: scope))
    }

    func needsObserverRecovery(scope: String) -> Bool {
        observerRecovery.current(scope) != nil
    }

    func recoverMissedObserver(scope: String, eligible: [String]) throws {
        guard !eligible.isEmpty, let saved = observerRecovery.current(scope) else { return }
        try markPendingObserverTypeCodes(eligible)
        try observerRecovery.retire(scope, matching: saved)
    }

    func admitObserver(_ type: String) throws -> Int {
        let code = GenericQuantityCoveragePolicy.canonicalTypeCode(for: type)
        guard let generation = try markPending([code], speculative: false, now: Date())[code] else {
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
        return generation
    }

    @discardableResult
    private func markPending(_ typeCodes: [String], speculative: Bool, now: Date) throws -> [String: Int] {
        var state = try observerGenerationState()
        let previous = Set(state.pending.keys)
        for typeCode in GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes) {
            let current = max(state.pending[typeCode] ?? 0, state.retired[typeCode] ?? 0)
            guard current < Int.max else { throw BackgroundSyncSettingsStoreError.persistenceFailed }
            state.pending[typeCode] = current + 1
        }
        try saveObserverGenerationState(state.pending, retired: state.retired,
                                        probes: speculative ? Set(typeCodes) : [], now: now)
        var schedule = loadSchedule()
        for type in GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes) {
            schedule.retryAfter[type] = nil
            schedule.lastFailure[type] = nil
            if !observerDirtinessUsesUserDefaults { continue }
            if schedule.probes == nil { schedule.probes = [:] }
            schedule.probes?[type] = speculative ? state.pending[type] : nil
        }
        schedule.order = schedule.ordered(previous) + Set(state.pending.keys).subtracting(previous).sorted()
        saveSchedule(schedule)
        return state.pending
    }

    public func clearPendingObserverTypeCodes(
        matching expectedGenerations: [String: Int],
        typeCodes: [String]
    ) throws {
        var state = try observerGenerationState()
        var changed = false
        for typeCode in GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes) {
            guard let expectedGeneration = expectedGenerations[typeCode],
                  state.pending[typeCode] == expectedGeneration else {
                continue
            }
            state.retired[typeCode] = max(state.retired[typeCode] ?? 0, expectedGeneration)
            state.pending.removeValue(forKey: typeCode)
            changed = true
        }
        if changed { try saveObserverGenerationState(state.pending, retired: state.retired) }
    }

    // Scheduling hints are disposable. A damaged hint must never invalidate
    // the durable observer generations or their retirement floors.
    private struct Schedule: Codable {
        static let cooldown: TimeInterval = 5 * 60
        static let staleInterval: TimeInterval = 60 * 60
        var probes: [String: Int]?
        var deferredTurns: [String: Int]?
        var missedDailyTurns: [String]?
        var order: [String] = []
        var lastCheck: [String: Date] = [:]
        var lastFailure: [String: Date] = [:]
        var retryAfter: [String: Date] = [:]
        var firstWake: Date?
        var lastSweep: Date?
        var lastProbe: String?

        func ordered(_ pending: Set<String>) -> [String] {
            var remaining = pending
            return order.filter { remaining.remove($0) != nil } + remaining.sorted()
        }
    }

    private var scheduleURL: URL? {
        (observerDirtinessStore as? FileBackgroundObserverDirtinessStore)?
            .fileURL.appendingPathExtension("schedule")
    }

    private func loadSchedule() -> Schedule {
        let data: Data?
        if let scheduleURL {
            data = try? Data(contentsOf: scheduleURL)
        } else {
            data = userDefaults.data(forKey: Key.automaticSchedule)
        }
        guard let data, var decoded = try? JSONDecoder().decode(Schedule.self, from: data) else {
            return Schedule()
        }
        decoded.deferredTurns = decoded.deferredTurns?.filter { (0...100).contains($0.value) }
        return decoded
    }

    private func saveSchedule(_ schedule: Schedule) {
        guard let data = try? JSONEncoder().encode(schedule) else { return }
        if let file = observerDirtinessStore as? FileBackgroundObserverDirtinessStore, let scheduleURL {
            try? file.writePrivateData(data, to: scheduleURL)
        } else {
            userDefaults.set(data, forKey: Key.automaticSchedule)
        }
    }

    func automaticSyncTypeCodesInContinuationOrder(_ typeCodes: [String]) -> [String] {
        loadSchedule().ordered(Set(GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes)))
    }

    // A speculative lane or dependency normally runs after changed data.
    // After two missed opportunities reserve the first read for the oldest one.
    func reserveDeferredTurn(_ ordered: [String], eligible: Set<String>, charge: Bool = true) -> String? {
        var schedule = loadSchedule()
        var waits = (schedule.deferredTurns ?? [:]).filter { eligible.contains($0.key) }
        // A long-silent device can have no recent scheduling hints. Admit
        // its oldest debt immediately, retaining rotation for missed turns.
        let dates = (try? pendingReadDates()) ?? [:]
        let overdue = Date().addingTimeInterval(-3 * 86_400)
        let reserved = ordered.filter {
            eligible.contains($0) && (waits[$0, default: 0] >= 2 || (dates[$0] ?? .distantFuture) <= overdue)
        }.min {
            let lhs = waits[$0, default: 0], rhs = waits[$1, default: 0]
            if lhs != rhs { return lhs > rhs }
            return (dates[$0] ?? .distantFuture) < (dates[$1] ?? .distantFuture)
        }
        guard charge else { return reserved }
        for type in eligible {
            waits[type] = min(99, max(0, waits[type, default: 0])) + 1
        }
        schedule.deferredTurns = waits
        saveSchedule(schedule)
        return reserved
    }

    func finishDeferredTurn(_ type: String) {
        var schedule = loadSchedule()
        guard schedule.deferredTurns?.removeValue(forKey: type) != nil else { return }
        saveSchedule(schedule)
    }

    // A raw attempt never spends a lane's place in the statistics queue.
    func noteDailyTurn(_ type: String, pending: Set<String>) {
        var schedule = loadSchedule()
        var missed = pending.subtracting([type])
        let prior = (schedule.missedDailyTurns ?? []).filter { missed.remove($0) != nil }
        schedule.missedDailyTurns = prior + missed.sorted()
        saveSchedule(schedule)
    }

    func prioritizeMissedDailyTurns(in ordered: inout [String], eligible: Set<String>) {
        guard eligible.count > 1, let missed = loadSchedule().missedDailyTurns else { return }
        // A failed raw read can leave the first turn unused. Keep every
        // eligible missed lane ahead of the previous statistics winner.
        var remaining = eligible
        let turns = missed.filter { remaining.remove($0) != nil } + ordered.filter { remaining.contains($0) }
        let slots = ordered.indices.filter { eligible.contains(ordered[$0]) }
        for (index, lane) in zip(slots, turns) { ordered[index] = lane }
    }

    func advanceAutomaticSyncContinuation(after typeCode: String, in typeCodes: [String]) throws {
        var schedule = loadSchedule()
        var order = schedule.ordered(Set(typeCodes).union(schedule.order))
        guard let index = order.firstIndex(of: typeCode) else { return }
        order.remove(at: index)
        schedule.order = order + [typeCode]
        saveSchedule(schedule)
    }

    func readyGenerations(_ pending: [String: Int], now: Date = Date()) -> [String: Int] {
        let schedule = loadSchedule()
        return pending.filter { type, _ in
            guard let until = schedule.retryAfter[type] else { return true }
            return until <= now || until.timeIntervalSince(now) > Schedule.cooldown
        }
    }

    func readDeadlines(_ pending: [String: Int], now: Date) -> [String: Date] {
        loadSchedule().retryAfter.filter { type, date in
            pending[type] != nil && date > now && date.timeIntervalSince(now) <= Schedule.cooldown
        }
    }

    // A full page has no retirement token. Keep a generation as its durable
    // successor, including when a manual or legacy page had none on admission.
    func ensureSleepRead(afterFullPage: Bool = false) throws {
        let sleep = HealthBridgeHealthType.sleepAnalysis.typeCode
        var state = try observerGenerationState()
        if state.pending[sleep] == nil {
            let floor = state.retired[sleep] ?? 0
            guard floor < Int.max else { throw BackgroundSyncSettingsStoreError.persistenceFailed }
            state.pending[sleep] = floor + 1
        } else if !afterFullPage { return }
        try saveObserverGenerationState(state.pending, retired: state.retired, fullSleepPage: afterFullPage)
        var hints = loadSchedule()
        hints.retryAfter[sleep] = nil
        hints.lastFailure[sleep] = nil
        hints.probes?[sleep] = nil
        saveSchedule(hints)
    }

    func hasSleepSuccessor() throws -> Bool {
        if let file = observerDirtinessStore as? FileBackgroundObserverDirtinessStore {
            return try file.loadSnapshot().sleepSuccessor == true
        }
        return userDefaults.bool(forKey: Key.sleepSuccessor)
    }

    func noteReadFailure(for types: [String], now: Date = Date()) {
        var schedule = loadSchedule()
        for type in types {
            // Allow one immediate retry on another wake, then at most one per five minutes.
            if let previous = schedule.lastFailure[type], previous <= now,
               now.timeIntervalSince(previous) < 3 * Schedule.cooldown {
                schedule.retryAfter[type] = now.addingTimeInterval(Schedule.cooldown)
            }
            schedule.lastFailure[type] = now
        }
        saveSchedule(schedule)
    }

    func clearReadFailures(for types: [String]) {
        var schedule = loadSchedule()
        guard types.contains(where: { schedule.lastFailure[$0] != nil }) else { return }
        for type in types {
            schedule.lastFailure[type] = nil
            schedule.retryAfter[type] = nil
        }
        saveSchedule(schedule)
    }

    func resumeDeferredReads() {
        var schedule = loadSchedule()
        schedule.retryAfter.removeAll()
        saveSchedule(schedule)
    }

    func noteSuccessfulCheck(for types: [String], now: Date = Date()) {
        var schedule = loadSchedule()
        for type in types {
            schedule.lastCheck[type] = now
        }
        saveSchedule(schedule)
    }

    // Reserve before reading. Interrupted probes stay in the ordinary pending
    // journal and cannot be admitted a second time by the sweep.
    func admitStaleTypes(
        for reason: AutomaticSyncReason, eligible: [String], pending: [String: Int], now: Date = Date()
    ) throws {
        guard reason != .manualSync else { return }
        var schedule = loadSchedule()
        if (schedule.firstWake ?? .distantFuture) > now {
            schedule.firstWake = now
            saveSchedule(schedule)
        }
        let candidates = staleCandidates(for: reason, eligible: eligible, pending: Set(pending.keys), now: now)
        let ordered = candidates.sorted { lhs, rhs in
            let left = schedule.lastCheck[lhs] ?? .distantPast
            let right = schedule.lastCheck[rhs] ?? .distantPast
            if left != right { return left < right }
            if let last = schedule.lastProbe, (lhs > last) != (rhs > last) { return lhs > last }
            return lhs < rhs
        }
        let probes = Array(ordered.prefix(AutomaticReadPlan.maximumProbes))
        guard let last = probes.last else { return }
        try markPending(probes, speculative: true, now: now)
        schedule = loadSchedule()
        schedule.order = schedule.ordered(Set(pending.keys)) + probes
        schedule.lastSweep = now
        schedule.lastProbe = last
        saveSchedule(schedule)
    }

    func staleCandidates(
        for reason: AutomaticSyncReason, eligible: [String], pending: Set<String>, now: Date
    ) -> [String] {
        let schedule = loadSchedule()
        if let last = schedule.lastSweep, last <= now, now.timeIntervalSince(last) < Schedule.cooldown { return [] }
        return GenericQuantityCoveragePolicy.canonicalTypeCodes(for: eligible).filter {
            guard !pending.contains($0) else { return false }
            guard let checked = schedule.lastCheck[$0] else {
                // A new installation can reconcile immediately on launch or refresh.
                // Avoid turning the first observer burst into an exhaustive sweep.
                return reason.observerTypeCodes.isEmpty || now.timeIntervalSince(schedule.firstWake ?? now) >= Schedule.staleInterval
            }
            return checked > now || now.timeIntervalSince(checked) >= Schedule.staleInterval
        }
    }

    func speculativeReads(_ pending: [String: Int]) throws -> [String: AutomaticReadPriority] {
        let file = observerDirtinessStore as? FileBackgroundObserverDirtinessStore
        let probes = try file.map { try $0.loadSnapshot().probes ?? [:] } ?? loadSchedule().probes ?? [:]
        return pending.filter { probes[$0.key] == $0.value }.mapValues { _ in .probe }
    }

    func pendingReadDates() throws -> [String: Date] {
        try (observerDirtinessStore as? FileBackgroundObserverDirtinessStore)?.loadSnapshot().pendingSince ?? [:]
    }

    func oldestPendingRead() throws -> Date? {
        try (observerDirtinessStore as? FileBackgroundObserverDirtinessStore)?
            .loadSnapshot().pendingSince?.values.min()
    }

    private func saveObserverGenerationState(
        _ pending: [String: Int], retired: [String: Int], probes: Set<String> = [], now: Date = Date(),
        fullSleepPage: Bool = false
    ) throws {
        if let file = observerDirtinessStore as? FileBackgroundObserverDirtinessStore {
            try file.saveGenerations(pending, retired: retired, probes: probes, now: now, fullSleepPage: fullSleepPage)
            userDefaults.removeObject(forKey: Key.retiredObserverGenerations)
        } else {
            if !retired.isEmpty {
                userDefaults.set(retired, forKey: Key.retiredObserverGenerations)
                guard userDefaults.synchronize() else { throw BackgroundSyncSettingsStoreError.persistenceFailed }
            }
            try observerDirtinessStore.saveGenerations(pending)
            if fullSleepPage {
                userDefaults.set(true, forKey: Key.sleepSuccessor)
                guard userDefaults.synchronize() else { throw BackgroundSyncSettingsStoreError.persistenceFailed }
            } else if pending[HealthBridgeHealthType.sleepAnalysis.typeCode] == nil {
                userDefaults.removeObject(forKey: Key.sleepSuccessor)
            }
        }
        guard !observerDirtinessUsesUserDefaults else { return }
        userDefaults.removeObject(forKey: Key.pendingObserverTypeCodeGenerations)
        _ = userDefaults.synchronize()
    }

    public func resetPendingObserverDirtiness() throws {
        try saveObserverGenerationState([:], retired: [:])
        userDefaults.removeObject(forKey: Key.retiredObserverGenerations)
        if let scheduleURL, FileManager.default.fileExists(atPath: scheduleURL.path) {
            try FileManager.default.removeItem(at: scheduleURL)
        }
        observerRecovery.revokeTickets()
        userDefaults.removeObject(forKey: Key.missedObserver)
        userDefaults.removeObject(forKey: Key.automaticSchedule)
        userDefaults.removeObject(forKey: Key.automaticSyncContinuationTypeCode)
        guard userDefaults.synchronize() else { throw BackgroundSyncSettingsStoreError.persistenceFailed }
    }

    public func setEnabled(_ enabled: Bool) {
        try? setEnabledDurably(enabled)
    }

    public func setEnabledDurably(_ enabled: Bool) throws {
        if !enabled {
            let markerPersisted: Bool
            do {
                try disableIntentStore.markDisableIntentPending()
                markerPersisted = true
            } catch {
                markerPersisted = false
            }
            userDefaults.set(false, forKey: Key.isEnabled)
            let preferencePersisted = userDefaults.synchronize()
            guard markerPersisted || preferencePersisted else {
                throw BackgroundSyncSettingsStoreError.persistenceFailed
            }
            return
        }

        userDefaults.set(true, forKey: Key.isEnabled)
        guard userDefaults.synchronize() else {
            userDefaults.set(false, forKey: Key.isEnabled)
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
        do {
            try disableIntentStore.clearDisableIntent()
        } catch {
            userDefaults.set(false, forKey: Key.isEnabled)
            _ = userDefaults.synchronize()
            throw BackgroundSyncSettingsStoreError.persistenceFailed
        }
    }

    public func recordRunLifecycle(
        startedAt: Date,
        finishedAt: Date?,
        outcome: BackgroundSyncRunOutcome,
        succeeded: Bool,
        summary: String
    ) throws {
        if outcome == .skipped {
            let finishedAt = finishedAt ?? startedAt
            userDefaults.set(
                dateFormatter.string(from: startedAt),
                forKey: Key.lastSkippedStartedAt
            )
            userDefaults.set(
                dateFormatter.string(from: finishedAt),
                forKey: Key.lastSkippedFinishedAt
            )
            userDefaults.set(summary, forKey: Key.lastSkippedSummary)
            guard userDefaults.synchronize() else {
                throw BackgroundSyncSettingsStoreError.persistenceFailed
            }
            return
        }
        // Defaults expose pending writes immediately. Keep success false until
        // the terminal fields have synchronized, and restore the accepted
        // marker if either write is rejected.
        let success = (outcome == .completed || outcome == .partial) && succeeded
        let previous = success ? lastRun : nil
        userDefaults.set(false, forKey: Key.lastSucceeded)
        userDefaults.set(dateFormatter.string(from: startedAt), forKey: Key.lastStartedAt)
        if let finishedAt {
            userDefaults.set(
                dateFormatter.string(from: finishedAt),
                forKey: Key.lastFinishedAt
            )
        } else {
            userDefaults.removeObject(forKey: Key.lastFinishedAt)
        }
        userDefaults.set(outcome.rawValue, forKey: Key.lastOutcome)
        userDefaults.set(summary, forKey: Key.lastSummary)
        if userDefaults.synchronize() {
            guard success else { return }
            userDefaults.set(true, forKey: Key.lastSucceeded)
            if userDefaults.synchronize() { return }
        }
        if success {
            userDefaults.set(false, forKey: Key.lastSucceeded)
            if let previous, previous.outcome == .accepted {
                userDefaults.set(previous.startedAt, forKey: Key.lastStartedAt)
                userDefaults.removeObject(forKey: Key.lastFinishedAt)
                userDefaults.set(previous.outcome.rawValue, forKey: Key.lastOutcome)
                userDefaults.set(previous.summary, forKey: Key.lastSummary)
            } else {
                userDefaults.set(BackgroundSyncRunOutcome.interrupted.rawValue, forKey: Key.lastOutcome)
                userDefaults.set("Background refresh could not persist its outcome.", forKey: Key.lastSummary)
            }
            _ = userDefaults.synchronize()
        }
        throw BackgroundSyncSettingsStoreError.persistenceFailed
    }

    public func recordRun(startedAt: Date, finishedAt: Date, succeeded: Bool, summary: String) {
        try? recordRunLifecycle(
            startedAt: startedAt,
            finishedAt: finishedAt,
            outcome: .completed,
            succeeded: succeeded,
            summary: summary
        )
    }

    public func recordRegistration(at attemptedAt: Date, succeeded: Bool, summary: String) {
        userDefaults.set(dateFormatter.string(from: attemptedAt), forKey: Key.lastRegistrationAttemptedAt)
        userDefaults.set(succeeded, forKey: Key.lastRegistrationSucceeded)
        userDefaults.set(summary, forKey: Key.lastRegistrationSummary)
    }

    func recordDirectProcessingSchedule(at attemptedAt: Date, submitted: Bool, summary: String) {
        userDefaults.set([
            "attemptedAt": dateFormatter.string(from: attemptedAt),
            "status": submitted ? "submitted" : "failed",
            "summary": summary
        ], forKey: Key.directSchedule)
    }

    public func recordTaskSchedule(at attemptedAt: Date, status: String, summary: String) {
        userDefaults.set(dateFormatter.string(from: attemptedAt), forKey: Key.lastTaskScheduleAttemptedAt)
        userDefaults.set(status, forKey: Key.lastTaskScheduleStatus)
        userDefaults.set(summary, forKey: Key.lastTaskScheduleSummary)
    }

    public func recordWakeEvent(at enteredAt: Date, source: String, summary: String) {
        wakeEventRecorder.record(at: enteredAt, source: source, summary: summary)
    }

    public func healthKitObserverEntryHandler() -> @Sendable (String, UUID) -> Void {
        let recorder = wakeEventRecorder
        return { typeCode, runID in
            recorder.record(
                at: Date(),
                source: "healthkit_observer",
                summary: "HealthKit observer closure entered; type=\(typeCode); run_id=\(runID.uuidString.lowercased())."
            )
        }
    }

    public func shouldRunForegroundCatchUp() -> Bool {
        return isEnabled && !pendingObserverTypeCodeGenerations.isEmpty
    }
}

public final class QuantityObservationStore {
    private enum Key {
        // Preserve the original key so existing installations keep their observed-type history.
        static let observedTypeCodes = "healthBridge.optionalQuantity.foregroundConfirmedTypeCodes"
    }

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var observedTypeCodes: [String] {
        GenericQuantityCoveragePolicy.canonicalTypeCodes(
            for: userDefaults.stringArray(forKey: Key.observedTypeCodes) ?? []
        )
    }

    public func markObserved(typeCodes: [String]) {
        let updated = Array(
            Set(observedTypeCodes).union(
                GenericQuantityCoveragePolicy.canonicalTypeCodes(for: typeCodes)
            )
        ).sorted()
        userDefaults.set(updated, forKey: Key.observedTypeCodes)
    }
}
