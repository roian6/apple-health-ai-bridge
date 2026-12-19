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
        var snapshot = recoveringSnapshot()
        for index in snapshot.records.indices.reversed() {
            guard var chain = snapshot.records[index].causalChain else { continue }
            var matched = false
            for lane in chain.lanes.indices where chain.lanes[lane].pendingItems.contains(id) {
                guard var timing = chain.lanes[lane].timing else { continue }
                update(&timing)
                chain.lanes[lane].timing = timing
                matched = true
            }
            guard matched else { continue }
            snapshot.records[index].causalChain = chain
            return persistFailOpen(snapshot)
        }
        return false
    }

    @MainActor
    func noteResume(_ itemID: String, file: URL) {
        guard timingEnabled, let id = UUID(uuidString: String(itemID.suffix(36))) else { return }
        let instant = ContinuousClock.now
        let elapsed = AutomaticSyncStageTiming.elapsed(since: sealedAt[id], until: instant)
        let creation = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate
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

    var timingSummary: String {
        guard let record = history.last(where: { $0.causalChain?.opportunity != nil }),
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
        var snapshot = recoveringSnapshot()
        snapshot.measure(stage, types: types, now: now, ages: ages)
        _ = persistFailOpen(snapshot)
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

    public static let maximumStorageBytes = 512 * 1024
    public static let maximumRecordCount = 32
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
        var snapshot = recoveringSnapshot()
        snapshot.increment(event, now: now)
        _ = persistFailOpen(snapshot)
    }

    @discardableResult
    public func noteDelivery(itemID: UUID, outcome: AutomaticSyncDeliveryOutcome, now: Date = Date()) -> Bool {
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
        recoveringSnapshot().records
    }

    public var latestRecord: AutomaticSyncDiagnosticRecord? {
        history.last
    }

    @discardableResult
    public func record(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
        var snapshot = recoveringSnapshot()
        snapshot.records = boundedRecords(snapshot.records + [record])
        return persistFailOpen(snapshot)
    }

    @discardableResult
    public func recordAccepted(_ record: AutomaticSyncDiagnosticRecord) -> Bool {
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


    private func recoveringSnapshot() -> Snapshot {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .empty }
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maximumStorageBytes + 1) ?? Data()
            guard data.count <= Self.maximumStorageBytes else { return .empty }
            var snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            snapshot.stages = snapshot.stages?.filter { Self.allowedTypes.contains($0.key) }
            let allowedPending = snapshot.pendingSinceBucketByLane.filter {
                Self.pendingLaneKeys.contains($0.key)
            }
            if allowedPending.count != snapshot.pendingSinceBucketByLane.count {
                let scrubbed = Snapshot(
                    version: 1,
                    records: snapshot.version == 1
                        ? boundedRecords(snapshot.records)
                        : [],
                    pendingSinceBucketByLane: allowedPending
                )
                _ = persistFailOpen(scrubbed)
                return scrubbed
            }
            guard snapshot.version == 1,
                  snapshot.records.count <= maximumRecordCount,
                  snapshot.pendingSinceBucketByLane.count <= 256 else {
                return .empty
            }
            return snapshot
        } catch {
            return .empty
        }
    }

    private func persistFailOpen(_ snapshot: Snapshot) -> Bool {
        do {
            try persist(snapshot)
            return true
        } catch {
            try? fileManager.removeItem(at: fileURL)
            return false
        }
    }

    private func persist(_ snapshot: Snapshot) throws {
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

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumStorageBytes else {
            throw StoreError.privacyMetadataVerificationFailed
        }
        try data.write(to: temporaryURL, options: .atomic)
        try applyFilePrivacyMetadata(at: temporaryURL)
        try verifyFilePrivacyMetadata(at: temporaryURL)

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
