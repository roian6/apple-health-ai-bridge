import Foundation

public struct HealthBridgeBatchEncoder {
    private let encoder: JSONEncoder

    public init() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
    }

    public func encode(_ batch: HealthBridgeBatchV1) throws -> Data {
        try encoder.encode(batch)
    }
}

public enum HealthBridgeUTCFormatter {
    public static func string(from date: Date) -> String {
        string(from: date, using: makeFormatter())
    }

    static func string(from date: Date, using formatter: DateFormatter) -> String {
        let wholeSecondDate = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
        return formatter.string(from: wholeSecondDate)
    }

    static func makeFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter
    }

    public static func date(from string: String) -> Date? {
        makeFormatter().date(from: string)
    }
}


/// Only unleased, single-type results from one automatic Direct pass enter here.
/// The observer generation stays dirty until the sealed transaction is accepted.
struct DirectBatchPacker {
    static let maximumBytes = 4_000_000
    static let maximumRecords = 500

    struct File {
        let payload: Data
        let ledger: DirectUploadLedger
        let retirements: [String: Int]
        fileprivate let batch: HealthBridgeBatchV1
    }

    private(set) var files: [File] = []
    private(set) var count = 0
    let generation: String
    var byteLimit = maximumBytes
    var recordLimit = maximumRecords

    init(generation: String) {
        self.generation = generation
    }

