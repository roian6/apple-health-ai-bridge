import Foundation
#if os(Linux)
import Glibc
#endif

public final class AutomaticSyncDiagnosticStore {
    static let timingPreference = "healthBridge.localStageTiming"
    private let preferences: UserDefaults
    var timingEnabled: Bool { preferences.bool(forKey: Self.timingPreference) }
    private var sealedAt: [UUID: ContinuousClock.Instant] = [:]
    @MainActor private static var lastFinalization: (URL, ContinuousClock.Instant)?

    // A durable checkpoint can absorb pending timing edits without waiting for
    // the utility queue. Only the final rename competes with invalidation.
    private typealias Edit = @Sendable (inout Snapshot) -> Void
    private struct Batch {
        let id = UUID()
        var edits: [Edit] = []
        var scheduled = false
    }

    private static let utility = DispatchQueue(label: "HealthBridge.diagnostics", qos: .utility)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [URL: Batch] = [:]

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
        let id = Self.lock.withLock { () -> UUID? in
            guard (Self.pending[fileURL]?.edits.count ?? 0) < 512 else { return nil }
            Self.pending[fileURL, default: Batch()].edits.append(edit)
            guard Self.pending[fileURL]?.scheduled == false else { return nil }
            Self.pending[fileURL]?.scheduled = true
            return Self.pending[fileURL]?.id
        }
        guard let id else { return }
        Self.utility.async { [location] in location.open().flush(id) }
    }

    private func flush(_ id: UUID) {
        let edits = Self.lock.withLock { () -> [Edit] in
            guard Self.pending[fileURL]?.id == id else { return [] }
            Self.pending[fileURL]?.scheduled = false
            return Self.pending[fileURL]?.edits ?? []
        }
        guard !edits.isEmpty else { return }
        var snapshot = readSnapshot()
        for edit in edits { edit(&snapshot) }
        // A later enqueue schedules a combined batch. A checkpoint, reset or
        // disconnect revokes this batch even if protection or encoding stalled.
        do {
            try persist(snapshot, batch: id)
        } catch {
            Self.lock.withLock {
                if Self.pending[fileURL]?.id == id, Self.pending[fileURL]?.scheduled == false {
                    Self.pending[fileURL] = nil
                }
            }
        }
    }

    @MainActor
    func invalidateTimings() {
        Self.lock.withLock { Self.pending[fileURL] = nil }
        sealedAt.removeAll()
        if Self.lastFinalization?.0 == fileURL { Self.lastFinalization = nil }
    }

    @MainActor
    func loadPresentation(timings: Bool) async -> (lanes: String?, timing: String) {
        await withCheckedContinuation { continuation in
            Self.utility.async { [location] in
                let records = location.open().readSnapshot().records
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
        Self.lock.withLock { recoveringSnapshot().stages?[type]?[stage] }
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
        Self.lock.withLock { recoveringSnapshot().events?[event] }
    }

    public func noteEvent(_ event: Event, now: Date = Date()) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        snapshot.increment(event, now: now)
        _ = persistFailOpen(snapshot)
    }

    @discardableResult
    public func noteDelivery(itemID: UUID, outcome: AutomaticSyncDeliveryOutcome, now: Date = Date()) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        var matched = false
        var lanes = Set<String>()
        for index in snapshot.records.indices {
            if timingEnabled && outcome == .accepted {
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
        return persistFailOpen(snapshot)
    }

    public var history: [AutomaticSyncDiagnosticRecord] {
        Self.lock.withLock { recoveringSnapshot().records }
    }

    public var latestRecord: AutomaticSyncDiagnosticRecord? {
        history.last
    }

    @discardableResult
    public func record(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        snapshot.records = boundedRecords(snapshot.records + [record])
        return persistFailOpen(snapshot)
    }

    @discardableResult
    public func recordAccepted(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        snapshot.records = snapshot.records.map {
            $0.runOutcome == .accepted
                ? $0.replacingRunOutcome(.interrupted)
                : $0
        }
        // Observer-error retention may already have checkpointed this local run.
        snapshot.records.removeAll { $0.runID == record.runID }
        snapshot.records = boundedRecords(snapshot.records + [record])
        return persistFailOpen(snapshot)
    }

    @discardableResult
    public func recordFinal(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        if let index = snapshot.records.indices.reversed().first(where: {
            snapshot.records[$0].runID == record.runID
        }) {
            var merged = record
            if let previous = snapshot.records[index].causalChain {
                merged.causalChain?.mergeDelivery(from: previous)
            }
            snapshot.records[index] = merged
        } else {
            snapshot.records = boundedRecords(snapshot.records + [record])
        }
        return persistFailOpen(snapshot)
    }

    @discardableResult
    public func noteObserverCompletionLatency(
        _ latency: TimeInterval,
        runID: UUID
    ) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        guard let index = snapshot.records.indices.reversed().first(where: {
            snapshot.records[$0].runID == runID
                && snapshot.records[$0].wakeSource == .healthKitObserver
                && snapshot.records[$0].observerCompletionLatencyBucket == .pending
        }) else {
            return false
        }
        snapshot.records[index] = snapshot.records[index]
            .replacingObserverCompletionLatency(.bucket(for: latency))
        return persistFailOpen(snapshot)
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
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var snapshot = recoveringSnapshot()
        snapshot.pendingSinceBucketByLane = snapshot.pendingSinceBucketByLane.filter {
            currentKeys[$0.key] != nil
        }
        var newlyObservedKeys = Set<String>()
        for key in currentKeys.keys
            where snapshot.pendingSinceBucketByLane[key] == nil {
            snapshot.pendingSinceBucketByLane[key] = currentTimeBucket
            newlyObservedKeys.insert(key)
        }
        _ = persistFailOpen(snapshot)

        guard let oldest = snapshot.pendingSinceBucketByLane.min(by: {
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


    // Called with lock held. Keep edits visible across store instances, including
    // the final checkpoint that removes a delivery's temporary item reference.
    private func recoveringSnapshot() -> Snapshot {
        var snapshot = readSnapshot()
        let previousCount = snapshot.pendingSinceBucketByLane.count
        snapshot.pendingSinceBucketByLane = snapshot.pendingSinceBucketByLane.filter {
            Self.pendingLaneKeys.contains($0.key)
        }
        if snapshot.pendingSinceBucketByLane.count != previousCount { try? persist(snapshot) }
        for edit in Self.pending[fileURL]?.edits ?? [] { edit(&snapshot) }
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

    private func persistFailOpen(_ snapshot: Snapshot) -> Bool {
        Self.pending[fileURL] = nil
        do {
            try persist(snapshot)
            return true
        } catch {
            try? fileManager.removeItem(at: fileURL)
            return false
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

    private func persist(_ snapshot: Snapshot, batch: UUID? = nil) throws {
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
        defer { try? fileManager.removeItem(at: temporaryURL) }

        let data = try compactData(snapshot)
        try data.write(to: temporaryURL, options: .atomic)
        try applyFilePrivacyMetadata(at: temporaryURL)
        try verifyFilePrivacyMetadata(at: temporaryURL)

        if let batch {
            // The protected temporary file is on the same volume. Rename keeps
            // its verified metadata and requires no post-commit repair window.
            try Self.lock.withLock {
                guard Self.pending[fileURL]?.id == batch, Self.pending[fileURL]?.scheduled == false else { return }
                guard rename(temporaryURL.path, fileURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                Self.pending[fileURL] = nil
            }
            return
        }

        #if os(Linux)
        // Foundation's Linux replaceItemAt does not implement Darwin replacement semantics.
        guard Glibc.rename(temporaryURL.path, fileURL.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        #else
        if fileManager.fileExists(atPath: fileURL.path) {
            _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: fileURL)
        }
        #endif
        try applyFilePrivacyMetadata(at: fileURL)
        try verifyFilePrivacyMetadata(at: fileURL)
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
