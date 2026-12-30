import Foundation

public struct DailyStepCount: Equatable, Sendable {
    public let dayStart: Date
    public let dayEnd: Date
    public let count: Double

    public init(dayStart: Date, dayEnd: Date, count: Double) {
        self.dayStart = dayStart
        self.dayEnd = dayEnd
        self.count = count
    }
}

public struct HealthKitStepSampleSummary: Equatable, Sendable {
    public let uuid: UUID
    public let start: Date
    public let end: Date
    public let count: Double
    public let provenance: HealthKitSampleProvenance?

    public init(
        uuid: UUID,
        start: Date,
        end: Date,
        count: Double,
        provenance: HealthKitSampleProvenance? = nil
    ) {
        self.uuid = uuid
        self.start = start
        self.end = end
        self.count = count
        self.provenance = provenance
    }
}

public struct HealthKitDeletedStepSample: Equatable, Sendable {
    public let uuid: UUID
    public let deletedAt: Date

    public init(uuid: UUID, deletedAt: Date) {
        self.uuid = uuid
        self.deletedAt = deletedAt
    }
}

public struct HealthKitAnchoredStepChanges: Equatable, Sendable {
    public let stepSamples: [HealthKitStepSampleSummary]
    public let deletedStepSamples: [HealthKitDeletedStepSample]
    public let anchorCursorValue: String
    public let windowStart: Date
    public let windowEnd: Date

    public init(
        stepSamples: [HealthKitStepSampleSummary],
        deletedStepSamples: [HealthKitDeletedStepSample],
        anchorCursorValue: String,
        windowStart: Date,
        windowEnd: Date
    ) {
        self.stepSamples = stepSamples
        self.deletedStepSamples = deletedStepSamples
        self.anchorCursorValue = anchorCursorValue
        self.windowStart = windowStart
        self.windowEnd = windowEnd
    }
}

public struct AnchoredStepQueryPlan: Equatable, Sendable {
    public let queryStart: Date?
    public let bootstrapStartToPersist: Date?

    public init(queryStart: Date?, bootstrapStartToPersist: Date?) {
        self.queryStart = queryStart
        self.bootstrapStartToPersist = bootstrapStartToPersist
    }
}

public enum HealthKitAnchoredCursorPolicy {
    public static func hasUsableCursorValue(_ cursorValue: String?) -> Bool {
        guard let cursorValue else { return false }
        return !cursorValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func hasAdvanced(from previousValue: String?, to currentValue: String) -> Bool {
        previousValue != currentValue
    }
}

public enum AnchoredStepSyncPolicy {
    public static let bootstrapLookbackDays = 7
    public static let bootstrapStartCursorKind = "anchored_step_bootstrap_start"

    public static func queryPlan(
        anchorCursorValue: String?,
        storedBootstrapStartValue: String?,
        bootstrapLookbackDays: Int = AnchoredStepSyncPolicy.bootstrapLookbackDays,
        clampStoredBootstrapToLookback: Bool = false,
        now: Date,
        calendar: Calendar
    ) -> AnchoredStepQueryPlan {
        if HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue) {
            return AnchoredStepQueryPlan(queryStart: nil, bootstrapStartToPersist: nil)
        }

        let lookbackDays = max(1, bootstrapLookbackDays)
        let startOfToday = calendar.startOfDay(for: now)
        let boundedBootstrapStart = calendar.date(
            byAdding: .day,
            value: -lookbackDays,
            to: startOfToday
        ) ?? now.addingTimeInterval(TimeInterval(-lookbackDays * 24 * 60 * 60))

        if let storedBootstrapStart = storedBootstrapStartValue.flatMap(HealthBridgeUTCFormatter.date(from:)) {
            let queryStart = clampStoredBootstrapToLookback
                ? max(storedBootstrapStart, boundedBootstrapStart)
                : storedBootstrapStart
            return AnchoredStepQueryPlan(
                queryStart: queryStart,
                bootstrapStartToPersist: queryStart
            )
        }

        return AnchoredStepQueryPlan(
            queryStart: boundedBootstrapStart,
            bootstrapStartToPersist: boundedBootstrapStart
        )
    }
}

public enum ForegroundSyncWindowPolicy {
    public static func hasUsableCursorValue(_ cursorValue: String?, before end: Date) -> Bool {
        guard let cursorValue,
              let cursorDate = HealthBridgeUTCFormatter.date(from: cursorValue)
        else {
            return false
        }
        return cursorDate < end
    }

    public static func windowStart(
        fallbackStart: Date,
        end: Date,
        cursorValue: String?,
        replayOverlapDays: Int,
        alignToStartOfDay: Bool,
        calendar: Calendar
    ) -> Date {
        guard
            let cursorValue,
            let cursorDate = HealthBridgeUTCFormatter.date(from: cursorValue),
            cursorDate < end
        else {
            return fallbackStart
        }

        let overlapSeconds = TimeInterval(max(0, replayOverlapDays) * 24 * 60 * 60)
        let replayStart = cursorDate.addingTimeInterval(-overlapSeconds)
        let alignedReplayStart = alignToStartOfDay ? calendar.startOfDay(for: replayStart) : replayStart
        return alignedReplayStart
    }
}

public enum ForegroundSyncUploadPolicy {
    public static func shouldUpload(_ batch: HealthBridgeBatchV1) -> Bool {
        !batch.samples.isEmpty
            || !batch.workouts.isEmpty
            || !batch.sleepSessions.isEmpty
            || !batch.deletedRecords.isEmpty
            || !batch.sync.cursors.isEmpty
    }
}

public enum CoreLaneSyncCursorPolicy {
    public static func effectiveCursorValue(storedCursorValue: String?, hasUploadedRecords: Bool) -> String? {
        guard hasUploadedRecords else { return nil }
        return storedCursorValue
    }

    public static func shouldPersistCursor(uploadedRecords: Bool, hasUploadedRecords: Bool) -> Bool {
        uploadedRecords || hasUploadedRecords
    }
}

public enum StepCountSyncBatchFactory {
    public static let foregroundDailyCursorKind = "foreground_daily_steps_sync"
    public static let anchoredCursorKind = "anchored_step_sync"

    public static func makeDailyStepBatch(
        counts: [DailyStepCount],
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )
        let samples = counts
            .filter { $0.count > 0 }
            .sorted { $0.dayStart < $1.dayStart }
            .map { count in
                HealthBridgeSample(
                    clientRecordID: legacyDailyStepRecordID(for: count.dayStart),
                    sourceKey: source.sourceKey,
                    typeCode: HealthBridgeHealthType.steps.typeCode,
                    startTime: HealthBridgeUTCFormatter.string(from: count.dayStart),
                    endTime: HealthBridgeUTCFormatter.string(from: count.dayEnd),
                    value: count.count,
                    unit: HealthBridgeHealthType.steps.defaultUnit,
                    metadata: [
                        "aggregation": "daily_sum",
                        "healthkit_query": "HKStatisticsCollectionQuery",
                    ]
                )
            }