    /// Preserve factory chunk and special-lane boundaries. A shared daily cursor
    /// belongs to the whole statistics query and can't be merged with another.
    mutating func append(
        _ bytes: Data, checkpoint: FileOutboxCursorCheckpoint?,
        generations: [String: Int], retirements: [String: Int]
    ) throws -> Bool {
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
        guard batch.schemaID == "health_bridge.batch.v1", batch.schemaVersion == "1.0.0",
              batch.sources == [HealthBridgeAppleHealthSource.phone],
              batch.healthTypes.count == 1, let type = batch.healthTypes.first?.typeCode,
              type == GenericQuantityCoveragePolicy.canonicalTypeCode(for: type),
              generations[type] != nil, let entry = HealthKitTypeCatalog.entry(for: type),
              entry.objectKind == .quantity, !entry.usesDedicatedSyncLane,
              !NutritionCompatibility.containsNutrition(batch), batch.deletedRecords.isEmpty,
              batch.workouts.isEmpty, batch.sleepSessions.isEmpty,
              checkpoint?.coreLaneUploadProof == nil, checkpoint?.workoutHistoryStart == nil,
              batch.samples.allSatisfy({ $0.typeCode == type && $0.metadata["sample_kind"] != "daily_aggregate" }),
              !batch.sync.cursors.contains(where: { $0.cursorKind == DailyActivityAggregateSyncPolicy.cursorKind }),
              batch.samples.count <= recordLimit, bytes.count <= byteLimit else { return false }
        let ledger = try DirectUploadLedger(
            batches: [batch], generation: generation, generations: generations,
            checkpoints: [checkpoint].compactMap { $0 }
        )
        guard Set(retirements.keys).isSubset(of: [type]),
              !files.contains(where: { $0.ledger.types.contains(type) }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        count += 1
        // Keep probes separate so a background lease can reserve changed-data slots.
        if let index = files.lastIndex(where: { $0.ledger.probe == ledger.probe }) {
            let previous = files[index]
            let first = previous.batch
            if first.samples.count + batch.samples.count <= recordLimit,
               previous.ledger.isIndependent(of: ledger) {
                let combined = HealthBridgeBatchV1(
                    generatedAt: max(first.generatedAt, batch.generatedAt),
                    exportWindow: Self.enclosing(first.exportWindow, batch.exportWindow),
                    sources: first.sources, healthTypes: first.healthTypes + batch.healthTypes,
                    samples: first.samples + batch.samples, workouts: [], sleepSessions: [], deletedRecords: [],
                    sync: HealthBridgeSyncContext(
                        syncWindow: Self.enclosing(first.sync.syncWindow, batch.sync.syncWindow),
                        cursors: first.sync.cursors + batch.sync.cursors
                    )
                )
                let encoded = try HealthBridgeBatchEncoder().encode(combined)
                if encoded.count <= byteLimit {
                    files[index] = File(
                        payload: encoded, ledger: previous.ledger.merging(ledger),
                        retirements: previous.retirements.merging(retirements) { current, _ in current },
                        batch: combined
                    )
                    return true
                }
            }
        }
        files.append(File(payload: bytes, ledger: ledger, retirements: retirements, batch: batch))
        return true
    }

    /// Split a factory chunk only before enqueue. Keep the same observation
    /// order, restrict evidence to that piece and give only the last piece
    /// the ordinary cursor. Enqueue all pieces as one required sequence.
    static func encodeRawQuantity(_ batch: HealthBridgeBatchV1, byteLimit: Int = BatchPayloadLimit.direct) throws -> [Data] {
        let encoder = HealthBridgeBatchEncoder()
        let total = batch.samples.count + batch.deletedRecords.count
        let target = min(byteLimit, maximumBytes)
        if total <= maximumRecords {
            let bytes = try encoder.encode(batch)
            if bytes.count <= (total <= 1 ? byteLimit : target) { return [bytes] }
        }
        guard total > 1, batch.healthTypes.count == 1, batch.sleepSessions.isEmpty, batch.workouts.isEmpty,
              let cursor = batch.sync.cursors.first(where: { $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) })
        else { throw BatchSizeError.indivisiblePayloadTooLarge }
        let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
        guard observation.statisticsWindow == nil else { throw BatchSizeError.indivisiblePayloadTooLarge }
        let order = DailyProjectionObservationOrder(namespace: observation.namespace, sequence: observation.sequence)
        var intervals = Dictionary(observation.rawIntervals.map { ($0.clientRecordID, $0) },
                                   uniquingKeysWith: { first, _ in first })
        if observation.typeCode == "steps" {
            // The Receiver ordinarily pairs a legacy day tombstone with raw
            // Steps in the same file. A split can separate them. Carry a
            // matching interval explicitly, retaining suppressed-only days.
            var days = Set(batch.deletedRecords.map(\.clientRecordID).filter { $0.hasPrefix("hk-steps-") })
            for sample in batch.samples {
                if days.isEmpty { break }
                let day = StepCountSyncBatchFactory.legacyDailyStepRecordID(utcStart: sample.startTime)
                if days.remove(day) != nil, intervals[day] == nil {
                    intervals[day] = .init(clientRecordID: day, startTime: sample.startTime, endTime: sample.endTime)
                }
            }
        }

        // Bound record ranges before encoding, including tombstone-only pages.
        // Subdivide a page further only if its canonical JSON exceeds the budget.
        var payloads: [Data] = []
        let count = batch.samples.count
        func append(_ range: Range<Int>) throws {
            let samples = batch.samples[min(range.lowerBound, count)..<min(range.upperBound, count)]
            let deletions = batch.deletedRecords[max(0, range.lowerBound - count)..<max(0, range.upperBound - count)]
            let ids = Set(samples.map(\.clientRecordID) + deletions.map(\.clientRecordID))
            let part = HealthBridgeBatchV1(
                generatedAt: batch.generatedAt, exportWindow: batch.exportWindow, sources: batch.sources,
                healthTypes: batch.healthTypes, samples: Array(samples), workouts: [], sleepSessions: [],
                deletedRecords: Array(deletions), sync: HealthBridgeSyncContext(
                    syncWindow: batch.sync.syncWindow,
                    cursors: range.upperBound == total ? batch.sync.cursors.filter { $0 != cursor } : []
                )
            )
            let evidence = DailyProjectionObservation(
                order: order, typeCode: observation.typeCode,
                rawIntervals: ids.sorted().compactMap { intervals[$0] }
            )
            let bytes = try encoder.encode(evidence.appending(to: part))
            if bytes.count <= (range.count == 1 ? byteLimit : target) {
                payloads.append(bytes)
                return
            }
            guard range.count > 1 else { throw BatchSizeError.indivisiblePayloadTooLarge }
            let middle = range.lowerBound + range.count / 2
            try append(range.lowerBound..<middle)
            try append(middle..<range.upperBound)
        }
        for start in stride(from: 0, to: total, by: maximumRecords) {
            try append(start..<min(start + maximumRecords, total))
        }
        return payloads
    }

    // Factory clocks are fixed-width UTC. Never widen a member observation.
    private static func enclosing(_ left: HealthBridgeTimeWindow, _ right: HealthBridgeTimeWindow) -> HealthBridgeTimeWindow {
        HealthBridgeTimeWindow(startTime: min(left.startTime, right.startTime), endTime: max(left.endTime, right.endTime))
    }
}

extension DirectUploadLedger {
    func validate(payloads: [Data]) throws {
        let batches = try payloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        var generations: [String: Int] = [:]
        for member in members {
            if let generation = member.generation { generations[member.type] = generation }
        }
        let actual = try Self(batches: batches, generation: connection, generations: generations, checkpoints: checkpoints)
        // A pack can order members differently from the canonical type list.
        var remaining = actual.members
        for member in members {
            guard let index = remaining.firstIndex(where: {
                $0 == member || (batches.count == 1 && members.count > 1 &&
                    $0.type == member.type && $0.generation == member.generation && $0.coverage == member.coverage
                    && $0.window.startTime <= member.window.startTime && $0.window.endTime >= member.window.endTime)
            }) else {
                throw FileOutboxCursorCheckpointError.checkpointMismatch
            }
            remaining.remove(at: index)
        }
        guard remaining.isEmpty, keys == actual.keys, probe == actual.probe,
              let last = batches.last else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
        try validateCheckpoints(in: last)
    }

