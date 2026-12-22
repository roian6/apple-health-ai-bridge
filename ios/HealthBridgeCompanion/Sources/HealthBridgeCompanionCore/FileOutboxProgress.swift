import CryptoKit
import Foundation

#if !HEALTH_BRIDGE_MAILBOX_QA
extension FileOutbox {
    static func projectsDailyActivity(_ type: String) -> Bool {
        guard let entry = HealthKitTypeCatalog.entry(for: type) else { return false }
        return entry.aggregation == .sum && HealthKitTypeCatalog.healthType(from: entry).category == .activity
    }

    public func prepareProjectionRawBatches(
        _ batches: [HealthBridgeBatchV1], order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCode: String, fallbackStart: Date, end: Date,
        calendar: Calendar
    ) throws -> [HealthBridgeBatchV1] {
        var manifest = try reconciledManifest()
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        let source = batches.first?.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        let key = receiverBindingID + "\n" + source + "\n" + typeCode
        let tracksDaily = typeCode == "steps" || Self.projectsDailyActivity(typeCode)
        let needsIndex = tracksDaily && batches.contains {
            !$0.samples.isEmpty || !$0.supersededSampleIntervals.isEmpty || $0.deletedRecords.contains { $0.recordFamily == "sample" }
        }
        var index = try needsIndex ? projectionIntervals(in: manifest) : [:]
        var indexChanged = false
        var repairs = manifest.projectionRepairs ?? [:]
        var evidence: [String: DailyProjectionObservation.RawInterval] = [:]
        let today = calendar.startOfDay(for: end)
        func note(_ interval: ProjectionInterval) {
            guard tracksDaily else { return }
            let start = calendar.startOfDay(for: interval.start)
            let lastDay = calendar.startOfDay(for: interval.end)
            let exclusiveEnd = interval.end == lastDay && interval.end > interval.start
                ? lastDay : (calendar.date(byAdding: .day, value: 1, to: lastDay) ?? today)
            let last = min(today, exclusiveEnd)
            if start < last {
                let repair = ProjectionRepair(start: start, end: last, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == start && $0.end == last }) {
                    repairs[key]?[index] = repair
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
        }
        let formatter = HealthBridgeUTCFormatter.makeFormatter()
        func noteRaw(_ id: String, startTime: String, endTime: String) throws -> ProjectionInterval {
            guard let start = formatter.date(from: startTime),
                  let end = formatter.date(from: endTime) else {
                throw SequenceError.invalidManifest
            }
            let identity = key + "\n" + id
            if let previous = index[identity] { note(previous) }
            let interval = ProjectionInterval(start: start, end: end)
            note(interval)
            if tracksDaily, index[identity] != interval {
                index[identity] = interval
                indexChanged = true
            }
            evidence[id] = .init(clientRecordID: id, startTime: startTime, endTime: endTime)
            return interval
        }
        for batch in batches {
            var legacyStepRecordIDs: Set<String> = []
            for sample in batch.samples {
                _ = try noteRaw(sample.clientRecordID, startTime: sample.startTime, endTime: sample.endTime)
                if typeCode == "steps", sample.typeCode == typeCode, sample.sourceKey == source,
                   sample.metadata["sample_kind"] == "raw_quantity" {
                    legacyStepRecordIDs.insert(StepCountSyncBatchFactory.legacyDailyStepRecordID(utcStart: sample.startTime))
                }
            }
            var deletedStepDays: [String: ProjectionInterval] = [:]
            for (id, window) in batch.supersededSampleIntervals {
                let interval = try noteRaw(id, startTime: window.startTime, endTime: window.endTime)
                if typeCode == "steps" {
                    // Without a surviving raw step the receiver cannot infer
                    // the bounds of the paired legacy day tombstone.
                    let day = StepCountSyncBatchFactory.legacyDailyStepRecordID(utcStart: window.startTime)
                    let previous = deletedStepDays[day] ?? interval
                    deletedStepDays[day] = ProjectionInterval(
                        start: min(previous.start, interval.start), end: max(previous.end, interval.end)
                    )
                }
            }
            for deletion in batch.deletedRecords where deletion.recordFamily == "sample" {
                if batch.supersededSampleIntervals[deletion.clientRecordID] != nil { continue }
                // Keep the paired legacy aggregate tombstone on the wire. Its raw
                // sample already provides repair evidence; it is not a raw deletion.
                if deletion.sourceKey == source, deletion.deletedAt == batch.generatedAt {
                    let id = deletion.clientRecordID
                    if legacyStepRecordIDs.contains(id) { continue }
                    if let day = deletedStepDays[id] {
                        evidence[id] = .init(clientRecordID: id, start: day.start, end: day.end)
                        continue
                    }
                }
                let identity = key + "\n" + deletion.clientRecordID
                if let previous = index[identity] {
                    note(previous)
                    evidence[deletion.clientRecordID] = .init(clientRecordID: deletion.clientRecordID, start: previous.start, end: previous.end)
                } else {
                    let start = manifest.projectionHistory?[key] ?? fallbackStart
                    note(ProjectionInterval(start: start, end: today))
                }
            }
        }
        // Before the first detached generation, record that there was no
        // previous one. A crash while staging can then replay the old FIFO.
        if indexChanged, manifest.projectionIndexSeal == nil {
            manifest.projectionIndexSeal = SequenceManifest.noIndex
            try persistManifest(manifest)
        }
        manifest.projectionRepairs = repairs
        if indexChanged {
            try publishProjectionIndex(index, in: &manifest)
        } else {
            try persistManifest(manifest)
        }
        return try batches.map { batch in
            let ids = Set(batch.samples.map(\.clientRecordID) + batch.deletedRecords.map(\.clientRecordID))
            return try DailyProjectionObservation(
                order: order, typeCode: typeCode,
                rawIntervals: evidence.values.filter { ids.contains($0.clientRecordID) }.sorted { $0.clientRecordID < $1.clientRecordID }
            ).appending(to: batch)
        }
    }

    public func projectionRepairStart(receiverBindingID: String, sourceKey: String, typeCodes: [String]) throws -> Date? {
        let manifest = try reconciledManifest()
        let repairs: [ProjectionRepair] = typeCodes.flatMap { (type: String) -> [ProjectionRepair] in
            let key: String = receiverBindingID + "\n" + sourceKey + "\n" + type
            return manifest.projectionRepairs?[key] ?? []
        }
        let starts: [Date] = repairs.map { $0.start }
        return starts.min()
    }

    private func subtractProjectionCoverage(
        _ repairs: [ProjectionRepair], samples: [HealthBridgeSample], sequence: UInt64
    ) -> [ProjectionRepair] {
        var remaining = repairs
        for sample in samples where sample.metadata["aggregation_completeness"] == "complete" {
            guard let start = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
            remaining = remaining.flatMap { repair -> [ProjectionRepair] in
                guard sequence > repair.sequence, start < repair.end, end > repair.start else { return [repair] }
                return projectionRemainder(repair, excluding: ProjectionInterval(start: start, end: end))
            }
        }
        return remaining
    }

    private func projectionRemainder(_ repair: ProjectionRepair, excluding interval: ProjectionInterval) -> [ProjectionRepair] {
        guard interval.start < repair.end, interval.end > repair.start else { return [repair] }
        var pieces: [ProjectionRepair] = []
        if repair.start < interval.start {
            pieces.append(.init(start: repair.start, end: interval.start, sequence: repair.sequence))
        }
        if interval.end < repair.end {
            pieces.append(.init(start: interval.end, end: repair.end, sequence: repair.sequence))
        }
        return pieces
    }

    private func completedProjectionSamples(
        _ batch: HealthBridgeBatchV1, sourceKey: String, typeCode: String,
        start: Date, end: Date, calendar: Calendar
    ) -> [HealthBridgeSample] {
        batch.samples.filter { sample in
            guard sample.sourceKey == sourceKey, sample.typeCode == typeCode,
                  sample.metadata["sample_kind"] == "daily_aggregate",
                  sample.metadata["aggregation_completeness"] == "complete",
                  sample.value.isFinite, sample.value >= 0,
                  let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { return false }
            var sampleCalendar = calendar
            if let identifier = sample.metadata["time_zone_identifier"] {
                guard let timeZone = TimeZone(identifier: identifier) else { return false }
                sampleCalendar.timeZone = timeZone
            }
            return dayStart >= start && dayStart == sampleCalendar.startOfDay(for: dayStart)
                && sampleCalendar.date(byAdding: .day, value: 1, to: dayStart) == dayEnd
                && dayEnd <= sampleCalendar.startOfDay(for: end)
        }
    }

    // Local scheduling metadata only. The existing observation order binds an
    // attempt to the exact FIFO payload without changing its transaction or wire.
    struct ProjectionProbe: Codable, Equatable {
        let sequence: UInt64
        let generation: Int
        let history: HealthHistoryDepth
        let zone: String
        let day: Date
        let start: Date
        let end: Date
        let retry: Int
        let nextProbe: Date?
    }

    struct ProjectionProbeState: Codable, Equatable {
        var outstanding: ProjectionProbe?
        var acknowledged: ProjectionProbe?
    }

    enum DailyCoverage { case changed, due, waitingForCoverage }

    func dailyCoverage(
        receiverBindingID: String, sourceKey: String, pending: [String: Int],
        history: HealthHistoryDepth, now: Date, calendar: Calendar, unlockedAt: Date?
    ) throws -> [String: DailyCoverage] {
        let manifest = try loadManifest()
        var result: [String: DailyCoverage] = [:]
        for (type, generation) in pending {
            let key = receiverBindingID + "\n" + sourceKey + "\n" + type
            guard let scope = manifest?.projectionProbes?[key]?.acknowledged,
                  scope.generation == generation, let due = scope.nextProbe else { continue }
            // A changed scope or a later raw invalidation must be read immediately.
            guard scope.day == calendar.startOfDay(for: now),
                  scope.zone == calendar.timeZone.identifier, scope.history == history,
                  scope.end <= now, (unlockedAt ?? .distantPast) <= scope.end,
                  manifest?.projectionRepairs?[key]?.contains(where: { $0.sequence > scope.sequence }) != true
            else {
                result[type] = .changed
                continue
            }
            result[type] = due <= now ? .due : .waitingForCoverage
        }
        return result
    }

    public func projectionRetirementsCovered(
        _ retirements: [String: Int], batch: HealthBridgeBatchV1,
        order: DailyProjectionObservationOrder, receiverBindingID: String
    ) throws -> [String: Int] {
        let manifest = try reconciledManifest()
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        return retirements.filter { type, _ in
            guard let start = HealthBridgeUTCFormatter.date(from: batch.exportWindow.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: batch.exportWindow.endTime) else { return false }
            let samples = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: .current
            )
            let key = receiverBindingID + "\n" + source + "\n" + type
            return !samples.isEmpty && subtractProjectionCoverage(
                manifest.projectionRepairs?[key] ?? [], samples: samples, sequence: order.sequence
            ).isEmpty
        }
    }