        return HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.steps],
            samples: samples,
            workouts: [],
            sleepSessions: [],
            deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: foregroundDailyCursorKind,
                        cursorValue: HealthBridgeUTCFormatter.string(from: windowEnd)
                    )
                ]
            )
        )
    }

    public static func makeAnchoredStepBatch(
        changes: HealthKitAnchoredStepChanges,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        makeAnchoredStepBatch(
            stepSamples: changes.stepSamples,
            deletedStepSamples: changes.deletedStepSamples,
            anchorCursorValue: changes.anchorCursorValue,
            windowStart: changes.windowStart,
            windowEnd: changes.windowEnd,
            generatedAt: generatedAt
        )
    }

    public static func makeAnchoredStepBatch(
        stepSamples: [HealthKitStepSampleSummary],
        deletedStepSamples: [HealthKitDeletedStepSample],
        anchorCursorValue: String,
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )
        let formatter = HealthBridgeUTCFormatter.makeFormatter()
        let validStepSamples = stepSamples
            .filter { $0.count > 0 && $0.start <= $0.end }
        var sampleRecords = validStepSamples
            .sorted { lhs, rhs in
                if lhs.start == rhs.start {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.start < rhs.start
            }
            .map { sample in
                var metadata = [
                    "aggregation": "sum",
                    "healthkit_query": "HKAnchoredObjectQuery",
                    "sample_kind": "raw_quantity",
                ]
                if let provenance = sample.provenance {
                    metadata.merge(provenance.metadata) { current, _ in current }
                }
                return HealthBridgeSample(
                    clientRecordID: stepSampleClientRecordID(for: sample.uuid),
                    sourceKey: source.sourceKey,
                    typeCode: HealthBridgeHealthType.steps.typeCode,
                    startTime: HealthBridgeUTCFormatter.string(from: sample.start, using: formatter),
                    endTime: HealthBridgeUTCFormatter.string(from: sample.end, using: formatter),
                    value: sample.count,
                    unit: HealthBridgeHealthType.steps.defaultUnit,
                    metadata: metadata
                )
            }
        let deletedRawRecords = deletedStepSamples
            .sorted { lhs, rhs in
                if lhs.deletedAt == rhs.deletedAt {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.deletedAt < rhs.deletedAt
            }
            .map { deletedSample in
                HealthBridgeDeletedRecord(
                    recordFamily: "sample",
                    sourceKey: source.sourceKey,
                    clientRecordID: stepSampleClientRecordID(for: deletedSample.uuid),
                    deletedAt: HealthBridgeUTCFormatter.string(from: deletedSample.deletedAt, using: formatter)
                )
            }
        let touchedDays = Set(sampleRecords.map { legacyDailyStepRecordID(utcStart: $0.startTime) })
        let intervals = removeDeletedSamples(from: &sampleRecords, deletions: deletedRawRecords)
        let legacyAggregateTombstones = touchedDays.sorted().map {
            HealthBridgeDeletedRecord(
                recordFamily: "sample", sourceKey: source.sourceKey, clientRecordID: $0,
                deletedAt: HealthBridgeUTCFormatter.string(from: generatedAt, using: formatter)
            )
        }

        var batch = HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.steps],
            samples: sampleRecords,
            workouts: [],
            sleepSessions: [],
            deletedRecords: deletedRawRecords + legacyAggregateTombstones,
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: anchoredCursorKind,
                        cursorValue: anchorCursorValue
                    )
                ]
            )
        )
        batch.supersededSampleIntervals = intervals
        return batch
    }

    static func legacyDailyStepRecordID(for date: Date) -> String {
        legacyDailyStepRecordID(utcStart: HealthBridgeUTCFormatter.string(from: date))
    }

    // Use the same UTC day as the Receiver's raw Steps pairing rule.
    static func legacyDailyStepRecordID(utcStart: String) -> String {
        "hk-steps-" + utcStart.prefix(10).replacingOccurrences(of: "-", with: "")
    }

    private static func stepSampleClientRecordID(for uuid: UUID) -> String {
        "hk-step-sample-\(uuid.uuidString.lowercased())"
    }
}

public enum HealthBridgeAppleHealthSource {
    public static let legacyPhoneSourceKey = "apple_health.phone"

    public static func phone(sourceKey: String) -> HealthBridgeSource {
        HealthBridgeSource(
            sourceKey: sourceKey,
            name: "Apple Health on iPhone",
            kind: .phone,
            bundleID: HealthBridgeAppIdentity.bundleIdentifier,
            deviceModel: "iPhone"
        )
    }

    public static let phone = phone(sourceKey: legacyPhoneSourceKey)
}

public struct HealthKitWorkoutSummary: Equatable, Sendable {
    public let uuid: UUID
    public let workoutType: String
    public let start: Date
    public let end: Date
    public let durationSeconds: Int
    public let activeEnergyKcal: Double?
    public let distanceMeters: Double?

    public init(
        uuid: UUID,
        workoutType: String,
        start: Date,
        end: Date,
        durationSeconds: Int,
        activeEnergyKcal: Double?,
        distanceMeters: Double?
    ) {
        self.uuid = uuid
        self.workoutType = workoutType
        self.start = start
        self.end = end
        self.durationSeconds = durationSeconds
        self.activeEnergyKcal = activeEnergyKcal
        self.distanceMeters = distanceMeters
    }
}

/// Local projection only. No batch encoding, transport or authorization changes.
struct WorkoutHeartRate: Equatable, Sendable {
    let workout: HealthBridgeWorkout
    let observedAt: String
    let minimum: Double?
    let average: Double?
    let maximum: Double?

    init?(
        summary: HealthKitWorkoutSummary, observedAt: Date,
        minimum: Double?, average: Double?, maximum: Double?
    ) {
        let values = [minimum, average, maximum].compactMap { $0 }
        guard summary.end <= observedAt, !values.isEmpty,
              values.allSatisfy({ $0.isFinite && $0 > 0 }), values == values.sorted() else { return nil }
        // Reuse the ordinary summary's identity, interval rounding and optional totals.
        let batch = WorkoutSyncBatchFactory.makeWorkoutBatch(
            workouts: [summary], windowStart: summary.start, windowEnd: summary.end,
            generatedAt: observedAt
        )
        guard let row = batch.workouts.first, row.durationSeconds > 0 else { return nil }
        self.workout = row
        self.observedAt = batch.generatedAt
        self.minimum = minimum
        self.average = average
        self.maximum = maximum
    }
}

public struct HealthKitDeletedWorkout: Equatable, Sendable {
    public let uuid: UUID
    public let deletedAt: Date

