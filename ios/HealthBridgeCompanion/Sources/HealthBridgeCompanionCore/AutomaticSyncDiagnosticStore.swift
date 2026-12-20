import Foundation
#if os(Linux)
import Glibc
#endif

public final class AutomaticSyncDiagnosticStore {
    static let timingPreference = "healthBridge.localStageTiming"
    private let preferences: UserDefaults
    var timingEnabled: Bool {
        Self.stateLock.withLock { admittedGeneration != nil } && preferences.bool(forKey: Self.timingPreference)
    }
    private var sealedAt: [UUID: ContinuousClock.Instant] = [:]
    @MainActor private static var lastFinalization: (URL, ContinuousClock.Instant)?

    // Only the file lock spans I/O. Revocation takes the state lock alone,
    // even while an atomic replacement is in progress.
    private typealias Edit = @Sendable (inout Snapshot) -> Void
    private struct Batch {
        let id = UUID()
        let preferences: UserDefaults
        var edits: [Edit] = []
        var scheduled = false
    }

    private static let utility = DispatchQueue(label: "HealthBridge.diagnostics", qos: .utility)
    private static let fileLock = NSLock()
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var pending: [URL: Batch] = [:]
    // The file lock admits one commit at a time, including durable checkpoints.
    nonisolated(unsafe) private static var committing: (url: URL, timings: Bool, revoked: Bool)?

    private struct RecordingScope {
        var generation: UInt64 = 0
        var timingGeneration: UInt64 = 0
        var suspensions = 0
    }
    nonisolated(unsafe) private static var scopes: [URL: RecordingScope] = [:]
    @TaskLocal private static var run: (url: URL, generation: UInt64?)?

    // Caller holds stateLock. Independent callbacks share the file's suspension.
    // Child tasks also keep their original generation after recovery reopens.
    private var admittedGeneration: UInt64? {
        let scope = Self.scopes[fileURL] ?? RecordingScope()
        guard scope.suspensions == 0, Self.committing?.revoked != true else { return nil }
        if let run = Self.run, run.url == fileURL, run.generation != scope.generation { return nil }
        return scope.generation
    }

    @MainActor
    func trackedTask(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let token = Self.stateLock.withLock { (url: fileURL, generation: admittedGeneration) }
        return Task { await Self.$run.withValue(token) { await work() } }
    }

    @MainActor
    func suspendRecording() -> @MainActor () -> Void {
        Self.stateLock.withLock {
            Self.deferred[fileURL] = nil
            Self.scopes[fileURL, default: RecordingScope()].generation += 1
            Self.scopes[fileURL]?.suspensions += 1
        }
        return { [fileURL] in
            Self.stateLock.withLock { Self.scopes[fileURL]?.suspensions -= 1 }
        }
    }

    private typealias Change = @Sendable (AutomaticSyncDiagnosticStore, inout Snapshot, Bool) -> Bool
    private struct Request: @unchecked Sendable {
        let generation: UInt64
        let timingGeneration: UInt64
        let preferences: UserDefaults
        let edits: [Edit]
        let change: Change
    }

    // A contended checkpoint takes the timing edits preceding it. Later
    // checkpoints for the same file must queue behind it even if the lock
    // becomes free before the utility queue starts draining.
    private struct Deferred {
        let tail: UUID
        let snapshot: Snapshot
    }
    nonisolated(unsafe) private static var deferred: [URL: Deferred] = [:]
    nonisolated(unsafe) private static var publishing: Snapshot?

    private var provisionalSnapshot: Snapshot? {
        Self.deferred[fileURL]?.snapshot ?? (Self.committing?.url == fileURL ? Self.publishing : nil)
    }

    private func endCheckpoint(_ id: UUID? = nil) {
        Self.stateLock.withLock {
            if let id, Self.deferred[fileURL]?.tail == id { Self.deferred[fileURL] = nil }
            Self.publishing = nil
            Self.committing = nil
        }
        Self.fileLock.unlock()
    }

    // Called under stateLock. Synchronous callers never wait for file I/O
    // owned by the utility queue, including replacement and verification.
    private func beginCheckpoint(timings: Bool) -> Bool {
        guard Self.deferred[fileURL] == nil, Self.fileLock.try() else { return false }
        Self.committing = (fileURL, timings, false)
        return true
    }