    public func noteProjectionStatisticsWindow(
        batch: HealthBridgeBatchV1, order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCodes: [String], start: Date, end: Date, calendar: Calendar,
        directGenerations: [String: Int] = [:], history: HealthHistoryDepth = .allAvailable
    ) throws {
        let last = calendar.startOfDay(for: end)
        guard start < last || !directGenerations.isEmpty else { return }
        var manifest = try reconciledManifest()
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        var repairs = manifest.projectionRepairs ?? [:]
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        for type in typeCodes {
            let key = receiverBindingID + "\n" + source + "\n" + type
            let completed = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: calendar
            )
            var missing: [ProjectionRepair]
            if completed.isEmpty {
                let unknownStart = max(calendar.startOfDay(for: start), manifest.projectionHistory?[key] ?? start)
                missing = unknownStart < last
                    ? [ProjectionRepair(start: unknownStart, end: last, sequence: order.sequence)] : []
                for known in manifest.projectionCompleted?[key] ?? [] where known.sequence >= order.sequence {
                    missing = missing.flatMap {
                        projectionRemainder($0, excluding: ProjectionInterval(start: known.start, end: known.end))
                    }
                }
            } else {
                let known = (manifest.projectionCompleted?[key] ?? []).filter {
                    $0.start >= start && $0.end <= last && $0.sequence < order.sequence
                }
                missing = subtractProjectionCoverage(known, samples: completed, sequence: order.sequence)
            }
            for interval in missing {
                let repair = ProjectionRepair(start: interval.start, end: interval.end, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == repair.start && $0.end == repair.end }) {
                    if let existing = repairs[key]?[index], existing.sequence < repair.sequence {
                        repairs[key]?[index] = repair
                    }
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
            if let generation = directGenerations[type] {
                var state = manifest.projectionProbes?[key] ?? ProjectionProbeState()
                let ambiguous = completed.isEmpty || !subtractProjectionCoverage(
                    repairs[key] ?? [], samples: completed, sequence: order.sequence
                ).isEmpty
                let previous = state.acknowledged
                let repeating = previous?.nextProbe != nil && previous?.generation == generation
                    && previous?.day == last && previous?.zone == calendar.timeZone.identifier
                    && previous?.history == history && previous?.start == start
                let retry = repeating ? min(2, (previous?.retry ?? 0) + 1) : 0
                let delay: TimeInterval = [900, 3600, 21600][retry]
                state.outstanding = ProjectionProbe(
                    sequence: order.sequence, generation: generation, history: history,
                    zone: calendar.timeZone.identifier, day: last, start: start, end: end,
                    retry: retry, nextProbe: ambiguous ? end.addingTimeInterval(delay) : nil
                )
                if manifest.projectionProbes == nil { manifest.projectionProbes = [:] }
                manifest.projectionProbes?[key] = state
            }
        }
        manifest.projectionRepairs = repairs
        try persistManifest(manifest)
    }