    public init(uuid: UUID, deletedAt: Date) {
        self.uuid = uuid
        self.deletedAt = deletedAt
    }
}

public struct HealthKitSleepStageSummary: Equatable, Sendable {
    public let stage: String
    public let start: Date
    public let end: Date

    public init(stage: String, start: Date, end: Date) {
        self.stage = stage
        self.start = start
        self.end = end
    }
}

public struct HealthKitSleepSessionSummary: Equatable, Sendable {
    public let uuid: UUID
    public let start: Date
    public let end: Date
    public let stageIntervals: [HealthKitSleepStageSummary]

    public init(
        uuid: UUID,
        start: Date,
        end: Date,
        stageIntervals: [HealthKitSleepStageSummary]
    ) {
        self.uuid = uuid
        self.start = start
        self.end = end
        self.stageIntervals = stageIntervals
    }
}

public struct HealthKitSleepChildSample: Codable, Equatable, Sendable {
    public let uuid: UUID
    public let stage: String
    public let start: Date
    public let end: Date

    public init(uuid: UUID, stage: String, start: Date, end: Date) {
        self.uuid = uuid
        self.stage = stage
        self.start = start
        self.end = end
    }
}

public struct HealthKitDeletedSleepSample: Equatable, Sendable {
    public let uuid: UUID
    public let deletedAt: Date

    public init(uuid: UUID, deletedAt: Date) {
        self.uuid = uuid
        self.deletedAt = deletedAt
    }
}

public struct HealthKitAnchoredSleepChanges: Equatable, Sendable {
    public let addedSamples: [HealthKitSleepChildSample]
    public let deletedSamples: [HealthKitDeletedSleepSample]
    public let anchorCursorValue: String
    public let receivedAt: Date
    public let mayHaveMoreChanges: Bool

    public init(
        addedSamples: [HealthKitSleepChildSample],
        deletedSamples: [HealthKitDeletedSleepSample],
        anchorCursorValue: String,
        receivedAt: Date,
        mayHaveMoreChanges: Bool = false
    ) {
        self.mayHaveMoreChanges = mayHaveMoreChanges
        self.addedSamples = addedSamples
        self.deletedSamples = deletedSamples
        self.anchorCursorValue = anchorCursorValue
        self.receivedAt = receivedAt
    }
}

public struct SleepSyncManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let receiverSettingsGeneration: String
    public let historyDepth: HealthHistoryDepth
    public let historyStartDate: Date?
    public let sourceKey: String?
    public let baselineResetEpoch: UInt64?
    public let identityNamespace: UUID
    public let nextRevisionSequence: UInt64
    public let anchorCursorValue: String?
    public let activeChildSamples: [HealthKitSleepChildSample]
    public let publishedSessions: [HealthBridgeSleepSession]
    public let baselineResetPending: Bool?

    public init(
        schemaVersion: Int = 6,
        receiverSettingsGeneration: String,
        historyDepth: HealthHistoryDepth,
        historyStartDate: Date?,
        sourceKey: String? = nil,
        baselineResetEpoch: UInt64? = nil,
        identityNamespace: UUID,
        nextRevisionSequence: UInt64,
        anchorCursorValue: String?,
        activeChildSamples: [HealthKitSleepChildSample],
        publishedSessions: [HealthBridgeSleepSession],
        baselineResetPending: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.receiverSettingsGeneration = receiverSettingsGeneration
        self.historyDepth = historyDepth.sanitized
        self.historyStartDate = historyStartDate
        self.sourceKey = sourceKey
        self.baselineResetEpoch = baselineResetEpoch
        self.identityNamespace = identityNamespace
        self.nextRevisionSequence = nextRevisionSequence
        self.anchorCursorValue = anchorCursorValue
        self.activeChildSamples = activeChildSamples
        self.publishedSessions = publishedSessions
        self.baselineResetPending = baselineResetPending
    }
}

// The pending journal and the Receiver keep their original encodings. Only
// committed local publications can refer to positions in this same snapshot.
extension SleepSyncManifest {
    private struct Publication: Codable {
        let clientRecordID: String
        let sourceKey: String
        let startTime: String
        let endTime: String
        let children: [Int]

        func session(using stages: [HealthBridgeSleepStageInterval]) throws -> HealthBridgeSleepSession {
            let intervals = try children.map { index in
                guard stages.indices.contains(index) else { throw CocoaError(.fileReadCorruptFile) }
                return stages[index]
            }
            return .init(clientRecordID: clientRecordID, sourceKey: sourceKey,
                         startTime: startTime, endTime: endTime, stageIntervals: intervals)
        }
    }

    private static func stages(_ children: [HealthKitSleepChildSample]) -> [HealthBridgeSleepStageInterval] {
        let formatter = HealthBridgeUTCFormatter.makeFormatter()
        return children.map {
            .init(stage: $0.stage, startTime: HealthBridgeUTCFormatter.string(from: $0.start, using: formatter),
                  endTime: HealthBridgeUTCFormatter.string(from: $0.end, using: formatter))
        }
    }

    struct Archive: Codable {
        let manifest: SleepSyncManifest
        let isLegacy: Bool
        fileprivate enum Format: String, CodingKey { case sessionIndexVersion, extraStages }

        init(_ manifest: SleepSyncManifest) {
            self.manifest = manifest
            isLegacy = false
        }