    // Only the serial utility queue may wait for fileLock. Each request
    // replays against the last committed file, never the provisional snapshot.
    private func drainCheckpoint(_ request: Request, id: UUID) {
        Self.fileLock.lock()
        defer { endCheckpoint(id) }
        guard Self.stateLock.withLock({
            guard admittedGeneration == request.generation else { return false }
            Self.committing = (fileURL, true, false)
            return true
        }) else { return }
        _ = persist(request)
    }

    // Only immutable file configuration crosses queues. The shared manager is
    // thread-safe. Injected managers must also support concurrent access.
    private struct Location: @unchecked Sendable {
        let url: URL
        let limit: Int
        let manager: FileManager

        func open() -> AutomaticSyncDiagnosticStore {
            AutomaticSyncDiagnosticStore(fileURL: url, maximumRecordCount: limit, fileManager: manager)
        }
    }

    private var location: Location {
        Location(url: fileURL, limit: maximumRecordCount, manager: fileManager)
    }

    private func enqueue(_ edit: @escaping Edit) {
        let id = Self.stateLock.withLock { () -> UUID? in
            guard admittedGeneration != nil, (Self.pending[fileURL]?.edits.count ?? 0) < 512 else { return nil }
            Self.pending[fileURL, default: Batch(preferences: preferences)].edits.append(edit)
            guard Self.pending[fileURL]?.scheduled == false else { return nil }
            Self.pending[fileURL]?.scheduled = true
            return Self.pending[fileURL]?.id
        }
        guard let id else { return }
        Self.utility.async { [location] in location.open().flush(id) }
    }

    private func flush(_ id: UUID) {
        let batch = Self.stateLock.withLock { () -> Batch? in
            guard Self.pending[fileURL]?.id == id else { return nil }
            Self.pending[fileURL]?.scheduled = false
            return Self.pending[fileURL]
        }
        guard let batch else { return }
        do {
            var snapshot = Self.fileLock.withLock { readSnapshot() }
            for edit in batch.edits { edit(&snapshot) }
            let temporary = try prepare(snapshot)
            defer { try? fileManager.removeItem(at: temporary) }
            try Self.fileLock.withLock {
                // A checkpoint can consume this batch while the utility queue
                // encodes it. A new edit schedules a combined batch instead.
                guard Self.stateLock.withLock({
                    guard Self.pending[fileURL]?.id == id, Self.pending[fileURL]?.scheduled == false else { return false }
                    Self.pending[fileURL] = nil
                    Self.committing = (fileURL, true, false)
                    Self.publishing = snapshot
                    return true
                }) else { return }
                defer { Self.stateLock.withLock { Self.publishing = nil; Self.committing = nil } }
                _ = try commit(temporary, consent: batch.preferences)
            }
        } catch {
            Self.stateLock.withLock {
                if Self.pending[fileURL]?.id == id, Self.pending[fileURL]?.scheduled == false {
                    Self.pending[fileURL] = nil
                }
            }
        }
    }

    @MainActor
    func invalidateTimings(reset: Bool = true) {
        Self.stateLock.withLock {
            Self.pending[fileURL] = nil
            Self.scopes[fileURL, default: RecordingScope()].timingGeneration += 1
            if Self.committing?.url == fileURL {
                Self.committing?.timings = false
                if reset { Self.committing?.revoked = true }
            }
        }
        sealedAt.removeAll()
        if Self.lastFinalization?.0 == fileURL { Self.lastFinalization = nil }
    }

    @MainActor
    func loadPresentation(timings: Bool) async -> (lanes: String?, timing: String) {
        await withCheckedContinuation { continuation in
            Self.utility.async { [location] in
                let records = Self.fileLock.withLock { location.open().readSnapshot().records }
                continuation.resume(returning: (
                    records.last?.latestLaneSummary, timings ? Self.timingSummary(records) : ""
                ))
            }
        }
    }

    func noteSealed(_ ids: [UUID]) {
        guard timingEnabled else { return }
        for id in ids.prefix(AutomaticSyncLaneEvidence.maximumPendingItems) {
            if sealedAt.count >= AutomaticSyncLaneEvidence.maximumPendingItems { sealedAt.removeAll() }
            sealedAt[id] = .now
        }
    }