    func acknowledgeProjectionPayload(itemID: String, receiverBindingID: String) throws {
        let url = finalPayloadURL(for: itemID)
        guard fileManager.fileExists(atPath: url.path) else { return }
        let bytes = try Data(contentsOf: url)
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes),
              batch.sync.cursors.contains(where: { $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) }) else { return }
        var manifest = try loadManifest() ?? .empty
        try applyCoverage(batch, receiverBindingID: receiverBindingID, to: &manifest)
        try persistManifest(manifest)
    }

    func applyCoverage(_ batch: HealthBridgeBatchV1, receiverBindingID: String,
                               to manifest: inout SequenceManifest) throws {
        var repairs = manifest.projectionRepairs ?? [:]
        var history = manifest.projectionHistory ?? [:]
        var completed = manifest.projectionCompleted ?? [:]
        for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
            let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
            guard observation.namespace == manifest.observationNamespace,
                  observation.sequence > 0, observation.sequence < manifest.nextSequence,
                  let window = observation.statisticsWindow,
                  let start = HealthBridgeUTCFormatter.date(from: window.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: window.endTime) else { continue }
            let samples = completedProjectionSamples(
                batch, sourceKey: cursor.sourceKey, typeCode: observation.typeCode,
                start: start, end: end, calendar: .current
            )
            let key = receiverBindingID + "\n" + cursor.sourceKey + "\n" + observation.typeCode
            // Only a proven ACK can activate backoff. A failed seal leaves no
            // read suppression, and replay cannot move the deadline forward.
            if var state = manifest.projectionProbes?[key],
               observation.sequence > (state.acknowledged?.sequence ?? 0) {
                if let attempt = state.outstanding, attempt.sequence == observation.sequence {
                    state.acknowledged = attempt
                    state.outstanding = nil
                    if let proof = manifest.dailyQuantityTurns?[observation.typeCode],
                       proof.binding == receiverBindingID, proof.generation == attempt.generation {
                        manifest.dailyQuantityTurns?[observation.typeCode] = nil
                    }
                } else {
                    // A newer foreground observation supersedes the old scope.
                    state.acknowledged = nil
                }
                manifest.projectionProbes?[key] = state
            }
            repairs[key] = subtractProjectionCoverage(repairs[key] ?? [], samples: samples, sequence: observation.sequence)
            for sample in samples {
                guard let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                      let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
                let interval = ProjectionRepair(start: dayStart, end: dayEnd, sequence: observation.sequence)
                if let index = completed[key]?.firstIndex(where: { $0.start == dayStart && $0.end == dayEnd }) {
                    if let previous = completed[key]?[index], previous.sequence < interval.sequence {
                        completed[key]?[index] = interval
                    }
                } else {
                    completed[key, default: []].append(interval)
                }
            }
            if let first = samples.compactMap({ HealthBridgeUTCFormatter.date(from: $0.startTime) }).min() {
                history[key] = min(history[key] ?? first, first)
            }
        }
        manifest.projectionRepairs = repairs
        manifest.projectionHistory = history
        manifest.projectionCompleted = completed
    }
}