        init(from decoder: Decoder) throws {
            let format = try decoder.container(keyedBy: Format.self)
            isLegacy = !format.contains(.sessionIndexVersion)
            manifest = try SleepSyncManifest(from: decoder)
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(manifest.schemaVersion, forKey: .schemaVersion)
            try fields.encode(manifest.receiverSettingsGeneration, forKey: .receiverSettingsGeneration)
            try fields.encode(manifest.historyDepth, forKey: .historyDepth)
            try fields.encodeIfPresent(manifest.historyStartDate, forKey: .historyStartDate)
            try fields.encodeIfPresent(manifest.sourceKey, forKey: .sourceKey)
            try fields.encodeIfPresent(manifest.baselineResetEpoch, forKey: .baselineResetEpoch)
            try fields.encode(manifest.identityNamespace, forKey: .identityNamespace)
            try fields.encode(manifest.nextRevisionSequence, forKey: .nextRevisionSequence)
            try fields.encodeIfPresent(manifest.anchorCursorValue, forKey: .anchorCursorValue)
            try fields.encode(manifest.activeChildSamples, forKey: .activeChildSamples)
            try fields.encodeIfPresent(manifest.baselineResetPending, forKey: .baselineResetPending)

            // Preserve exact strings (including noncanonical legacy timestamps),
            // duplicate intervals and ordering. Unmatched publications may outlive
            // their children through a history change, until their tombstones ACK.
            struct Shape: Hashable {
                let stage: Data
                let start: Data
                let end: Data
                init(_ value: HealthBridgeSleepStageInterval) {
                    stage = Data(value.stage.utf8)
                    start = Data(value.startTime.utf8)
                    end = Data(value.endTime.utf8)
                }
            }
            var positions: [Shape: Int] = [:]
            for (index, stage) in stages(manifest.activeChildSamples).enumerated() {
                positions[Shape(stage)] = index
            }
            var extra: [HealthBridgeSleepStageInterval] = []
            let publications = manifest.publishedSessions.map { session in
                let indexes = session.stageIntervals.map { stage in
                    let shape = Shape(stage)
                    if let index = positions[shape] { return index }
                    let index = manifest.activeChildSamples.count + extra.count
                    positions[shape] = index
                    extra.append(stage)
                    return index
                }
                return Publication(clientRecordID: session.clientRecordID, sourceKey: session.sourceKey,
                                   startTime: session.startTime, endTime: session.endTime, children: indexes)
            }
            try fields.encode(publications, forKey: .publishedSessions)
            var format = encoder.container(keyedBy: Format.self)
            try format.encode(1, forKey: .sessionIndexVersion)
            try format.encode(extra, forKey: .extraStages)
        }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try fields.decode(Int.self, forKey: .schemaVersion)
        receiverSettingsGeneration = try fields.decode(String.self, forKey: .receiverSettingsGeneration)
        historyDepth = try fields.decode(HealthHistoryDepth.self, forKey: .historyDepth)
        historyStartDate = try fields.decodeIfPresent(Date.self, forKey: .historyStartDate)
        sourceKey = try fields.decodeIfPresent(String.self, forKey: .sourceKey)
        baselineResetEpoch = try fields.decodeIfPresent(UInt64.self, forKey: .baselineResetEpoch)
        identityNamespace = try fields.decode(UUID.self, forKey: .identityNamespace)
        nextRevisionSequence = try fields.decode(UInt64.self, forKey: .nextRevisionSequence)
        anchorCursorValue = try fields.decodeIfPresent(String.self, forKey: .anchorCursorValue)
        activeChildSamples = try fields.decode([HealthKitSleepChildSample].self, forKey: .activeChildSamples)
        baselineResetPending = try fields.decodeIfPresent(Bool.self, forKey: .baselineResetPending)
        let format = try decoder.container(keyedBy: Archive.Format.self)
        if format.contains(.sessionIndexVersion) {
            guard try format.decode(Int.self, forKey: .sessionIndexVersion) == 1 else { throw CocoaError(.fileReadCorruptFile) }
            let stages = try Self.stages(activeChildSamples) + format.decode([HealthBridgeSleepStageInterval].self, forKey: .extraStages)
            publishedSessions = try fields.decode([Publication].self, forKey: .publishedSessions).map { try $0.session(using: stages) }
        } else {
            publishedSessions = try fields.decode([HealthBridgeSleepSession].self, forKey: .publishedSessions)
        }
    }
}

public struct AnchoredSleepSyncTransition: Equatable, Sendable {
    public let batch: HealthBridgeBatchV1
    public let manifest: SleepSyncManifest

    public init(batch: HealthBridgeBatchV1, manifest: SleepSyncManifest) {
        self.batch = batch
        self.manifest = manifest
    }
}

public struct AnchoredSleepManifestPlan: Equatable, Sendable {
    public let previousManifest: SleepSyncManifest?
    public let anchorCursorValue: String?
    public let historyStartDate: Date?
    public let forceRepublishAll: Bool

    public init(
        previousManifest: SleepSyncManifest?,
        anchorCursorValue: String?,
        historyStartDate: Date?,
        forceRepublishAll: Bool
    ) {
        self.previousManifest = previousManifest
        self.anchorCursorValue = anchorCursorValue
        self.historyStartDate = historyStartDate
        self.forceRepublishAll = forceRepublishAll
    }
}

public struct AnchoredSleepSyncPreparation: Equatable, Sendable {
    public let transition: AnchoredSleepSyncTransition
    public let payload: Data
}

public struct AnchoredSleepSyncPreparer: Sendable {
    private let beforePreparation: @Sendable () -> Void

    public init() {
        self.beforePreparation = {}
    }

    init(beforePreparation: @escaping @Sendable () -> Void) {
        self.beforePreparation = beforePreparation
    }

    public func prepare(
        plan: AnchoredSleepManifestPlan,
        changes: HealthKitAnchoredSleepChanges,
        receiverSettingsGeneration: String,
        historyDepth: HealthHistoryDepth,
        generatedAt: Date,
        mailbox: Bool = false
    ) async throws -> AnchoredSleepSyncPreparation? {
        try Task.checkCancellation()

        // Only immutable values cross this boundary; storage and delivery keep their owner.
        let work = Task.detached(priority: Task.currentPriority) { [beforePreparation] () throws -> AnchoredSleepSyncPreparation? in
            try Task.checkCancellation()
            beforePreparation()
            try Task.checkCancellation()

            guard let transition = SleepSyncBatchFactory.makeAnchoredSleepTransition(
                previousManifest: plan.previousManifest,
                changes: changes,
                receiverSettingsGeneration: receiverSettingsGeneration,
                historyDepth: historyDepth,
                historyStartDate: plan.historyStartDate,
                forceRepublishAll: plan.forceRepublishAll,
                generatedAt: generatedAt
            ) else {
                return nil
            }

            try Task.checkCancellation()
            let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
            try Task.checkCancellation()
            // One journal and ACK cover the reset, revisions, retirements
            // and anchor together. Never cut a transition into session slices.
            guard payload.count <= BatchPayloadLimit.bytes(mailbox: mailbox) else {
                throw BatchSizeError.sleepTransitionTooLarge
            }
            return AnchoredSleepSyncPreparation(transition: transition, payload: payload)
        }

        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            work.cancel()
        }
    }
}

public enum SleepSyncBatchFactory {
    public static let foregroundCursorKind = FileOutboxFinalizationRecord.foregroundSleepCursorKind
    public static let anchoredCursorKind = FileOutboxFinalizationRecord.anchoredSleepCursorKind
    public static let baselineResetCursorKind = FileOutboxFinalizationRecord.baselineResetSleepCursorKind
    private static let validSleepStages = Set(["in_bed", "awake", "core", "deep", "rem"])

