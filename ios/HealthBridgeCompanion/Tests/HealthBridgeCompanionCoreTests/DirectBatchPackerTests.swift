import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class DirectBatchPackerTests: XCTestCase {
    private let raw = ["heart_rate", "weight", "respiratory_rate"]
    private let unknown = [
        "distance_cycling", "distance_downhill_snow_sports", "distance_swimming", "hydration",
        "inhaler_usage", "nike_fuel", "number_of_alcoholic_beverages", "number_of_times_fallen",
        "push_count", "swimming_stroke_count",
    ]
    private let binding = "synthetic-receiver"
    private let generation = "g1"
    private let encoder = HealthBridgeBatchEncoder()
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func fragment(_ type: String, index: Int, deletion: Bool = false) throws -> HealthBridgeBatchV1 {
        let end = start.addingTimeInterval(TimeInterval(86_400 + index))
        let order = DailyProjectionObservationOrder(namespace: "synthetic", sequence: UInt64(index + 1))
        if unknown.contains(type) {
            let daily = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
                aggregates: [], typeCodes: [type], windowStart: start, windowEnd: end, generatedAt: end
            ))
            return try DailyProjectionObservation(order: order, typeCode: type, statisticsWindow: daily.exportWindow)
                .appending(to: daily)
        }
        let id = UUID()
        let change = HealthKitAnchoredQuantityChanges(
            typeCode: type,
            samples: deletion ? [] : [.init(uuid: id, typeCode: type, start: start, end: end, value: 1)],
            deletedSamples: deletion ? [.init(uuid: id, typeCode: type, deletedAt: end)] : [],
            anchorCursorValue: UUID().uuidString, windowStart: start, windowEnd: end
        )
        let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
            changes: change, generatedAt: end
        ).first)
        let intervals = batch.samples.map {
            DailyProjectionObservation.RawInterval(clientRecordID: $0.clientRecordID, start: start, end: end)
        }
        return try DailyProjectionObservation(order: order, typeCode: type, rawIntervals: intervals).appending(to: batch)
    }

    private func pack(_ batches: [HealthBridgeBatchV1], bytes: Int = 4_000_000, records: Int = 500) throws
        -> [DirectBatchPacker.File] {
        var packer = DirectBatchPacker(generation: generation)
        packer.byteLimit = bytes
        packer.recordLimit = records
        for batch in batches {
            let type = try XCTUnwrap(batch.healthTypes.first?.typeCode)
            let checkpoint = batch.sync.cursors.first { !$0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) }
                .map { FileOutboxCursorCheckpoint(receiverIdentity: binding, sourceKey: $0.sourceKey,
                                                  cursorKind: $0.cursorKind, cursorValue: $0.cursorValue) }
            XCTAssertTrue(try packer.append(encoder.encode(batch), checkpoint: checkpoint, generations: [type: 1],
                                            retirements: checkpoint == nil ? [:] : [type: 1]))
        }
        return packer.files
    }

    func testNativeReceiverReplayStreamAndExactBudgets() throws {
        let batches = try (unknown + raw).enumerated().map { try fragment($1, index: $0) }
        let files = try pack(batches)
        XCTAssertEqual(files.map { $0.ledger.types.count }, [10, 3])
        XCTAssertEqual(files.map { $0.ledger.checkpoints.count }, [0, 3])
        let decoded = try files.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0.payload) }
        XCTAssertEqual(decoded.flatMap(\.sync.cursors), batches.flatMap(\.sync.cursors))
        XCTAssertEqual(decoded.flatMap(\.samples), batches.flatMap(\.samples))
        let size = files[1].payload.count
        XCTAssertEqual(try pack(Array(batches.suffix(3)), bytes: size).count, 1)
        XCTAssertEqual(try pack(Array(batches.suffix(3)), bytes: size - 1).count, 2)
        XCTAssertEqual(try pack(Array(batches.suffix(3)), records: 1).count, 3)
        if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
            let url = URL(fileURLWithPath: directory)
            for (name, stream) in ["single": try batches.map(encoder.encode), "packed": files.map(\.payload)] {
                for (index, bytes) in stream.enumerated() {
                    try bytes.write(to: url.appendingPathComponent("\(name)-\(index).json"), options: .withoutOverwriting)
                }
            }
        }
    }

    func testLargeRawChunkSplitsIntervalsAndOnlyLastPieceCarriesProgress() throws {
        let end = start.addingTimeInterval(1)
        let type = "heart_rate"
        let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
            changes: .init(typeCode: type, samples: (0..<4).map { _ in
                .init(uuid: UUID(), typeCode: type, start: start, end: end, value: 1)
            }, deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: start, windowEnd: end)
        ).first)
        let full = try DailyProjectionObservation(
            order: .init(namespace: "synthetic", sequence: 1), typeCode: type,
            rawIntervals: batch.samples.map { .init(clientRecordID: $0.clientRecordID, start: start, end: end) }
        ).appending(to: batch)
        let limit = try encoder.encode(full).count - 1
        let pieces = try DirectBatchPacker.encodeRawQuantity(full, byteLimit: limit)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= limit })
        let decoded = try pieces.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(decoded.flatMap(\.samples), batch.samples)
        XCTAssertEqual(decoded.map { $0.sync.cursors.count }, [1, 2])
        for piece in decoded {
            let evidence = try XCTUnwrap(piece.sync.cursors.last)
            let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(evidence.cursorValue.utf8))
            XCTAssertEqual(observation.rawIntervals.map(\.clientRecordID), piece.samples.map(\.clientRecordID))
        }
        XCTAssertThrowsError(try DirectBatchPacker.encodeRawQuantity(full, byteLimit: 1))
    }

    func testPlainFlushStopsBeforePackedFileAndPreservesItsLedger() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try FileOutbox(directory: directory)
        let plain = try queue.enqueue(Data("plain".utf8), receiverIdentity: binding)
        let file = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
        let packed = try XCTUnwrap(queue.enqueueSequence(
            [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
            pendingGenerationRetirements: file.retirements, direct: file.ledger
        ).first)
        var sent: [String] = []
        do {
            _ = try await queue.flushPending(receiverIdentity: binding) { item, _ in sent.append(item.id) }
            XCTFail("A plain flush cannot finalize packed progress")
        } catch {
            XCTAssertEqual(error as? FileOutboxCursorCheckpointError, .pendingCommit)
        }
        XCTAssertEqual(sent, [plain.id])
        let reopened = try FileOutbox(directory: directory)
        XCTAssertEqual(try reopened.pendingItems(), [packed])
        XCTAssertEqual(try Data(contentsOf: packed.fileURL), file.payload)
        XCTAssertEqual(try reopened.pendingCursorCheckpoints(), file.ledger.checkpoints)
        XCTAssertTrue(try reopened.hasPendingGenerationRetirements(file.retirements))
    }

    func testLegacyBarrierAndPackedACKSurviveRelaunchAndNewGeneration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let pending = BackgroundSyncSettingsStore(userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: root.appendingPathComponent("pending")))
        try pending.markPendingObserverTypeCodes(raw)
        let store = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors"))
        let directory = root.appendingPathComponent("queue")
        var queue = try FileOutbox(directory: directory)
        let legacy = try XCTUnwrap(queue.enqueueSequence(
            [encoder.encode(fragment("hydration", index: 0))], receiverIdentity: binding,
            pendingGenerationRetirements: ["hydration": 1]
        ).first)
        let file = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
        let item = try XCTUnwrap(queue.enqueueSequence(
            [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
            pendingGenerationRetirements: file.retirements, direct: file.ledger
        ).first)
        queue = try FileOutbox(directory: directory)
        XCTAssertEqual(try queue.directUploadWindow(queue.pendingItems(), generation: generation, owned: [], limit: 3), [legacy])
        func finalizer() -> OutboxDeliveryCursorFinalizer {
            OutboxDeliveryCursorFinalizer(outbox: queue, cursorStore: store, proofStore: nil, pendingGenerationStore: pending)
        }
        XCTAssertTrue(try finalizer().recordDirectReceiverAcceptance(itemID: legacy.id, receiverBindingID: binding))
        XCTAssertEqual(try queue.downgradeReadiness(), .hold(.incompatibleEnqueueJournal))
        XCTAssertThrowsError(try queue.acknowledgeCursorCheckpoint(XCTUnwrap(file.ledger.checkpoints.first)))
        XCTAssertEqual(try queue.pendingCursorCheckpoints(), file.ledger.checkpoints)
        XCTAssertEqual(try Data(contentsOf: item.fileURL), file.payload)
        try pending.markPendingObserverTypeCodes(["heart_rate"])
        _ = try queue.recordDirectUploadAcceptance(itemID: item.id, receiverIdentity: binding,
                                                     sleepChecked: true, onNewAcceptance: {})
        // Simulate process death after the durable response, before cursor publication.
        queue = try FileOutbox(directory: directory)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertTrue(try finalizer().finalizeDirectAcknowledgments(receiverBindingID: binding))
        XCTAssertFalse(try finalizer().finalizeDirectAcknowledgments(receiverBindingID: binding))
        XCTAssertEqual(try pending.loadPendingObserverTypeCodeGenerations(), ["heart_rate": 2])
        for checkpoint in file.ledger.checkpoints {
            XCTAssertEqual(try store.cursorValue(receiverBindingID: binding, sourceKey: checkpoint.sourceKey,
                                                 cursorKind: checkpoint.cursorKind), checkpoint.cursorValue)
        }
    }

    func testIndependentWindowHonorsProbeStepsDeletionAndGenerationBarriers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try FileOutbox(directory: root)
        func append(_ batch: HealthBridgeBatchV1) throws -> FileOutboxItem {
            let bytes = try encoder.encode(batch)
            let scope = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            if !batch.deletedRecords.isEmpty || !batch.sleepSessions.isEmpty {
                var packer = DirectBatchPacker(generation: generation)
                let type = try XCTUnwrap(batch.healthTypes.first?.typeCode)
                XCTAssertFalse(try packer.append(bytes, checkpoint: nil, generations: [type: 1], retirements: [:]))
            }
            return try XCTUnwrap(queue.enqueueSequence([bytes], receiverIdentity: binding, direct: scope).first)
        }
        let held = try append(fragment("hydration", index: 0))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-21_600)],
                                              ofItemAtPath: held.fileURL.path)
        let end = start.addingTimeInterval(86_400)
        let steps = try append(StepCountSyncBatchFactory.makeAnchoredStepBatch(
            stepSamples: [.init(uuid: UUID(), start: start, end: end, count: 1)], deletedStepSamples: [],
            anchorCursorValue: UUID().uuidString, windowStart: start, windowEnd: end
        ))
        let daily = try append(StepCountSyncBatchFactory.makeDailyStepBatch(
            counts: [.init(dayStart: start, dayEnd: end, count: 1)], windowStart: start, windowEnd: end
        ))
        let sleep = try append(SleepSyncBatchFactory.makeSleepBatch(
            sleepSessions: [.init(uuid: UUID(), start: start, end: end, stageIntervals: [
                .init(stage: "core", start: start, end: end)
            ])], windowStart: start, windowEnd: end
        ))
        let heart = try append(fragment("heart_rate", index: 1))
        let deletion = try append(fragment("heart_rate", index: 2, deletion: true))
        _ = try append(fragment("heart_rate", index: 3))
        func window(_ owned: Set<String>) throws -> [FileOutboxItem] {
            try queue.directUploadWindow(queue.pendingItems(), generation: generation, owned: owned, limit: 3 - owned.count)
        }
        let started = ContinuousClock.now
        XCTAssertEqual(try window([]), [steps, sleep, heart])
        XCTAssertEqual(try window([held.id]), [steps, sleep])
        XCTAssertEqual(try window([held.id, sleep.id]), [steps])
        XCTAssertEqual(try window([held.id, sleep.id, steps.id]), [])
        let cursor = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors"))
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: queue, cursorStore: cursor, proofStore: nil,
                                                      pendingGenerationStore: nil)
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        for accepted in [sleep, steps, heart] {
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
                itemID: accepted.id, receiverBindingID: binding, sleepChecked: true
            ))
        }
        XCTAssertEqual(try window([held.id]), [daily, deletion])
        XCTAssertLessThan(started.duration(to: .now), .seconds(30))
    }
}