public protocol SyncCursorStoring {
    func cursorValue(receiverBindingID: String, sourceKey: String, cursorKind: String) throws -> String?
    func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws
}

public enum FileSyncCursorStoreError: Error, Equatable {
    case invalidData
}

public final class CoreLaneUploadProofStore {
    public enum Lane: String, CaseIterable, Sendable {
        case steps
        case workouts
    }

    private let userDefaults: UserDefaults
    private let keyPrefix = "coreLaneUploadedRecords"
    private let versionedKeyPrefix = "coreLaneUploadedRecords.receiver_binding_v1"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        for key in userDefaults.dictionaryRepresentation().keys
            where key.hasPrefix("\(keyPrefix).") && !key.hasPrefix("\(versionedKeyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    public func hasUploadedRecords(lane: Lane, receiverBindingID: String) -> Bool {
        userDefaults.bool(forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func markUploadedRecords(lane: Lane, receiverBindingID: String) {
        userDefaults.set(true, forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func resetAll() {
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix("\(keyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func key(for lane: Lane, receiverBindingID: String) -> String {
        "\(versionedKeyPrefix).\(receiverBindingID).\(lane.rawValue)"
    }
}

public final class FileSyncCursorStore: SyncCursorStoring {
    private static let versionedKeyPrefix = "receiver_binding_v1#"

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        if !fileManager.fileExists(atPath: fileURL.path) {
            try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        }
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try discardLegacyUnscopedValues()
    }

    public static func replaceWithEmptyStore(
        fileURL: URL,
        fileManager: FileManager = .default
    ) throws -> FileSyncCursorStore {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        try applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        return try FileSyncCursorStore(fileURL: fileURL, fileManager: fileManager)
    }

    public func cursorValue(
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws -> String? {
        try loadAll()[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )]
    }

    public func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws {
        var cursors = try loadAll()
        cursors[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )] = cursorValue
        try persist(cursors)
    }

    func provenActivity(_ types: [String], binding: String, source: String) throws -> Set<String> {
        let cursors = try loadAll()
        func hasProof(_ kind: String) -> Bool {
            func value(_ kind: String) -> String? {
                cursors[Self.key(receiverBindingID: binding, sourceKey: source, cursorKind: kind)]
            }
            return value("acknowledged_raw." + kind) == "1" && HealthKitAnchoredCursorPolicy.hasUsableCursorValue(value(kind))
        }
        return Set(types.filter {
            hasProof(GenericQuantitySyncBatchFactory.anchoredCursorKind(for: $0))
                || hasProof(GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: $0))
        })
    }

    func savePackedAnchors(_ checkpoints: [FileOutboxCursorCheckpoint]) throws {
        var cursors = try loadAll()
        for checkpoint in checkpoints {
            cursors[Self.key(receiverBindingID: checkpoint.receiverIdentity,
                             sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind)] = checkpoint.cursorValue
            if checkpoint.hasRawRecords == true {
                cursors[Self.key(receiverBindingID: checkpoint.receiverIdentity, sourceKey: checkpoint.sourceKey,
                                 cursorKind: "acknowledged_raw." + checkpoint.cursorKind)] = "1"
            }
        }
        try persist(cursors)
    }

    public func validateReadableAndWritable() throws {
        _ = try loadAll()
        let probeURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".cursor-probe-\(UUID().uuidString.lowercased())")
        defer { try? fileManager.removeItem(at: probeURL) }
        try Data("{}".utf8).write(to: probeURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: probeURL, fileManager: fileManager)
    }

    public func resetAll() throws {
        try persist([:])
    }

    private func loadAll() throws -> [String: String] {
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { throw FileSyncCursorStoreError.invalidData }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw FileSyncCursorStoreError.invalidData
        }
    }

    private func discardLegacyUnscopedValues() throws {
        let cursors = try loadAll()
        let scoped = cursors.filter { $0.key.hasPrefix(Self.versionedKeyPrefix) }
        if scoped.count != cursors.count {
            try persist(scoped)
        }
    }

    private func persist(_ cursors: [String: String]) throws {
        let data = try JSONEncoder().encode(cursors)
        try data.write(to: fileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
    }

    private static func key(receiverBindingID: String, sourceKey: String, cursorKind: String) -> String {
        "\(versionedKeyPrefix)\(receiverBindingID)#\(sourceKey)#\(cursorKind)"
    }

    private static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)

        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

public struct SleepSyncPendingTransition: Codable, Equatable, Sendable {
    public let id: String
    public let payload: Data
    public let manifest: SleepSyncManifest
    public let receiverBindingID: String
    public let connectionGeneration: String
    public let outboxItemID: String?
    public let rejectedMinimumResetEpoch: UInt64?
    // Optional for journals from before incremental Sleep paging.
    public let mayHaveMoreChanges: Bool?