    // Join only against temporary references already held by the causal chain.
    // Neither request fields nor a second mapping are stored on disk.
    @discardableResult
    func updateStage(_ itemID: String, _ update: (inout AutomaticSyncStageTiming) -> Void) -> Bool {
        guard timingEnabled, let id = UUID(uuidString: String(itemID.suffix(36))) else { return false }
        // Measure at the call site so queue latency never enters the interval.
        var delta = AutomaticSyncStageTiming(stage: .owned)
        update(&delta)
        enqueue { [delta] snapshot in Self.apply(delta, to: id, in: &snapshot) }
        return true
    }

    private static func apply(_ delta: AutomaticSyncStageTiming, to id: UUID, in snapshot: inout Snapshot) {
        for index in snapshot.records.indices.reversed() {
            guard var chain = snapshot.records[index].causalChain else { continue }
            var matched = false
            for lane in chain.lanes.indices where chain.lanes[lane].pendingItems.contains(id) {
                guard var timing = chain.lanes[lane].timing else { continue }
                timing.stage = delta.stage
                switch delta.stage {
                case .resumed:
                    timing.sealToResumeMS = delta.sealToResumeMS
                    timing.finalizeToResumeMS = delta.finalizeToResumeMS
                case .callback:
                    timing.resumeToNetworkMS = delta.resumeToNetworkMS
                    timing.networkToResponseMS = delta.networkToResponseMS
                    timing.responseToCallbackMS = delta.responseToCallbackMS
                    timing.resumeToCallbackMS = delta.resumeToCallbackMS
                    timing.response = delta.response
                case .accepted: timing.callbackToAcceptanceMS = delta.callbackToAcceptanceMS
                case .finalized: timing.callbackToFinalizeMS = delta.callbackToFinalizeMS
                default: break
                }
                chain.lanes[lane].timing = timing
                matched = true
            }
            guard matched else { continue }
            snapshot.records[index].causalChain = chain
            return
        }
    }