    public static func requiresInstallationSourceMigration(
        manifest: SleepSyncManifest,
        pendingBatch: HealthBridgeBatchV1?,
        expectedSourceKey: String
    ) -> Bool {
        guard manifest.sourceKey == expectedSourceKey else { return true }
        guard manifest.publishedSessions.allSatisfy({
            $0.sourceKey == expectedSourceKey
        }) else { return true }
        guard let pendingBatch else { return false }
        guard pendingBatch.sources.allSatisfy({
            $0.sourceKey == expectedSourceKey
        }) else { return true }
        guard pendingBatch.sleepSessions.allSatisfy({
            $0.sourceKey == expectedSourceKey
        }) else { return true }
        guard pendingBatch.deletedRecords
            .filter({ $0.recordFamily == "sleep_session" })
            .allSatisfy({ $0.sourceKey == expectedSourceKey }) else { return true }
        return !pendingBatch.sync.cursors
            .filter({
                $0.cursorKind == anchoredCursorKind
                    || $0.cursorKind == baselineResetCursorKind
            })
            .allSatisfy({ $0.sourceKey == expectedSourceKey })
    }

    public static func makeManifestReservation(
        receiverSettingsGeneration: String,
        historyDepth: HealthHistoryDepth,
        historyStartDate: Date?,
        sourceKey: String = HealthBridgeAppleHealthSource.legacyPhoneSourceKey,
        baselineResetEpoch: UInt64 = 1,
        identityNamespace: UUID = UUID(),
        nextRevisionSequence: UInt64 = 1
    ) -> SleepSyncManifest {
        SleepSyncManifest(
            receiverSettingsGeneration: receiverSettingsGeneration,
            historyDepth: historyDepth,
            historyStartDate: historyStartDate,
            sourceKey: sourceKey,
            baselineResetEpoch: baselineResetEpoch,
            identityNamespace: identityNamespace,
            nextRevisionSequence: nextRevisionSequence,
            anchorCursorValue: nil,
            activeChildSamples: [],
            publishedSessions: []
        )
    }

    public static func manifestPlan(
        _ manifest: SleepSyncManifest?,
        receiverSettingsGeneration: String,
        historyDepth: HealthHistoryDepth,
        requestedHistoryStartDate: Date?
    ) -> AnchoredSleepManifestPlan {
        let sanitizedHistoryDepth = historyDepth.sanitized
        if manifest?.receiverSettingsGeneration == receiverSettingsGeneration,
           manifest?.historyDepth == sanitizedHistoryDepth {
            let baselineResetPending = manifest?.baselineResetPending == true
            return AnchoredSleepManifestPlan(
                previousManifest: manifest,
                anchorCursorValue: baselineResetPending ? nil : manifest?.anchorCursorValue,
                historyStartDate: manifest?.historyStartDate,
                forceRepublishAll: baselineResetPending
            )
        }
        guard let manifest else {
            return AnchoredSleepManifestPlan(
                previousManifest: nil,
                anchorCursorValue: nil,
                historyStartDate: requestedHistoryStartDate,
                forceRepublishAll: false
            )
        }
        let resetManifest = SleepSyncManifest(
            receiverSettingsGeneration: receiverSettingsGeneration,
            historyDepth: sanitizedHistoryDepth,
            historyStartDate: requestedHistoryStartDate,
            sourceKey: manifest.sourceKey,
            baselineResetEpoch: manifest.baselineResetEpoch,
            identityNamespace: manifest.identityNamespace,
            nextRevisionSequence: manifest.nextRevisionSequence,
            anchorCursorValue: nil,
            activeChildSamples: [],
            publishedSessions: manifest.publishedSessions
        )
        return AnchoredSleepManifestPlan(
            previousManifest: resetManifest,
            anchorCursorValue: nil,
            historyStartDate: requestedHistoryStartDate,
            forceRepublishAll: true
        )
    }