    public init(
        id: String = UUID().uuidString.lowercased(),
        payload: Data,
        manifest: SleepSyncManifest,
        receiverBindingID: String,
        connectionGeneration: String,
        outboxItemID: String? = nil,
        rejectedMinimumResetEpoch: UInt64? = nil,
        mayHaveMoreChanges: Bool? = nil
    ) {
        self.id = id
        self.payload = payload
        self.manifest = manifest
        self.receiverBindingID = receiverBindingID
        self.connectionGeneration = connectionGeneration
        self.outboxItemID = outboxItemID
        self.rejectedMinimumResetEpoch = rejectedMinimumResetEpoch
        self.mayHaveMoreChanges = mayHaveMoreChanges
    }

    public func hasFinalizedMailboxProof(_ state: FileOutboxDeliveryStateV1?) -> Bool {
        guard let state else { return false }
        return state.phase == .committedFinalized
            && state.ownership?.receiverGeneration == connectionGeneration
            && state.ownership?.receiverBindingID == receiverBindingID
            && state.ownership?.resetEpoch == manifest.baselineResetEpoch
    }

    public func assigningOutboxItemID(_ outboxItemID: String) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: rejectedMinimumResetEpoch,
            mayHaveMoreChanges: mayHaveMoreChanges
        )
    }

    public func markingRejected(
        minimumResetEpoch: UInt64
    ) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: minimumResetEpoch,
            mayHaveMoreChanges: mayHaveMoreChanges
        )
    }
}

fileprivate struct SleepSyncFileRevision: Codable, Equatable, Sendable {
    let number: UInt64?
    let size: UInt64?
    let modified: Date?
    static let missing = SleepSyncFileRevision(number: nil, size: nil, modified: nil)
}

public struct SleepSyncStorageRevision: Codable, Equatable, Sendable {
    fileprivate let files: [SleepSyncFileRevision]

    // Metadata only. The asynchronous read validates scope and decodes the
    // journal before the engine can enqueue anything from it.
    var hasPendingJournal: Bool { files.last.map { $0 != .missing } ?? false }
    var hasManifest: Bool { files.first.map { $0 != .missing } ?? false }
}

// Each operation owns its box so validation closures see the latest successful write.
@MainActor
final class MainActorBox<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

// This is a rebuildable view, never the authority for an ACK. Both file
// revisions travel with it so an interrupted journal update cannot hide work.
public struct SleepSyncHeader: Codable, Sendable {
    public let schemaVersion: Int
    public let receiverSettingsGeneration: String
    public let historyDepth: HealthHistoryDepth
    public let historyStartDate: Date?
    public let sourceKey: String?
    public let baselineResetEpoch: UInt64?
    public let identityNamespace: UUID
    public let nextRevisionSequence: UInt64
    public let anchorCursorValue: String?
    public let baselineResetPending: Bool?
    public let hasCommittedSleepActivity: Bool
    let consistentSource: Bool
    fileprivate(set) var revision: SleepSyncStorageRevision

    fileprivate init(_ manifest: SleepSyncManifest, revision: SleepSyncStorageRevision) {
        schemaVersion = manifest.schemaVersion
        receiverSettingsGeneration = manifest.receiverSettingsGeneration
        historyDepth = manifest.historyDepth
        historyStartDate = manifest.historyStartDate
        sourceKey = manifest.sourceKey
        baselineResetEpoch = manifest.baselineResetEpoch
        identityNamespace = manifest.identityNamespace
        nextRevisionSequence = manifest.nextRevisionSequence
        anchorCursorValue = manifest.anchorCursorValue
        baselineResetPending = manifest.baselineResetPending
        hasCommittedSleepActivity = !manifest.activeChildSamples.isEmpty || !manifest.publishedSessions.isEmpty
        consistentSource = manifest.publishedSessions.allSatisfy { $0.sourceKey == manifest.sourceKey }
        self.revision = revision
    }
}