    // A factory sequence may have already retired earlier pieces. Its
    // ordered digests bind each piece to the original validated sequence.
    func validatePiece(_ bytes: Data, last: Bool) throws {
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
        let generations = Dictionary(members.compactMap { member in
            member.generation.map { (member.type, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let actual = try Self(batches: [batch], generation: connection, generations: generations, checkpoints: [])
        guard actual.keys.isSubset(of: keys), actual.members.allSatisfy(members.contains) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        if last { try validateCheckpoints(in: batch) }
    }

    private func validateCheckpoints(in last: HealthBridgeBatchV1) throws {
        for checkpoint in checkpoints {
            // Dedicated automatic fallbacks share a wire anchor, never foreground progress.
            var kind = checkpoint.cursorKind
            if let type = types.first, types.count == 1,
               kind == GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type) {
                if type == "steps" { kind = StepCountSyncBatchFactory.anchoredCursorKind }
                if type == "workout" { kind = WorkoutSyncBatchFactory.anchoredCursorKind }
            }
            guard last.sync.cursors.contains(where: {
                $0.sourceKey == checkpoint.sourceKey && $0.cursorKind == kind && $0.cursorValue == checkpoint.cursorValue
            }) else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
        }
    }

    init(batches: [HealthBridgeBatchV1], generation: String, generations: [String: Int],
         checkpoints: [FileOutboxCursorCheckpoint]) throws {
        var members: [Member] = []
        var keys = Set<String>()
        var probe = true
        for batch in batches {
            guard batch.schemaID == "health_bridge.batch.v1", batch.schemaVersion == "1.0.0",
                  let source = batch.sources.first, batch.sources.count == 1, !batch.healthTypes.isEmpty,
                  batch.deletedRecords.allSatisfy({ $0.sourceKey == source.sourceKey }),
                  batch.workouts.allSatisfy({ $0.sourceKey == source.sourceKey }),
                  batch.sleepSessions.allSatisfy({ $0.sourceKey == source.sourceKey }),
                  batch.sync.cursors.allSatisfy({ $0.sourceKey == source.sourceKey }),
                  batch.samples.allSatisfy({ $0.sourceKey == source.sourceKey }),
                  Set(batch.sync.cursors.map(\.cursorKind)).count == batch.sync.cursors.count else {
                throw FileOutboxCursorCheckpointError.checkpointMismatch
            }
            let types = GenericQuantityCoveragePolicy.canonicalTypeCodes(for: batch.healthTypes.map(\.typeCode))
            guard types.count == batch.healthTypes.count,
                  batch.samples.allSatisfy({ types.contains(GenericQuantityCoveragePolicy.canonicalTypeCode(for: $0.typeCode)) }),
                  batch.deletedRecords.isEmpty || types.count == 1,
                  batch.workouts.isEmpty || types == ["workout"],
                  batch.sleepSessions.isEmpty || types == ["sleep_analysis"] else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
            var windows: [String: HealthBridgeTimeWindow] = [:]
            for cursor in batch.sync.cursors {
                keys.insert("cursor:" + cursor.cursorKind)
                if cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
                    let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
                    guard types.contains(observation.typeCode),
                          cursor.cursorKind == DailyProjectionObservation.cursorPrefix + observation.typeCode else {
                        throw FileOutboxCursorCheckpointError.checkpointMismatch
                    }
                    windows[observation.typeCode] = observation.statisticsWindow
                }
            }
            for type in types {
                keys.insert("type:" + type)
                members.append(Member(type: type, generation: generations[type], window: batch.sync.syncWindow,
                                      coverage: windows[type]))
            }
            for id in batch.samples.map(\.clientRecordID) + batch.deletedRecords.map(\.clientRecordID) {
                keys.insert(Self.recordKey(id))
            }
            if windows.isEmpty || !batch.samples.isEmpty || !batch.deletedRecords.isEmpty
                || !batch.sleepSessions.isEmpty || !batch.workouts.isEmpty { probe = false }
        }
        for checkpoint in checkpoints { keys.insert("cursor:" + checkpoint.cursorKind) }
        self.init(connection: generation, members: members, keys: keys, checkpoints: checkpoints, probe: probe)
    }
}