    public static func makeAnchoredSleepTransition(
        previousManifest: SleepSyncManifest?,
        changes: HealthKitAnchoredSleepChanges,
        receiverSettingsGeneration: String,
        historyDepth: HealthHistoryDepth,
        historyStartDate: Date?,
        forceRepublishAll: Bool = false,
        generatedAt: Date = Date(),
        newManifestNamespace: UUID = UUID()
    ) -> AnchoredSleepSyncTransition? {
        // This synchronous reconciliation owns its formatter; no shared mutable state.
        let dateFormatter = HealthBridgeUTCFormatter.makeFormatter()
        let formatDate = { (date: Date) in
            HealthBridgeUTCFormatter.string(from: date, using: dateFormatter)
        }
        // A child deleted in this observation cannot establish a new baseline.
        let deletedIDs = Set(changes.deletedSamples.map(\.uuid))
        let validAdditions = changes.addedSamples.filter {
            $0.start < $0.end && validSleepStages.contains($0.stage) && !deletedIDs.contains($0.uuid)
        }
        let manifestHasEstablishedState = previousManifest.map {
            $0.anchorCursorValue != nil
                || !$0.activeChildSamples.isEmpty
                || !$0.publishedSessions.isEmpty
        } ?? false
        let resolvedSourceKey = previousManifest?.sourceKey
            ?? HealthBridgeAppleHealthSource.legacyPhoneSourceKey
        let resolvedResetEpoch = previousManifest?.baselineResetEpoch ?? 1
        let resetCursorValue = "v2:\(resolvedResetEpoch)"
        let baselineResetRequired = forceRepublishAll || !manifestHasEstablishedState
        if baselineResetRequired && validAdditions.isEmpty {
            let identityNamespace = previousManifest?.identityNamespace ?? newManifestNamespace
            let resolvedHistoryDepth = previousManifest?.historyDepth ?? historyDepth.sanitized
            let resolvedHistoryStartDate = previousManifest?.historyStartDate ?? historyStartDate
            let source = HealthBridgeAppleHealthSource.phone(sourceKey: resolvedSourceKey)
            let windowStart = resolvedHistoryStartDate ?? changes.receivedAt
            let window = HealthBridgeTimeWindow(
                startTime: formatDate(windowStart),
                endTime: formatDate(changes.receivedAt)
            )
            let batch = HealthBridgeBatchV1(
                generatedAt: formatDate(generatedAt),
                exportWindow: window,
                sources: [source],
                healthTypes: [.sleepAnalysis],
                samples: [],
                workouts: [],
                sleepSessions: [],
                deletedRecords: [],
                sync: HealthBridgeSyncContext(
                    syncWindow: window,
                    cursors: [
                        HealthBridgeSyncCursor(
                            sourceKey: source.sourceKey,
                            cursorKind: anchoredCursorKind,
                            cursorValue: changes.anchorCursorValue
                        ),
                        HealthBridgeSyncCursor(
                            sourceKey: source.sourceKey,
                            cursorKind: baselineResetCursorKind,
                            cursorValue: resetCursorValue
                        ),
                    ]
                )
            )
            let manifest = SleepSyncManifest(
                receiverSettingsGeneration: receiverSettingsGeneration,
                historyDepth: resolvedHistoryDepth,
                historyStartDate: resolvedHistoryStartDate,
                sourceKey: resolvedSourceKey,
                baselineResetEpoch: resolvedResetEpoch,
                identityNamespace: identityNamespace,
                nextRevisionSequence: previousManifest?.nextRevisionSequence ?? 1,
                anchorCursorValue: changes.anchorCursorValue,
                activeChildSamples: previousManifest?.activeChildSamples ?? [],
                publishedSessions: previousManifest?.publishedSessions ?? [],
                baselineResetPending: true
            )
            return AnchoredSleepSyncTransition(batch: batch, manifest: manifest)
        }

        var activeSamplesByID = Dictionary(
            uniqueKeysWithValues: (previousManifest?.activeChildSamples ?? []).map {
                ($0.uuid, $0)
            }
        )
        for sample in validAdditions {
            activeSamplesByID[sample.uuid] = sample
        }
        for id in deletedIDs {
            activeSamplesByID.removeValue(forKey: id)
        }
        let activeSamples = activeSamplesByID.values.sorted(by: sleepChildSort)
        let groupedSessions = groupedSleepSessions(from: activeSamples)
        let previousPublished = previousManifest?.publishedSessions ?? []
        var unmatchedPrevious = previousPublished
        var nextSequence = previousManifest?.nextRevisionSequence ?? 1
        let identityNamespace = previousManifest?.identityNamespace ?? newManifestNamespace
        let resolvedHistoryDepth = previousManifest?.historyDepth ?? historyDepth.sanitized
        let resolvedHistoryStartDate = previousManifest?.historyStartDate ?? historyStartDate
        var currentPublished: [HealthBridgeSleepSession] = []
        var changedSessions: [HealthBridgeSleepSession] = []

        for groupedSession in groupedSessions {
            let shape = sleepSessionRecord(
                from: groupedSession,
                clientRecordID: "hk-sleep-shape",
                sourceKey: resolvedSourceKey,
                formatDate: formatDate
            )
            if let matchingIndex = unmatchedPrevious.firstIndex(where: {
                sameSleepSessionShape($0, shape)
            }) {
                let retained = unmatchedPrevious.remove(at: matchingIndex)
                currentPublished.append(retained)
                if forceRepublishAll {
                    changedSessions.append(retained)
                }
                continue
            }
            let revision = sleepSessionRecord(
                from: groupedSession,
                clientRecordID: sleepRevisionClientRecordID(
                    namespace: identityNamespace,
                    sequence: nextSequence
                ),
                sourceKey: resolvedSourceKey,
                formatDate: formatDate
            )
            nextSequence += 1
            currentPublished.append(revision)
            changedSessions.append(revision)
        }
        currentPublished.sort(by: sleepSessionRecordSort)
        changedSessions.sort(by: sleepSessionRecordSort)

        let source = HealthBridgeAppleHealthSource.phone(sourceKey: resolvedSourceKey)
        let deletedRecords = unmatchedPrevious
            .sorted { $0.clientRecordID < $1.clientRecordID }
            .map {
                HealthBridgeDeletedRecord(
                    recordFamily: "sleep_session",
                    sourceKey: source.sourceKey,
                    clientRecordID: $0.clientRecordID,
                    deletedAt: formatDate(changes.receivedAt)
                )
            }
        let windowStart = sleepChangeWindowStart(
            activeSamples: activeSamples,
            retiredSessions: unmatchedPrevious,
            receivedAt: changes.receivedAt,
            parseDate: dateFormatter.date(from:)
        )
        let window = HealthBridgeTimeWindow(
            startTime: formatDate(windowStart),
            endTime: formatDate(changes.receivedAt)
        )
        var cursors = [
            HealthBridgeSyncCursor(
                sourceKey: source.sourceKey,
                cursorKind: anchoredCursorKind,
                cursorValue: changes.anchorCursorValue
            )
        ]
        if forceRepublishAll || !manifestHasEstablishedState {
            cursors.append(
                HealthBridgeSyncCursor(
                    sourceKey: source.sourceKey,
                    cursorKind: baselineResetCursorKind,
                    cursorValue: resetCursorValue
                )
            )
        }
        let batch = HealthBridgeBatchV1(
            generatedAt: formatDate(generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.sleepAnalysis],
            samples: [],
            workouts: [],
            sleepSessions: changedSessions,
            deletedRecords: deletedRecords,
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: cursors
            )
        )
        let manifest = SleepSyncManifest(
            receiverSettingsGeneration: receiverSettingsGeneration,
            historyDepth: resolvedHistoryDepth,
            historyStartDate: resolvedHistoryStartDate,
            sourceKey: resolvedSourceKey,
            baselineResetEpoch: resolvedResetEpoch,
            identityNamespace: identityNamespace,
            nextRevisionSequence: nextSequence,
            anchorCursorValue: changes.anchorCursorValue,
            activeChildSamples: activeSamples,
            publishedSessions: currentPublished
        )
        return AnchoredSleepSyncTransition(batch: batch, manifest: manifest)
    }

    public static func makeSleepBatch(
        sleepSessions: [HealthKitSleepSessionSummary],
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )

        return HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.sleepAnalysis],
            samples: [],
            workouts: [],
            sleepSessions: sleepSessionRecords(from: sleepSessions, source: source),
            deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: foregroundCursorKind,
                        cursorValue: HealthBridgeUTCFormatter.string(from: windowEnd)
                    )
                ]
            )
        )
    }

    private static func sleepSessionRecords(
        from sleepSessions: [HealthKitSleepSessionSummary],
        source: HealthBridgeSource
    ) -> [HealthBridgeSleepSession] {
        sleepSessions
            .filter { $0.start < $0.end }
            .sorted { lhs, rhs in
                if lhs.start == rhs.start {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.start < rhs.start
            }
            .map { session in
                HealthBridgeSleepSession(
                    clientRecordID: sleepSessionClientRecordID(for: session),
                    sourceKey: source.sourceKey,
                    startTime: HealthBridgeUTCFormatter.string(from: session.start),
                    endTime: HealthBridgeUTCFormatter.string(from: session.end),
                    stageIntervals: sleepStageIntervals(from: session.stageIntervals)
                )
            }
    }

    private static func sleepStageIntervals(
        from stageIntervals: [HealthKitSleepStageSummary],
        formatDate: (Date) -> String = HealthBridgeUTCFormatter.string(from:)
    ) -> [HealthBridgeSleepStageInterval] {
        stageIntervals
            .filter { $0.start < $0.end }
            .sorted { lhs, rhs in
                if lhs.start == rhs.start {
                    return lhs.stage < rhs.stage
                }
                return lhs.start < rhs.start
            }
            .map { interval in
                HealthBridgeSleepStageInterval(
                    stage: interval.stage,
                    startTime: formatDate(interval.start),
                    endTime: formatDate(interval.end)
                )
            }
    }

    private static func sleepSessionClientRecordID(for session: HealthKitSleepSessionSummary) -> String {
        "hk-sleep-\(sleepSessionTimestampSlug(session.start))-\(sleepSessionTimestampSlug(session.end))"
    }

    private static func sleepSessionTimestampSlug(_ date: Date) -> String {
        HealthBridgeUTCFormatter.string(from: date)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .lowercased()
    }

    public static func groupedSleepSessions(
        from childSamples: [HealthKitSleepChildSample]
    ) -> [HealthKitSleepSessionSummary] {
        let sorted = childSamples
            .filter { $0.start < $0.end && validSleepStages.contains($0.stage) }
            .sorted(by: sleepChildSort)
        var sessions: [HealthKitSleepSessionSummary] = []
        var current: [HealthKitSleepChildSample] = []
        var currentEnd: Date?
        let maxGapSeconds: TimeInterval = 30 * 60

        func flushCurrent() {
            guard let first = current.first else { return }
            let start = current.map(\.start).min() ?? first.start
            let end = current.map(\.end).max() ?? first.end
            sessions.append(
                HealthKitSleepSessionSummary(
                    uuid: first.uuid,
                    start: start,
                    end: end,
                    stageIntervals: current.map {
                        HealthKitSleepStageSummary(
                            stage: $0.stage,
                            start: $0.start,
                            end: $0.end
                        )
                    }
                )
            )
            current.removeAll()
            currentEnd = nil
        }

        for sample in sorted {
            if let end = currentEnd,
               sample.start.timeIntervalSince(end) > maxGapSeconds {
                flushCurrent()
            }
            current.append(sample)
            if currentEnd == nil || sample.end > currentEnd! {
                currentEnd = sample.end
            }
        }
        flushCurrent()
        return sessions
    }

    private static func sleepChildSort(
        _ lhs: HealthKitSleepChildSample,
        _ rhs: HealthKitSleepChildSample
    ) -> Bool {
        if lhs.start != rhs.start { return lhs.start < rhs.start }
        if lhs.end != rhs.end { return lhs.end < rhs.end }
        if lhs.stage != rhs.stage { return lhs.stage < rhs.stage }
        return lhs.uuid.uuidString < rhs.uuid.uuidString
    }

    private static func sleepSessionRecord(
        from session: HealthKitSleepSessionSummary,
        clientRecordID: String,
        sourceKey: String,
        formatDate: (Date) -> String
    ) -> HealthBridgeSleepSession {
        HealthBridgeSleepSession(
            clientRecordID: clientRecordID,
            sourceKey: sourceKey,
            startTime: formatDate(session.start),
            endTime: formatDate(session.end),
            stageIntervals: sleepStageIntervals(from: session.stageIntervals, formatDate: formatDate)
        )
    }

    private static func sameSleepSessionShape(
        _ lhs: HealthBridgeSleepSession,
        _ rhs: HealthBridgeSleepSession
    ) -> Bool {
        lhs.sourceKey == rhs.sourceKey
            && lhs.startTime == rhs.startTime
            && lhs.endTime == rhs.endTime
            && lhs.stageIntervals == rhs.stageIntervals
    }

    private static func sleepRevisionClientRecordID(
        namespace: UUID,
        sequence: UInt64
    ) -> String {
        let namespaceSlug = namespace.uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        return String(
            format: "hk-sleep-%@-%020llu",
            namespaceSlug,
            sequence
        )
    }

    private static func sleepSessionRecordSort(
        _ lhs: HealthBridgeSleepSession,
        _ rhs: HealthBridgeSleepSession
    ) -> Bool {
        if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
        if lhs.endTime != rhs.endTime { return lhs.endTime < rhs.endTime }
        return lhs.clientRecordID < rhs.clientRecordID
    }

    private static func sleepChangeWindowStart(
        activeSamples: [HealthKitSleepChildSample],
        retiredSessions: [HealthBridgeSleepSession],
        receivedAt: Date,
        parseDate: (String) -> Date?
    ) -> Date {
        let activeStarts = activeSamples.map(\.start)
        let retiredStarts = retiredSessions.compactMap {
            parseDate($0.startTime)
        }
        return (activeStarts + retiredStarts + [receivedAt]).min() ?? receivedAt
    }
}