public protocol SleepSyncManifestStoring: AnyObject {
    @MainActor func loadHeaderForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncHeader?
    func loadManifest() throws -> SleepSyncManifest?
    func saveManifest(_ manifest: SleepSyncManifest) throws
    func loadPendingTransition() throws -> SleepSyncPendingTransition?
    func savePendingTransition(_ transition: SleepSyncPendingTransition) throws
    func clearPendingTransition(id: String) throws
    func resetSynchronizationState() throws
    func retireHeaderForDisconnect() throws
    var recoveryMayBeNeeded: Bool { get }
    func revisionForSync() throws -> SleepSyncStorageRevision
    @MainActor func loadManifestForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncManifest?
    @MainActor func loadPendingForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncPendingTransition?
    @MainActor func saveManifestForSync(_ manifest: SleepSyncManifest, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
    @MainActor func savePendingForSync(_ transition: SleepSyncPendingTransition, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
    @MainActor func clearPendingForSync(id: String, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
}

public final class FileSleepSyncManifestStore: SleepSyncManifestStoring {
    enum CodecOperation: Hashable, Sendable {
        case decodeManifest
        case decodePending
        case encodeManifest
        case encodePending(tracked: Bool)
    }

    private let fileURL: URL
    private var headerURL: URL { fileURL.appendingPathExtension("header") }
    private let pendingTransitionFileURL: URL
    private let fileManager: FileManager
    private var observeCodec: @Sendable (CodecOperation) -> Void = { _ in }
    private typealias FileRevision = SleepSyncFileRevision
    private var validatedManifest: FileRevision?
    private var validatedPending: FileRevision?

    private func revision(_ url: URL) throws -> FileRevision {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch CocoaError.fileNoSuchFile {
            return .missing
        }
        guard let number = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return FileRevision(number: number.uint64Value, size: size.uint64Value, modified: modified)
    }

    private func revisions() throws -> [FileRevision] {
        try [revision(fileURL), revision(pendingTransitionFileURL)]
    }

    public func revisionForSync() throws -> SleepSyncStorageRevision {
        // A stat-only fence, also used to validate the cached header. Never
        // depend on the header alone to discover a newly committed journal.
        try SleepSyncStorageRevision(files: revisions())
    }

    public var recoveryMayBeNeeded: Bool {
        guard let current = try? revisions(),
              current[0] == validatedManifest, current[1] == validatedPending else { return true }
        return current[1] != .missing
    }

    @MainActor
    private func validateSnapshot(_ snapshot: [FileRevision], validate: @MainActor () throws -> Void) throws {
        try Task.checkCancellation()
        try validate()
        guard try revisions() == snapshot else { throw CancellationError() }
    }

    private func readHeader(for current: SleepSyncStorageRevision) throws -> SleepSyncHeader? {
        guard let size = try revision(headerURL).size, size < 2048 else { return nil }
        let bytes = try Data(contentsOf: headerURL)
        let json = bytes.dropFirst(SHA256.Digest.byteCount)
        guard bytes.prefix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: json)),
              var header = try? JSONDecoder().decode(SleepSyncHeader.self, from: json),
              header.revision.files.first == current.files.first else { return nil }
        // Journal existence is authoritative even after a crash between writes.
        if header.revision != current {
            header.revision = current
            try writeHeader(header)
        }
        return header
    }

    private func writeHeader(_ header: SleepSyncHeader) throws {
        let json = try JSONEncoder().encode(header)
        try ProtectedSidecar.replace(headerURL, with: Data(SHA256.hash(data: json)) + json, fileManager: fileManager)
    }

    private func refreshJournalRevision() throws {
        let current = try revisionForSync()
        if current.hasManifest { _ = try readHeader(for: current) }
    }

    private static func encodeArchive(_ manifest: SleepSyncManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(SleepSyncManifest.Archive(manifest))
    }

    private func publishManifest(_ bytes: Data, header: SleepSyncHeader) throws -> SleepSyncHeader {
        try ProtectedSidecar.replace(fileURL, with: bytes, fileManager: fileManager)
        var committed = header
        committed.revision = try revisionForSync()
        try writeHeader(committed)
        return committed
    }

    @MainActor
    public func loadHeaderForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncHeader? {
        let current = try revisionForSync()
        try validateSnapshot(current.files, validate: validate)
        guard current.hasManifest else {
            guard try revision(headerURL) == .missing else { throw CocoaError(.fileReadCorruptFile) }
            validatedManifest = .missing
            return nil
        }
        if let header = try readHeader(for: current) {
            try validateSnapshot(current.files, validate: validate)
            validatedManifest = current.files[0]
            return header
        }

        // Never synthesize progress from a broken header. Read and transform the
        // authoritative snapshot off actor, then recheck the writer and both
        // file identities before publishing anything.
        let observer = observeCodec
        let url = fileURL
        let (rebuilt, replacement) = try await SleepSyncValueWork.run {
            observer(.decodeManifest)
            let archive = try JSONDecoder().decode(SleepSyncManifest.Archive.self, from: Data(contentsOf: url))
            let replacement = archive.isLegacy ? try Self.encodeArchive(archive.manifest) : nil
            return (SleepSyncHeader(archive.manifest, revision: current), replacement)
        }
        try validateSnapshot(current.files, validate: validate)
        let header: SleepSyncHeader
        if let replacement {
            header = try publishManifest(replacement, header: rebuilt)
        } else {
            header = rebuilt
            try writeHeader(header)
        }
        validatedManifest = header.revision.files[0]
        return header
    }

    @MainActor
    public func loadManifestForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncManifest? {
        let snapshot = try revisions()
        guard snapshot[0] != .missing else {
            try validateSnapshot(snapshot, validate: validate)
            validatedManifest = .missing
            return nil
        }
        let url = fileURL
        let observer = observeCodec
        let value = try await SleepSyncValueWork.run {
            observer(.decodeManifest)
            return Result { try JSONDecoder().decode(SleepSyncManifest.self, from: Data(contentsOf: url)) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let decoded = try value.get()
        validatedManifest = snapshot[0]
        return decoded
    }

    @MainActor
    public func loadPendingForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncPendingTransition? {
        let snapshot = try revisions()
        guard snapshot[1] != .missing else {
            try validateSnapshot(snapshot, validate: validate)
            validatedPending = .missing
            return nil
        }
        let url = pendingTransitionFileURL
        let observer = observeCodec
        let value = try await SleepSyncValueWork.run {
            observer(.decodePending)
            return Result { try JSONDecoder().decode(SleepSyncPendingTransition.self, from: Data(contentsOf: url)) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let decoded = try value.get()
        validatedPending = snapshot[1]
        return decoded
    }

    @MainActor
    public func saveManifestForSync(_ manifest: SleepSyncManifest, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        let snapshot = try revisions()
        let observer = observeCodec
        let encoded = try await SleepSyncValueWork.run {
            observer(.encodeManifest)
            return Result {
                try (Self.encodeArchive(manifest), SleepSyncHeader(manifest, revision: SleepSyncStorageRevision(files: snapshot)))
            }
        }
        try validateSnapshot(snapshot, validate: validate)
        let (bytes, metadata) = try encoded.get()
        let header = try publishManifest(bytes, header: metadata)
        validatedManifest = header.revision.files[0]
        return header.revision
    }

    @MainActor
    public func savePendingForSync(_ transition: SleepSyncPendingTransition, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        let snapshot = try revisions()
        let observer = observeCodec
        let encoded = try await SleepSyncValueWork.run {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            observer(.encodePending(tracked: transition.outboxItemID != nil))
            return Result { try encoder.encode(transition) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let bytes = try encoded.get()
        try ProtectedSidecar.replace(pendingTransitionFileURL, with: bytes, fileManager: fileManager)
        try refreshJournalRevision()
        validatedPending = try revision(pendingTransitionFileURL)
        return try revisionForSync()
    }

    @MainActor
    public func clearPendingForSync(id: String, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        guard let pending = try await loadPendingForSync(validate: validate) else { return try revisionForSync() }
        guard pending.id == id else { throw CocoaError(.fileWriteFileExists) }
        try validate()
        try fileManager.removeItem(at: pendingTransitionFileURL)
        try refreshJournalRevision()
        validatedPending = .missing
        return try revisionForSync()
    }

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.pendingTransitionFileURL = fileURL.appendingPathExtension("pending")
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(
            to: directory,
            permissions: 0o700,
            fileManager: fileManager
        )
        if try revision(fileURL) != .missing {
            try Self.applySensitiveFileAttributes(
                to: fileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
        if try revision(pendingTransitionFileURL) != .missing {
            try Self.applySensitiveFileAttributes(
                to: pendingTransitionFileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
    }

    convenience init(
        fileURL: URL,
        fileManager: FileManager = .default,
        observeCodec: @escaping @Sendable (CodecOperation) -> Void
    ) throws {
        try self.init(fileURL: fileURL, fileManager: fileManager)
        self.observeCodec = observeCodec
    }

    public func loadManifest() throws -> SleepSyncManifest? {
        // Synchronous receipt inspection is read-only. Upgrade only under
        // the revision and ownership checks in loadHeaderForSync.
        guard try revision(fileURL) != .missing else { return nil }
        let data = try Data(contentsOf: fileURL)
        observeCodec(.decodeManifest)
        return try JSONDecoder().decode(SleepSyncManifest.self, from: data)
    }

    public func saveManifest(_ manifest: SleepSyncManifest) throws {
        observeCodec(.encodeManifest)
        _ = try publishManifest(Self.encodeArchive(manifest), header: SleepSyncHeader(manifest, revision: revisionForSync()))
    }

    public func loadPendingTransition() throws -> SleepSyncPendingTransition? {
        guard try revision(pendingTransitionFileURL) != .missing else { return nil }
        let data = try Data(contentsOf: pendingTransitionFileURL)
        observeCodec(.decodePending)
        return try JSONDecoder().decode(SleepSyncPendingTransition.self, from: data)
    }

    public func savePendingTransition(_ transition: SleepSyncPendingTransition) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        observeCodec(.encodePending(tracked: transition.outboxItemID != nil))
        let data = try encoder.encode(transition)
        try ProtectedSidecar.replace(pendingTransitionFileURL, with: data, fileManager: fileManager)
        try refreshJournalRevision()
    }

    public func clearPendingTransition(id: String) throws {
        guard let pending = try loadPendingTransition() else { return }
        guard pending.id == id else {
            throw CocoaError(.fileWriteFileExists)
        }
        try fileManager.removeItem(at: pendingTransitionFileURL)
        try refreshJournalRevision()
    }

    private func removeFiles(_ urls: [URL]) throws {
        var removed = false
        for url in urls where try revision(url) != .missing {
            try fileManager.removeItem(at: url)
            removed = true
        }
        if removed { try ProtectedSidecar.syncDirectory(fileURL.deletingLastPathComponent()) }
    }

    public func retireHeaderForDisconnect() throws {
        // Disconnect revokes the derived view. The committed baseline and any
        // pending transition still belong to the existing ACK/reset protocol.
        try removeFiles([headerURL.appendingPathExtension("pending-write"), headerURL])
        let snapshot = try revisions()
        validatedManifest = snapshot[0]
        validatedPending = snapshot[1] == .missing ? .missing : nil
    }

    public func resetSynchronizationState() throws {
        defer { validatedManifest = nil; validatedPending = nil }
        try removeFiles([headerURL, fileURL, pendingTransitionFileURL].flatMap {
            [$0.appendingPathExtension("pending-write"), $0]
        })
    }

    private static func applySensitiveFileAttributes(
        to url: URL,
        permissions: Int,
        fileManager: FileManager
    ) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        try fileManager.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )

        #if os(iOS)
        let protection: FileProtectionType = permissions == 0o700 ? .completeUntilFirstUserAuthentication : .complete
        try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        #endif
    }
}

public enum SleepResetEpochStoreError: Error, Equatable {
    case invalidStoredEpoch
    case exhausted
}

public final class SleepResetEpochStore {
    private let tokenStore: ReceiverTokenStoring
    private let epochFloorProvider: @Sendable () -> UInt64

    public init(
        tokenStore: ReceiverTokenStoring = KeychainReceiverTokenStore(
            service: "dev.healthbridge.companion",
            account: "sleep-reset-epoch"
        ),
        epochFloorProvider: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.tokenStore = tokenStore
        self.epochFloorProvider = epochFloorProvider
    }

    private func storedEpoch() throws -> UInt64 {
        let stored = try tokenStore.loadToken()
        if stored.isEmpty { return 0 }
        guard let epoch = UInt64(stored) else { throw SleepResetEpochStoreError.invalidStoredEpoch }
        return epoch
    }

    // Recovery needs a durable counter above the rejection floor and one
    // further epoch for the replacement. A prior write may already suffice.
    fileprivate func pendingRecoveryReservation(after floor: UInt64) throws -> UInt64? {
        let current = try storedEpoch()
        guard floor < UInt64.max - 1, current < UInt64.max else {
            throw SleepResetEpochStoreError.exhausted
        }
        guard current <= floor else { return nil }
        let target = max(floor + 1, epochFloorProvider())
        guard target < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
        return target
    }

    fileprivate func reserveEpochForRecovery(after floor: UInt64) throws {
        guard let target = try pendingRecoveryReservation(after: floor) else { return }
        try tokenStore.saveToken(String(target))
        let durable = try storedEpoch()
        guard durable >= target else { throw SleepResetEpochStoreError.invalidStoredEpoch }
        guard durable < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
    }

    public func reserveEpoch(after minimumEpoch: UInt64 = 0) throws -> UInt64 {
        let next = try plannedEpoch(after: minimumEpoch)
        try tokenStore.saveToken(String(next))
        return next
    }

    // Size the exact replacement before changing either durable store.
    func plannedEpoch(after minimumEpoch: UInt64) throws -> UInt64 {
        let durableFloor = max(try storedEpoch(), minimumEpoch)
        guard durableFloor < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
        return max(durableFloor + 1, epochFloorProvider())
    }

    func reservePlannedEpoch(_ epoch: UInt64) throws {
        guard try storedEpoch() < epoch else { throw CancellationError() }
        try tokenStore.saveToken(String(epoch))
    }
}

public enum SleepBaselineRejectionRecoveryError: Error, Equatable {
    case invalidResetConflict
    case missingPendingTransition
    case mismatchedOutboxItem
}

public enum SleepBaselineRejectionRecovery {
    @MainActor
    public static func recover(
        itemID: String,
        minimumResetEpoch: UInt64,
        outbox: FileOutbox,
        manifestStore: SleepSyncManifestStoring,
        epochStore: SleepResetEpochStore,
        validate: @escaping @MainActor () throws -> Void = {}
    ) async throws {
        let revision = MainActorBox(try manifestStore.revisionForSync())
        let items = try outbox.pendingItems()
        let check = { @MainActor in
            try Task.checkCancellation()
            try validate()
            try outbox.requireUploadAdmission()
            guard try manifestStore.revisionForSync() == revision.value,
                  try outbox.pendingItems() == items else { throw CancellationError() }
        }
        guard var pending = try await manifestStore.loadPendingForSync(validate: check) else {
            throw SleepBaselineRejectionRecoveryError.missingPendingTransition
        }
        var matching = try await matchingOutboxItems(pending, in: outbox, validate: check)
        guard itemID.isEmpty || pending.outboxItemID == itemID
                || matching.contains(where: { $0.id == itemID }) else {
            throw SleepBaselineRejectionRecoveryError.mismatchedOutboxItem
        }
        if pending.outboxItemID == nil, let rejected = matching.first(where: { $0.id == itemID }) {
            pending = pending.assigningOutboxItemID(rejected.id)
        }
        let floor = max(minimumResetEpoch, pending.rejectedMinimumResetEpoch ?? 0)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        // Recheck the durable payload even when replaying a pre-upgrade rejection.
        let payload = pending.payload
        let submitted = try await SleepSyncValueWork.run {
            try ReceiverBatchExpectation(payload: payload).sleepResetEpoch
        }
        try check()
        guard submitted == pending.manifest.baselineResetEpoch,
              ReceiverBatchExpectation.permitsSleepRecovery(floor: floor, submitted: submitted) else {
            throw SleepBaselineRejectionRecoveryError.invalidResetConflict
        }
        #endif
        // Avoid journaling a rejection that cannot be recovered.
        _ = try epochStore.pendingRecoveryReservation(after: floor)
        let rejected = pending.markingRejected(minimumResetEpoch: floor)
        revision.value = try await manifestStore.savePendingForSync(rejected, validate: check)
        try check()
        matching = try await matchingOutboxItems(rejected, in: outbox, validate: check)
        // Recheck durable capacity after the last suspension, before deleting anything.
        try epochStore.reserveEpochForRecovery(after: floor)
        for item in matching {
            try outbox.invalidateSleep(item, matching: rejected)
            #if !HEALTH_BRIDGE_MAILBOX_QA
            outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .rejected)
            #endif
        }
        try manifestStore.resetSynchronizationState()
    }

    @MainActor
    private static func matchingOutboxItems(
        _ pending: SleepSyncPendingTransition,
        in outbox: FileOutbox,
        validate: @MainActor () throws -> Void
    ) async throws -> [FileOutboxItem] {
        let items = try outbox.pendingItems()
        let bytes = try items.map { item -> Data? in
            guard item.id != pending.outboxItemID,
                  item.receiverIdentity == pending.receiverBindingID else { return nil }
            return try Data(contentsOf: item.fileURL)
        }
        let matching = try await SleepSyncValueWork.run {
            items.enumerated().compactMap { index, item in
                item.id == pending.outboxItemID || bytes[index] == pending.payload ? item : nil
            }
        }
        try validate()
        return matching
    }
}

struct SleepStorageOperationFailure: Error {
    let underlyingError: Error
}

@MainActor
func withSleepStorageOrigin<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch let cancellation as CancellationError {
        throw cancellation
    } catch {
        throw SleepStorageOperationFailure(underlyingError: error)
    }
}
#endif