    @MainActor
    func noteResume(_ itemID: String, file: URL) {
        guard timingEnabled, let id = UUID(uuidString: String(itemID.suffix(36))) else { return }
        let instant = ContinuousClock.now
        let elapsed = AutomaticSyncStageTiming.elapsed(since: sealedAt[id], until: instant)
        let creation = elapsed == nil ? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) : nil
        let previous = Self.lastFinalization
        updateStage(itemID) {
            $0.stage = .resumed
            $0.sealToResumeMS = elapsed ?? creation.flatMap { AutomaticSyncStageTiming.milliseconds(-$0.timeIntervalSinceNow) }
            if previous?.0 == fileURL {
                $0.finalizeToResumeMS = AutomaticSyncStageTiming.elapsed(since: previous?.1, until: instant)
            }
        }
    }

    @MainActor
    func noteFinalized(_ itemID: String, callback: ContinuousClock.Instant?) {
        let now = ContinuousClock.now
        if updateStage(itemID, {
            $0.stage = .finalized
            $0.callbackToFinalizeMS = AutomaticSyncStageTiming.elapsed(since: callback, until: now)
        }) {
            Self.lastFinalization = (fileURL, now)
        }
        if let id = UUID(uuidString: String(itemID.suffix(36))) { sealedAt[id] = nil }
    }

    private static func timingSummary(_ records: [AutomaticSyncDiagnosticRecord]) -> String {
        guard let record = records.last(where: { $0.causalChain?.opportunity != nil }),
              let chain = record.causalChain, let counts = chain.opportunity else {
            return "No local stage timings recorded."
        }
        let queue = "\(counts.queued) queued, \(counts.inFlight) in flight. Oldest read \(counts.oldestRead.rawValue), oldest file \(counts.oldestSealed.rawValue)."
        let reasons = "\(counts.eligible) eligible, \(counts.waitingForCoverage) waiting for coverage, \(counts.dependency) waiting for delivery, \(counts.locked) locked, \(counts.backpressure) held by queue depth, \(counts.probeLimit) over probe limit."
        let access = counts.protectedDataAvailable ? "available" : "locked"
        let budget = counts.budgetSeconds.map { "\($0) s" } ?? "unavailable"
        var lines = ["App \(counts.app.rawValue), protected data \(access), background time \(budget).", queue, reasons]
        if let timing = chain.lanes.compactMap(\.timing).last(where: { $0.stage != .waitingForCoverage }) {
            func duration(_ value: UInt32?) -> String { value.map { "\($0) ms" } ?? "unavailable" }
            lines.append("Last measured lane (\(timing.stage.rawValue))")
            lines.append("Query to seal \(duration(timing.queryToSealMS)), seal to resume \(duration(timing.sealToResumeMS)).")
            lines.append("Resume to network \(duration(timing.resumeToNetworkMS)), network to response \(duration(timing.networkToResponseMS)).")
            lines.append("Response to callback \(duration(timing.responseToCallbackMS)), callback to finish \(duration(timing.callbackToFinalizeMS)).")
        }
        return lines.joined(separator: "\n")
    }

    enum Stage: String, Codable {
        case observer, admitted, admissionFailed, assertion, completion, selected
        case locked, dependency, waiting, pressure, budget, queryEmpty, queryRecords, queryFailed
        case seal, handoff, expiry, ack, pending, submission, grant
    }

    struct Measurement: Codable, Equatable {
        var count: Int
        var latest: Date
        var pendingAge: AutomaticSyncPendingAgeBucket?
    }

    private static let allowedTypes = Set(HealthBridgeBackgroundSync.allKnownBackgroundDeliveryHealthTypes.map(\.typeCode))

    func measurement(_ stage: Stage, type: String) -> Measurement? {
        recoveringSnapshot().stages?[type]?[stage]
    }

    func measure(_ stage: Stage, types: Set<String>, now: Date, ages: [String: AutomaticSyncPendingAgeBucket] = [:]) {
        guard timingEnabled, !types.isEmpty else { return }
        enqueue { $0.measure(stage, types: types, now: now, ages: ages) }
    }

    public enum Event: String, Codable, Sendable {
        case trigger, lockedRead, read, enqueue, expiration, acknowledgment
    }

    public struct Counter: Codable, Equatable, Sendable {
        public let count: Int
        public let latestQuarterHour: Int
    }

    private struct Snapshot: Codable {
        var events: [Event: Counter]?
        var stages: [String: [Stage: Measurement]]?

        mutating func measure(_ stage: Stage, types: Set<String>, now: Date, ages: [String: AutomaticSyncPendingAgeBucket] = [:]) {
            for type in types.intersection(AutomaticSyncDiagnosticStore.allowedTypes) {
                if stages == nil { stages = [:] }
                let count = stages?[type]?[stage]?.count ?? 0
                stages?[type, default: [:]][stage] = Measurement(
                    count: min(Int.max - 1, max(0, count)) + 1, latest: now,
                    pendingAge: ages[type]
                )
            }
        }

        mutating func increment(_ event: Event, now: Date) {
            guard let bucket = AutomaticSyncLaneEvidence.timeBucket(now) else { return }
            let previous = events?[event]?.count ?? 0
            if events == nil { events = [:] }
            events?[event] = Counter(
                count: previous == Int.max ? Int.max : max(0, previous) + 1,
                latestQuarterHour: bucket
            )
        }

        let version: Int
        var records: [AutomaticSyncDiagnosticRecord]
        var pendingSinceBucketByLane: [String: Int]

        static let empty = Snapshot(
            version: 1,
            records: [],
            pendingSinceBucketByLane: [:]
        )
    }

    private enum StoreError: Error {
        case privacyMetadataVerificationFailed
    }

    // Build 61 allowed 32 records and 512 KiB. Accept those files for migration only.
    private static let legacyReadLimit = 512 * 1024
    public static let maximumStorageBytes = 20 * 1024
    public static let maximumRecordCount = 4
    private static let pendingLaneKeys: Set<String> = [
        AutomaticSyncDiagnosticLane.steps.rawValue,
        AutomaticSyncDiagnosticLane.dailyActivity.rawValue,
        AutomaticSyncDiagnosticLane.workouts.rawValue,
        AutomaticSyncDiagnosticLane.sleep.rawValue,
        AutomaticSyncDiagnosticLane.quantity.rawValue,
    ]

    public let fileURL: URL
    private let maximumRecordCount: Int
    private let fileManager: FileManager

    public convenience init(fileManager: FileManager = .default) {
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        self.init(
            fileURL: applicationSupport
                .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
                .appendingPathComponent("automatic-sync-diagnostics.json"),
            fileManager: fileManager
        )
    }

    public init(
        fileURL: URL,
        maximumRecordCount: Int = AutomaticSyncDiagnosticStore.maximumRecordCount,
        fileManager: FileManager = .default,
        preferences: UserDefaults = .standard
    ) {
        self.preferences = preferences
        self.fileURL = fileURL
        self.maximumRecordCount = min(Self.maximumRecordCount, max(1, maximumRecordCount))
        self.fileManager = fileManager
    }

    public func counter(for event: Event) -> Counter? {
        recoveringSnapshot().events?[event]
    }

    public func noteEvent(_ event: Event, now: Date = Date()) {
        checkpoint { _, snapshot, _ in
            snapshot.increment(event, now: now)
            return true
        }
    }

    @discardableResult
    public func noteDelivery(itemID: UUID, outcome: AutomaticSyncDeliveryOutcome, now: Date = Date()) -> Bool {
        checkpoint { _, snapshot, timings in
            var matched = false
            var lanes = Set<String>()
            for index in snapshot.records.indices {
                if timings && outcome == .accepted {
                    for lane in snapshot.records[index].causalChain?.lanes ?? [] where lane.pendingItems.contains(itemID) {
                        if let type = lane.typeCode { lanes.insert(type) }
                    }
                }
                if snapshot.records[index].causalChain?.noteDelivery(itemID: itemID, outcome: outcome, now: now) == true {
                    matched = true
                }
            }
            guard matched else { return false }
            if outcome == .accepted {
                snapshot.increment(.acknowledgment, now: now)
                snapshot.measure(.ack, types: lanes, now: now)
            }
            return true
        }
    }

    public var history: [AutomaticSyncDiagnosticRecord] {
        recoveringSnapshot().records
    }

    public var latestRecord: AutomaticSyncDiagnosticRecord? {
        history.last
    }

    private func filtered(_ record: AutomaticSyncDiagnosticRecord, timings: Bool) -> AutomaticSyncDiagnosticRecord {
        // A draft may have begun before opt-out.
        guard !timings, var chain = record.causalChain, chain.opportunity != nil else { return record }
        var result = record
        chain.opportunity = nil
        for index in chain.lanes.indices { chain.lanes[index].timing = nil }
        result.causalChain = chain
        return result
    }

    @discardableResult
    public func record(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        checkpoint { store, snapshot, timings in
            let record = store.filtered(record, timings: timings)
            snapshot.records = store.boundedRecords(snapshot.records + [record])
            return true
        }
    }

    @discardableResult
    public func recordAccepted(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        checkpoint { store, snapshot, timings in
            let record = store.filtered(record, timings: timings)
            snapshot.records = snapshot.records.map {
                $0.runOutcome == .accepted
                    ? $0.replacingRunOutcome(.interrupted)
                    : $0
            }
            // Observer-error retention may already have checkpointed this local run.
            snapshot.records.removeAll { $0.runID == record.runID }
            snapshot.records = store.boundedRecords(snapshot.records + [record])
            return true
        }
    }

    @discardableResult
    public func recordFinal(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        checkpoint { store, snapshot, timings in
            let record = store.filtered(record, timings: timings)
            if let index = snapshot.records.indices.reversed().first(where: {
                snapshot.records[$0].runID == record.runID
            }) {
                var merged = record
                if var previous = snapshot.records[index].causalChain, let current = record.causalChain {
                    // Compaction may move a measured tail into the retained prefix.
                    // Consume each matching observation once, even on reentry.
                    if previous.truncated {
                        var retained = previous.lanes
                        previous.lanes = current.lanes.map { lane in
                            guard let match = retained.firstIndex(where: {
                                $0.lane == lane.lane && $0.typeCode == lane.typeCode && $0.queryTimeBucket == lane.queryTimeBucket
                            }) else { return lane }
                            return retained.remove(at: match)
                        }
                    }
                    merged.causalChain?.mergeDelivery(from: previous)
                }
                snapshot.records[index] = merged
            } else {
                snapshot.records = store.boundedRecords(snapshot.records + [record])
            }
            return true
        }
    }

    @discardableResult
    public func noteObserverCompletionLatency(
        _ latency: TimeInterval,
        runID: UUID
    ) -> Bool {
        checkpoint { _, snapshot, _ in
            guard let index = snapshot.records.indices.reversed().first(where: {
                snapshot.records[$0].runID == runID
                    && snapshot.records[$0].wakeSource == .healthKitObserver
                    && snapshot.records[$0].observerCompletionLatencyBucket == .pending
            }) else {
                return false
            }
            snapshot.records[index] = snapshot.records[index]
                .replacingObserverCompletionLatency(.bucket(for: latency))
            return true
        }
    }

    public func pendingSnapshot(
        pendingTypeCodes: [String],
        now: Date = Date(),
        recovery: BackgroundObserverPendingDiagnostic? = nil
    ) -> AutomaticSyncPendingSnapshot {
        let canonicalTypeCodes = Set(
            GenericQuantityCoveragePolicy.canonicalTypeCodes(for: pendingTypeCodes)
        )
        var currentKeys: [String: AutomaticSyncDiagnosticLane] = [:]
        for typeCode in canonicalTypeCodes {
            let lane = AutomaticSyncDiagnosticLane(typeCode: typeCode)
            currentKeys[lane.rawValue] = lane
        }

        for coarse in recovery?.lanes ?? [] {
            let lane = AutomaticSyncDiagnosticLane(rawValue: coarse.rawValue)!
            currentKeys[lane.rawValue] = lane
        }

        let currentTimeBucket = Int(now.timeIntervalSince1970 / 900)
        var newlyObservedKeys = Set<String>()
        var pending: [String: Int] = [:]
        let keys = Set(currentKeys.keys)
        checkpoint(observe: { before, after in
            pending = after.pendingSinceBucketByLane
            newlyObservedKeys = keys.subtracting(before.pendingSinceBucketByLane.keys)
        }) { _, snapshot, _ in
            snapshot.pendingSinceBucketByLane = snapshot.pendingSinceBucketByLane.filter { keys.contains($0.key) }
            for key in keys where snapshot.pendingSinceBucketByLane[key] == nil {
                snapshot.pendingSinceBucketByLane[key] = currentTimeBucket
            }
            return true
        }

        guard let oldest = pending.min(by: {
            if $0.value == $1.value { return $0.key < $1.key }
            return $0.value < $1.value
        }),
        let oldestLane = currentKeys[oldest.key] else {
            return AutomaticSyncPendingSnapshot(
                pendingLaneCount: recovery?.durableState == .unavailable ? 1 : 0,
                oldestPendingLane: nil,
                oldestPendingLaneAgeBucket: recovery?.durableState == .unavailable ? .unknown : .none,
                recovery: recovery
            )
        }
        return AutomaticSyncPendingSnapshot(
            pendingLaneCount: currentKeys.count,
            oldestPendingLane: oldestLane,
            oldestPendingLaneAgeBucket: newlyObservedKeys.contains(oldest.key)
                ? .unknown
                : .bucket(
                    for: TimeInterval(max(0, currentTimeBucket - oldest.value)) * 900
                ),
            recovery: recovery
        )
    }

    private func boundedRecords(
        _ records: [AutomaticSyncDiagnosticRecord]
    ) -> [AutomaticSyncDiagnosticRecord] {
        guard records.count > maximumRecordCount else { return records }
        var bounded = Array(records.suffix(maximumRecordCount))
        guard let accepted = records.last(where: { $0.runOutcome == .accepted }),
              !bounded.contains(where: { $0.runID == accepted.runID }) else {
            return bounded
        }
        bounded.removeFirst()
        bounded.insert(accepted, at: 0)
        return bounded
    }


    private func recoveringSnapshot() -> Snapshot {
        Self.stateLock.lock()
        guard admittedGeneration != nil else {
            Self.stateLock.unlock()
            return .empty
        }
        guard beginCheckpoint(timings: false) else {
            let base = provisionalSnapshot
            let batch = Self.pending[fileURL]
            Self.stateLock.unlock()
            var snapshot = base ?? readSnapshot()
            if let batch, batch.preferences.bool(forKey: Self.timingPreference) {
                for edit in batch.edits { edit(&snapshot) }
            }
            return snapshot
        }
        Self.stateLock.unlock()
        defer { endCheckpoint() }
        var snapshot = readSnapshot()
        let previousCount = snapshot.pendingSinceBucketByLane.count
        snapshot.pendingSinceBucketByLane = snapshot.pendingSinceBucketByLane.filter {
            Self.pendingLaneKeys.contains($0.key)
        }
        if snapshot.pendingSinceBucketByLane.count != previousCount {
            if let temporary = try? prepare(snapshot) {
                defer { try? fileManager.removeItem(at: temporary) }
                _ = try? commit(temporary, consent: nil)
            }
        }
        if let batch = Self.stateLock.withLock({ Self.pending[fileURL] }),
           batch.preferences.bool(forKey: Self.timingPreference) {
            for edit in batch.edits { edit(&snapshot) }
        }
        return snapshot
    }

    private func readSnapshot() -> Snapshot {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .empty }
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.legacyReadLimit + 1) ?? Data()
            guard data.count <= Self.legacyReadLimit else { return .empty }
            var snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            snapshot.stages = snapshot.stages?.filter { Self.allowedTypes.contains($0.key) }
            guard snapshot.version == 1, snapshot.records.count <= 32 else { return .empty }
            snapshot.records = boundedRecords(snapshot.records)
            return snapshot
        } catch {
            return .empty
        }
    }

    @discardableResult
    private func checkpoint(
        observe: (Snapshot, Snapshot) -> Void = { _, _ in },
        _ change: @escaping Change
    ) -> Bool {
        let timings = timingEnabled
        Self.stateLock.lock()
        guard let generation = admittedGeneration else {
            Self.stateLock.unlock()
            return false
        }
        var immediate = beginCheckpoint(timings: true)
        var before = provisionalSnapshot
        if !immediate, before == nil {
            // Contention during a read (or on another file) has no published
            // image yet. Seed from disk outside stateLock, then recheck both
            // admission and ordering before taking ownership of any edits.
            Self.stateLock.unlock()
            let disk = readSnapshot()
            Self.stateLock.lock()
            guard admittedGeneration == generation else {
                Self.stateLock.unlock()
                return false
            }
            immediate = beginCheckpoint(timings: true)
            before = provisionalSnapshot ?? disk
        }
        let batch = Self.pending.removeValue(forKey: fileURL)
        let request = Request(
            generation: generation, timingGeneration: Self.scopes[fileURL]?.timingGeneration ?? 0,
            preferences: batch?.preferences ?? preferences, edits: batch?.edits ?? [], change: change
        )
        if immediate {
            Self.stateLock.unlock()
            defer { endCheckpoint() }
            return persist(request, observe: observe)
        }

        // Keep a single read-through snapshot per file for synchronous callers.
        // Changes are pure value edits. No file or preferences I/O under stateLock.
        let original = before ?? .empty
        var snapshot = original
        let changed = apply(request, to: &snapshot, timings: timings)
        let id = UUID()
        Self.deferred[fileURL] = Deferred(tail: id, snapshot: snapshot)
        Self.utility.async { [location] in location.open().drainCheckpoint(request, id: id) }
        Self.stateLock.unlock()
        observe(original, snapshot)
        return changed
    }

    private func permitsTiming(_ request: Request) -> Bool {
        let current = Self.stateLock.withLock { Self.scopes[fileURL]?.timingGeneration ?? 0 }
        return current == request.timingGeneration && request.preferences.bool(forKey: Self.timingPreference)
    }

    private func apply(_ request: Request, to snapshot: inout Snapshot, timings: Bool) -> Bool {
        if timings {
            for edit in request.edits { edit(&snapshot) }
        }
        return request.change(self, &snapshot, timings)
    }

    // Rebuild only the durable checkpoint if consent changes during encoding
    // or publication. A reset revokes the whole transaction.
    private func persist(_ request: Request, observe: (Snapshot, Snapshot) -> Void = { _, _ in }) -> Bool {
        let original = readSnapshot()
        var consent = permitsTiming(request) ? request.preferences : nil
        do {
            while Self.stateLock.withLock({ Self.committing?.revoked == false }) {
                var snapshot = original
                if !canCommit(consent) { consent = nil }
                let changed = apply(request, to: &snapshot, timings: consent != nil)
                observe(original, snapshot)
                guard changed || (!request.edits.isEmpty && consent != nil) else { return false }
                Self.stateLock.withLock { Self.publishing = snapshot }
                let temporary = try prepare(snapshot)
                defer { try? fileManager.removeItem(at: temporary) }
                if try commit(temporary, consent: consent) { return changed }
                guard consent != nil else { return false }
                consent = nil
            }
        } catch {
            return false
        }
        return false
    }

    private func canCommit(_ consent: UserDefaults?) -> Bool {
        guard consent?.bool(forKey: Self.timingPreference) != false else { return false }
        return Self.stateLock.withLock {
            guard let active = Self.committing, active.url == fileURL, !active.revoked else { return false }
            return consent == nil || active.timings
        }
    }

    private func compactData(_ snapshot: Snapshot) throws -> Data {
        var snapshot = snapshot
        snapshot.pendingSinceBucketByLane = snapshot.pendingSinceBucketByLane.filter {
            Self.pendingLaneKeys.contains($0.key)
        }
        // Retain recent measurements across the catalog, even when a single
        // stage covered every available type in a large catch-up.
        if let stages = snapshot.stages, stages.values.reduce(0, { $0 + $1.count }) > 48 {
            let recent = stages.flatMap { type, values in
                values.map { (type, $0.key, $0.value) }
            }.sorted { $0.2.latest > $1.2.latest }
            snapshot.stages = [:]
            for (type, stage, value) in recent.prefix(48) {
                snapshot.stages?[type, default: [:]][stage] = value
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Keep the newest measured lane visible, mark any lost evidence and
        // fall back to run envelopes for unusually large FIFO reference sets.
        for limit in [10, 4, 1, 0] {
            for index in snapshot.records.indices {
                guard var chain = snapshot.records[index].causalChain, chain.lanes.count > limit else { continue }
                let measured = chain.lanes.lastIndex { $0.timing != nil && $0.timing?.stage != .waitingForCoverage }
                var lanes = Array(chain.lanes.prefix(limit))
                if limit > 0, let measured, measured >= limit { lanes[limit - 1] = chain.lanes[measured] }
                chain.lanes = lanes
                chain.truncated = true
                snapshot.records[index].causalChain = chain
            }
            let data = try encoder.encode(snapshot)
            if data.count <= Self.maximumStorageBytes { return data }
        }
        throw StoreError.privacyMetadataVerificationFailed
    }

    private func prepare(_ snapshot: Snapshot) throws -> URL {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try applyDirectoryPrivacyMetadata(at: directory)

        let temporaryURL = directory.appendingPathComponent(
            "diagnostic-write-\(UUID().uuidString.lowercased()).tmp"
        )
        do {
            let data = try compactData(snapshot)
            try data.write(to: temporaryURL, options: .atomic)
            try applyFilePrivacyMetadata(at: temporaryURL)
            try verifyFilePrivacyMetadata(at: temporaryURL)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }

        return temporaryURL
    }

    // Always under fileLock, never under stateLock. If revocation races the
    // syscall itself, restore the previous protected file before allowing
    // any reader or subsequent writer to observe the revoked contents.
    private func commit(_ temporary: URL, consent: UserDefaults?) throws -> Bool {
        let exists = fileManager.fileExists(atPath: fileURL.path)
        let backup = temporary.appendingPathExtension("previous")
        defer { try? fileManager.removeItem(at: backup) }
        guard canCommit(consent) else { return false }
        if exists {
            #if os(Linux)
            try fileManager.linkItem(at: fileURL, to: backup)
            guard Glibc.rename(temporary.path, fileURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            #else
            _ = try fileManager.replaceItemAt(
                fileURL, withItemAt: temporary, backupItemName: backup.lastPathComponent,
                options: [.usingNewMetadataOnly, .withoutDeletingBackupItem]
            )
            #endif
        } else {
            try fileManager.moveItem(at: temporary, to: fileURL)
        }
        if (try? verifyFilePrivacyMetadata(at: fileURL)) != nil, canCommit(consent) { return true }
        if !exists || rename(backup.path, fileURL.path) != 0 { try? fileManager.removeItem(at: fileURL) }
        return false
    }

    private func applyDirectoryPrivacyMetadata(at directory: URL) throws {
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        try excludeFromBackup(directory)
        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        #endif
    }

    private func applyFilePrivacyMetadata(at url: URL) throws {
        try fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        try excludeFromBackup(url)
        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func excludeFromBackup(_ url: URL) throws {
        #if !os(Linux)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        #endif
    }

    private func verifyFilePrivacyMetadata(at url: URL) throws {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o777 == 0o600 else {
            throw StoreError.privacyMetadataVerificationFailed
        }
        #if !os(Linux)
        // Backup exclusion is an Apple filesystem capability; Linux enforces POSIX privacy.
        let resourceValues = try url.resourceValues(
            forKeys: [.isExcludedFromBackupKey]
        )
        guard resourceValues.isExcludedFromBackup == true else {
            throw StoreError.privacyMetadataVerificationFailed
        }
        #endif
        #if os(iOS) && !targetEnvironment(simulator)
        // CoreSimulator accepts the protection attribute write but does not
        // expose the key through attributesOfItem. Physical iOS must still
        // prove the exact protected-data class before persistence can pass.
        guard let protection = attributes[.protectionKey] as? FileProtectionType,
              protection == .completeUntilFirstUserAuthentication else {
            throw StoreError.privacyMetadataVerificationFailed
        }
        #endif
    }
}