public struct HealthKitAnchoredWorkoutChanges: Equatable, Sendable {
    public let workouts: [HealthKitWorkoutSummary]
    public let deletedWorkouts: [HealthKitDeletedWorkout]
    public let anchorCursorValue: String
    public let windowStart: Date
    public let windowEnd: Date

    public init(
        workouts: [HealthKitWorkoutSummary],
        deletedWorkouts: [HealthKitDeletedWorkout],
        anchorCursorValue: String,
        windowStart: Date,
        windowEnd: Date
    ) {
        self.workouts = workouts
        self.deletedWorkouts = deletedWorkouts
        self.anchorCursorValue = anchorCursorValue
        self.windowStart = windowStart
        self.windowEnd = windowEnd
    }
}

public struct AnchoredWorkoutQueryPlan: Equatable, Sendable {
    public let queryStart: Date?
    public let bootstrapStartToPersist: Date?
    public let historicalBackfillStart: Date?

    public init(
        queryStart: Date?,
        bootstrapStartToPersist: Date?,
        historicalBackfillStart: Date? = nil
    ) {
        self.queryStart = queryStart
        self.bootstrapStartToPersist = bootstrapStartToPersist
        self.historicalBackfillStart = historicalBackfillStart
    }
}

public enum AnchoredWorkoutSyncPolicy {
    public static let bootstrapLookbackDays = 90
    public static let bootstrapStartCursorKind = "anchored_workout_bootstrap_start"
    public static let historicalBackfillCursorKind = "workout_history_backfill_start"

    public static func queryPlan(
        anchorCursorValue: String?,
        storedBootstrapStartValue: String?,
        bootstrapLookbackDays: Int = AnchoredWorkoutSyncPolicy.bootstrapLookbackDays,
        clampStoredBootstrapToLookback: Bool = false,
        requestedHistoryStart: Date? = nil,
        storedHistoryBackfillStartValue: String? = nil,
        now: Date,
        calendar: Calendar
    ) -> AnchoredWorkoutQueryPlan {
        let backfillStart = historicalBackfillStart(
            requestedHistoryStart: requestedHistoryStart,
            storedHistoryBackfillStartValue: storedHistoryBackfillStartValue,
            now: now
        )
        if HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue) {
            return AnchoredWorkoutQueryPlan(
                queryStart: nil,
                bootstrapStartToPersist: nil,
                historicalBackfillStart: backfillStart
            )
        }

        let lookbackDays = max(1, bootstrapLookbackDays)
        let startOfToday = calendar.startOfDay(for: now)
        let boundedBootstrapStart = calendar.date(
            byAdding: .day,
            value: -lookbackDays,
            to: startOfToday
        ) ?? now.addingTimeInterval(TimeInterval(-lookbackDays * 24 * 60 * 60))

        let bootstrapStart: Date
        if let requestedHistoryStart {
            // A failed or cancelled query can leave a bound from an older selection.
            // Durable payload retries are handled by the outbox before a manual read.
            bootstrapStart = min(requestedHistoryStart, boundedBootstrapStart)
        } else if let storedBootstrapStart = storedBootstrapStartValue.flatMap(HealthBridgeUTCFormatter.date(from:)) {
            bootstrapStart = clampStoredBootstrapToLookback
                ? max(storedBootstrapStart, boundedBootstrapStart)
                : storedBootstrapStart
        } else {
            bootstrapStart = boundedBootstrapStart
        }
        return AnchoredWorkoutQueryPlan(
            queryStart: bootstrapStart,
            bootstrapStartToPersist: bootstrapStart,
            historicalBackfillStart: backfillStart
        )
    }

    /// A manual history request widens coverage beyond the anchored bootstrap
    /// window. With a usable anchor the anchored query stays incremental and a
    /// separate bounded window read backfills older workouts. Without an anchor
    /// the bootstrap itself starts at the requested depth, so no separate
    /// backfill is needed. A stored marker prevents repeating the same backfill
    /// on every sync; a deeper request re-arms it.
    public static func historicalBackfillStart(
        requestedHistoryStart: Date?,
        storedHistoryBackfillStartValue: String?,
        now: Date
    ) -> Date? {
        guard let requestedHistoryStart, requestedHistoryStart < now else { return nil }
        guard let storedValue = storedHistoryBackfillStartValue,
              let storedStart = HealthBridgeUTCFormatter.date(from: storedValue)
        else {
            return requestedHistoryStart
        }
        return requestedHistoryStart < storedStart ? requestedHistoryStart : nil
    }
}

public enum WorkoutSyncBatchFactory {
    public static let foregroundCursorKind = "foreground_workout_sync"
    public static let anchoredCursorKind = "anchored_workout_sync"

    /// Keep workout records ahead of their tombstones and publish the batch cursor only on the last part.
    static func encodePayloads(
        _ batch: HealthBridgeBatchV1,
        using encoder: HealthBridgeBatchEncoder
    ) throws -> [Data] {
        let workoutCount = batch.workouts.count
        let count = workoutCount + batch.deletedRecords.count
        var payloads: [Data] = []
        func append(_ range: Range<Int>) throws {
            let workouts = min(range.lowerBound, workoutCount)..<min(range.upperBound, workoutCount)
            let deletions = max(0, range.lowerBound - workoutCount)..<max(0, range.upperBound - workoutCount)
            let part = HealthBridgeBatchV1(
                generatedAt: batch.generatedAt,
                exportWindow: batch.exportWindow,
                sources: batch.sources,
                healthTypes: batch.healthTypes,
                samples: [],
                workouts: Array(batch.workouts[workouts]),
                sleepSessions: [],
                deletedRecords: Array(batch.deletedRecords[deletions]),
                sync: HealthBridgeSyncContext(
                    syncWindow: batch.sync.syncWindow,
                    cursors: range.upperBound == count ? batch.sync.cursors : []
                )
            )
            let bytes = try encoder.encode(part)
            if bytes.count <= DeliveryProtocolV1.maxPayloadBytes {
                payloads.append(bytes)
                return
            }
            guard range.count > 1 else { throw DeliveryProtocolV1Error.payloadOversize }
            let middle = range.lowerBound + range.count / 2
            try append(range.lowerBound..<middle)
            try append(middle..<range.upperBound)
        }
        try append(0..<count)
        return payloads
    }

    public static func makeWorkoutBatch(
        workouts: [HealthKitWorkoutSummary],
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date(),
        cursorKind: String = foregroundCursorKind
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )

        return HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.workouts],
            samples: [],
            workouts: workoutRecords(from: workouts, source: source),
            sleepSessions: [],
            deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: cursorKind,
                        cursorValue: HealthBridgeUTCFormatter.string(from: windowEnd)
                    )
                ]
            )
        )
    }

    public static func makeAnchoredWorkoutBatch(
        changes: HealthKitAnchoredWorkoutChanges,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        makeAnchoredWorkoutBatch(
            workouts: changes.workouts,
            deletedWorkouts: changes.deletedWorkouts,
            anchorCursorValue: changes.anchorCursorValue,
            windowStart: changes.windowStart,
            windowEnd: changes.windowEnd,
            generatedAt: generatedAt
        )
    }

    public static func makeAnchoredWorkoutBatch(
        workouts: [HealthKitWorkoutSummary],
        deletedWorkouts: [HealthKitDeletedWorkout],
        anchorCursorValue: String,
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )
        let deletedIDs = Set(deletedWorkouts.map(\.uuid))
        let deletedRecords = deletedWorkouts
            .sorted { lhs, rhs in
                if lhs.deletedAt == rhs.deletedAt {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.deletedAt < rhs.deletedAt
            }
            .map { deletedWorkout in
                HealthBridgeDeletedRecord(
                    recordFamily: "workout",
                    sourceKey: source.sourceKey,
                    clientRecordID: workoutClientRecordID(for: deletedWorkout.uuid),
                    deletedAt: HealthBridgeUTCFormatter.string(from: deletedWorkout.deletedAt)
                )
            }

        return HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.workouts],
            samples: [],
            workouts: workoutRecords(from: workouts.filter { !deletedIDs.contains($0.uuid) }, source: source),
            sleepSessions: [],
            deletedRecords: deletedRecords,
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: anchoredCursorKind,
                        cursorValue: anchorCursorValue
                    )
                ]
            )
        )
    }

    private static func workoutRecords(
        from workouts: [HealthKitWorkoutSummary],
        source: HealthBridgeSource
    ) -> [HealthBridgeWorkout] {
        workouts
            .filter { $0.durationSeconds > 0 && $0.start < $0.end }
            .sorted { lhs, rhs in
                if lhs.start == rhs.start {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.start < rhs.start
            }
            .map { workout in
                let serializedIntervalSeconds = max(
                    0,
                    Int(floor(workout.end.timeIntervalSince1970)
                        - floor(workout.start.timeIntervalSince1970))
                )
                return HealthBridgeWorkout(
                    clientRecordID: workoutClientRecordID(for: workout.uuid),
                    sourceKey: source.sourceKey,
                    workoutType: workout.workoutType,
                    startTime: HealthBridgeUTCFormatter.string(from: workout.start),
                    endTime: HealthBridgeUTCFormatter.string(from: workout.end),
                    durationSeconds: min(workout.durationSeconds, serializedIntervalSeconds),
                    energyKcal: workout.activeEnergyKcal,
                    distanceMeters: workout.distanceMeters
                )
            }
    }

    private static func workoutClientRecordID(for uuid: UUID) -> String {
        "hk-workout-\(uuid.uuidString.lowercased())"
    }
}
