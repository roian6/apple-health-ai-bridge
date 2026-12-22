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

    @MainActor
    func testOversizedDirectHeadKeepsDependenciesBlockedAndReleasesWorkout() async throws {
        for sealed in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var queue = try FileOutbox(directory: root)
            let end = start.addingTimeInterval(86_400)
            let kind = StepCountSyncBatchFactory.anchoredCursorKind
            let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                                                         cursorKind: kind, cursorValue: "synthetic-next")
            let id = UUID()
            func steps(_ padding: Int) -> HealthBridgeBatchV1 {
                StepCountSyncBatchFactory.makeAnchoredStepBatch(
                    stepSamples: [.init(uuid: id, start: start, end: end, count: 1,
                                        provenance: .init(sourceName: String(repeating: "x", count: padding)))],
                    deletedStepSamples: [], anchorCursorValue: checkpoint.cursorValue,
                    windowStart: start, windowEnd: end, generatedAt: end
                )
            }
            func add(_ batch: HealthBridgeBatchV1, cursor: FileOutboxCursorCheckpoint? = nil) throws -> FileOutboxItem {
                let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:],
                                                    checkpoints: [cursor].compactMap { $0 })
                return try XCTUnwrap(queue.enqueueSequence(
                    [encoder.encode(batch)], receiverIdentity: binding, cursorCheckpoint: cursor,
                    direct: cursor != nil && !sealed ? nil : ledger
                ).first)
            }
            let head = try add(steps(1), cursor: checkpoint)
            let daily = try add(StepCountSyncBatchFactory.makeDailyStepBatch(
                counts: [.init(dayStart: start, dayEnd: end, count: 1)], windowStart: start, windowEnd: end
            ))
            let workout = try add(WorkoutSyncBatchFactory.makeWorkoutBatch(
                workouts: [.init(uuid: UUID(), workoutType: "running", start: start, end: end,
                                 durationSeconds: 60, activeEnergyKcal: nil, distanceMeters: nil)],
                windowStart: start, windowEnd: end
            ))
            // Simulate an old publication; the lease must still reject these
            // bytes even for an explicit manual retry.
            try encoder.encode(steps(5_000_000)).write(to: head.fileURL, options: .atomic)
            queue = try FileOutbox(directory: root)
            try await queue.prepareNutritionCompatibility()
            let items = try queue.pendingItems()
            XCTAssertNil(try queue.directHold(items, generation: generation))
            for limit in [1, 3] {
                let window = try queue.directUploadWindow(items, generation: generation, owned: [], limit: limit)
                XCTAssertEqual(window.map(\.id), [workout.id])
            }
            XCTAssertThrowsError(try queue.payloadForDirectLease(head, generation: generation))
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: queue, cursorStore: try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors"))
            )
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(itemID: workout.id, receiverBindingID: binding))
            queue = try FileOutbox(directory: root)
            try await queue.prepareNutritionCompatibility()
            let held = try queue.pendingItems()
            XCTAssertEqual(held.map(\.id), [head.id, daily.id])
            XCTAssertTrue(try queue.directUploadWindow(held, generation: generation, owned: [], limit: 3).isEmpty)
            XCTAssertEqual(try queue.directHold(held, generation: generation), .oversized)
            XCTAssertTrue(try queue.pendingCursorCheckpoints() == [checkpoint])
        }
    }

    @MainActor
    func testOversizedLegacyHeadAllowsColdRecoveryOfIndependentACK() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try FileOutbox(directory: root)
        let kind = StepCountSyncBatchFactory.anchoredCursorKind
        let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                                                     cursorKind: kind, cursorValue: "synthetic-next")
        let head = try XCTUnwrap(queue.enqueueSequence(
            [Data([1])], receiverIdentity: binding, cursorCheckpoint: checkpoint
        ).first)
        let steps = StepCountSyncBatchFactory.makeAnchoredStepBatch(
            stepSamples: [.init(uuid: UUID(), start: start, end: start, count: 1,
                                provenance: .init(sourceName: String(repeating: "x", count: 5_000_000)))],
            deletedStepSamples: [], anchorCursorValue: checkpoint.cursorValue,
            windowStart: start, windowEnd: start
        )
        try encoder.encode(steps).write(to: head.fileURL, options: .atomic)
        let weight = try fragment("weight", index: 1)
        let ledger = try DirectUploadLedger(batches: [weight], generation: generation, generations: [:], checkpoints: [])
        let other = try XCTUnwrap(queue.enqueueSequence([encoder.encode(weight)], receiverIdentity: binding, direct: ledger).first)
        try await queue.prepareNutritionCompatibility()
        XCTAssertNotNil(try queue.recordDirectUploadAcceptance(
            itemID: other.id, receiverIdentity: binding, sleepChecked: true, onNewAcceptance: {}
        ))
        let reopened = try FileOutbox(directory: root)
        let pending = try reopened.pendingItems()
        XCTAssertEqual(pending.map(\.id), [head.id])
        XCTAssertNil(try reopened.directHold(pending, generation: generation))
        try await reopened.prepareNutritionCompatibility()
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: reopened, cursorStore: try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors"))
        )
        XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: binding))
        XCTAssertEqual(try reopened.directHold(pending, generation: generation), .oversized)
        XCTAssertTrue(try reopened.pendingCursorCheckpoints() == [checkpoint])
    }

    @MainActor
    func testOversizedMixedParentCannotReplayWorkoutAfterNewerRevision() async throws {
        for mailbox in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var queue = try FileOutbox(directory: root)
            let source = HealthBridgeAppleHealthSource.phone
            let padding = String(repeating: "x", count: mailbox ? 550_000 : 2_600_000)
            func payload(older: Bool) throws -> Data {
                let original = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: NutritionOrderingTests.workoutBatch(
                    energy: older ? 10 : 20, includesNutrition: older, source: source
                ))
                let window = original.exportWindow
                let extras: [HealthBridgeSample] = older ? ["weight", "dietary_protein"].map { type in
                    .init(clientRecordID: type == "weight" ? "synthetic-weight" : "synthetic-protein",
                          sourceKey: source.sourceKey, typeCode: type,
                          startTime: window.startTime, endTime: window.endTime, value: 1, unit: type == "weight" ? "kg" : "g",
                          metadata: ["synthetic": padding])
                } : []
                let cursor = HealthBridgeSyncCursor(sourceKey: source.sourceKey,
                    cursorKind: older ? "anchored_quantity_sync:dietary_protein" : "anchored_workout_sync",
                    cursorValue: "synthetic-next")
                return try encoder.encode(.init(
                    generatedAt: original.generatedAt, exportWindow: window, sources: [source],
                    healthTypes: original.healthTypes + (older ? [.weight] : []), samples: extras,
                    workouts: original.workouts, sleepSessions: [], deletedRecords: [],
                    sync: .init(syncWindow: window, cursors: [cursor])
                ))
            }
            let first = try queue.enqueue(encoder.encode(ConnectionTestBatchFactory.make()), receiverIdentity: binding)
            let parent = try queue.enqueue(Data([0]), receiverIdentity: binding)
            let newer = try queue.enqueue(payload(older: false), receiverIdentity: binding)
            let oldBytes = try payload(older: true)
            XCTAssertGreaterThan(oldBytes.count, BatchPayloadLimit.bytes(mailbox: mailbox))
            try oldBytes.write(to: parent.fileURL, options: .atomic)
            func select(_ support: NutritionSupport) throws -> [FileOutboxItem] {
                try queue.nutritionCompatibleItems(for: binding, support: support, directGeneration: mailbox ? nil : generation)
            }
            try await queue.prepareNutritionCompatibility()
            XCTAssertEqual(try select(.supported).map(\.id), [first.id])
            XCTAssertEqual(try queue.preparedNutritionItems(
                for: binding, support: .supported, admittedItemIDs: nil, mailbox: mailbox
            ).map(\.id), [first.id])
            try queue.markUploaded(first)
            queue = try FileOutbox(directory: root)
            try await queue.prepareNutritionCompatibility()
            XCTAssertTrue(try select(.supported).isEmpty)
            for (index, support) in [NutritionSupport.unknown, .unknown, .supported].enumerated() {
                let next = try XCTUnwrap(select(support).first)
                XCTAssertEqual(next.id == newer.id, index == 1)
                let bytes = try Data(contentsOf: next.fileURL)
                XCTAssertLessThanOrEqual(bytes.count, BatchPayloadLimit.bytes(mailbox: mailbox))
                if mailbox {
                    let envelope = try DeliveryProtocolV1.sealDelivery(bytes, context: DeliveryProtocolV1TestSupport.envelopeSeal("python"))
                    let opened = try DeliveryProtocolV1.openDelivery(envelope, context: DeliveryProtocolV1TestSupport.envelopeOpen("python"))
                    XCTAssertTrue(opened.plaintext == bytes)
                }
                if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
                    let name = "mixed-\(mailbox ? "mailbox" : "direct")-\(index).json"
                    try bytes.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name), options: .withoutOverwriting)
                }
                try queue.markUploaded(next)
            }
            XCTAssertTrue(try queue.pendingItems().isEmpty)
        }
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
                    let counts = try ReceiverBatchExpectation(payload: bytes).counts
                    try JSONEncoder().encode(counts).write(
                        to: url.appendingPathComponent("\(name)-\(index).counts.json"), options: .withoutOverwriting
                    )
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
        XCTAssertThrowsError(try queue.markUploaded(packed))
        let reopened = try FileOutbox(directory: directory)
        XCTAssertEqual(try reopened.pendingItems(), [packed])
        XCTAssertEqual(try Data(contentsOf: packed.fileURL), file.payload)
        XCTAssertEqual(try reopened.pendingCursorCheckpoints(), file.ledger.checkpoints)
        XCTAssertTrue(try reopened.hasPendingGenerationRetirements(file.retirements))
    }

    func testPublishedLegacySequenceCannotBePartiallyRetiredOrRolledBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try FileOutbox(directory: directory)
        let payloads = [Data("part one".utf8), Data("part two".utf8)]
        let items = try queue.enqueueSequence(payloads, receiverIdentity: binding, cursorCheckpoint: .init(
            receiverIdentity: binding, sourceKey: "phone", cursorKind: "synthetic", cursorValue: "next"
        ))
        XCTAssertThrowsError(try queue.markUploaded(items[0]))
        do {
            _ = try await queue.flushPending(receiverIdentity: binding) { _, _ in XCTFail("Unjournaled upload") }
            XCTFail("Expected a progress barrier")
        } catch {
            XCTAssertEqual(error as? FileOutboxCursorCheckpointError, .pendingCommit)
        }
        try FileManager.default.removeItem(at: items[0].fileURL)
        XCTAssertThrowsError(try FileOutbox(directory: directory).pendingItems())
        XCTAssertEqual(try Data(contentsOf: items[1].fileURL), payloads[1])
    }

    func testPackedMembershipCursorAndDigestBindProgressThroughACKReplay() throws {
        for afterACK in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let queue = try FileOutbox(directory: directory)
            let batches = try raw.enumerated().map { try fragment($1, index: $0) }
            let file = try XCTUnwrap(pack(batches).first)
            let replacement = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
            func enqueue(_ bytes: Data) throws -> [FileOutboxItem] {
                try queue.enqueueSequence([bytes], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
                                          pendingGenerationRetirements: file.retirements, direct: file.ledger)
            }
            XCTAssertThrowsError(try enqueue(encoder.encode(batches[0])))
            let other = try DirectUploadLedger(
                batches: [JSONDecoder().decode(HealthBridgeBatchV1.self, from: file.payload)],
                generation: generation, generations: file.retirements, checkpoints: replacement.ledger.checkpoints
            )
            XCTAssertThrowsError(try other.validate(payloads: [file.payload]))
            let item = try XCTUnwrap(enqueue(file.payload).first)
            if !afterACK { try replacement.payload.write(to: item.fileURL, options: .atomic) }
            var acknowledged = false
            XCTAssertThrowsError(try queue.recordDirectUploadAcceptance(
                itemID: item.id, receiverIdentity: binding, sleepChecked: true
            ) {
                acknowledged = true
                do { try replacement.payload.write(to: item.fileURL, options: .atomic) } catch { XCTFail() }
            })
            XCTAssertEqual(acknowledged, afterACK)
            // Unleased files are checked on admission. ACK replay must
            // validate before it can unlink or grant any progress.
            if afterACK {
                XCTAssertThrowsError(try FileOutbox(directory: directory).pendingItems())
            } else {
                XCTAssertThrowsError(try FileOutbox(directory: directory).payloadForDirectLease(item, generation: generation))
            }
            XCTAssertEqual(try Data(contentsOf: item.fileURL), replacement.payload)
            try file.payload.write(to: item.fileURL, options: .atomic)
            let recovered = try FileOutbox(directory: directory)
            XCTAssertEqual(try recovered.pendingItems().isEmpty, afterACK)
            XCTAssertEqual(try recovered.pendingCursorCheckpoints(), file.ledger.checkpoints)
        }
    }

    @MainActor
    func testSubstitutedMixedBodyCannotEscapeSealedLedgerAsNutritionChildren() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
        let queue = try FileOutbox(directory: root)
        let item = try XCTUnwrap(queue.enqueueSequence(
            [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
            pendingGenerationRetirements: file.retirements, direct: file.ledger
        ).first)
        let manifest = root.appendingPathComponent(".fifo-sequence")
        let original = try Data(contentsOf: manifest)
        let mixed = try NutritionOrderingTests.workoutBatch(energy: 10, includesNutrition: true,
                                                            source: HealthBridgeAppleHealthSource.phone)
        try mixed.write(to: item.fileURL, options: .atomic)
        let reopened = try FileOutbox(directory: root)
        var requests = 0
        do {
            try await reopened.prepareNutritionCompatibility()
            let pending = try reopened.nutritionCompatibleItems(for: binding, support: .unsupported)
            for candidate in try reopened.directUploadWindow(pending, generation: generation, owned: [], limit: 3) {
                _ = try reopened.payloadForDirectLease(candidate, generation: generation)
                requests += 1
            }
            XCTFail("A substituted body must never produce a projection")
        } catch FileOutboxNutritionError.invalidSplit {}
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertEqual(try reopened.pendingItems(), [item])
        XCTAssertEqual(try reopened.pendingCursorCheckpoints(), file.ledger.checkpoints)
        XCTAssertTrue(try reopened.hasPendingGenerationRetirements(file.retirements))
        XCTAssertNil(try reopened.directFinalizationRecordReady(receiverIdentity: binding))
    }

    func testTamperedSecondCheckpointCannotPublishBeforeOrAfterPayloadRetirement() throws {
        for acknowledged in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let outbox = try FileOutbox(directory: directory)
            let file = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
            let item = try XCTUnwrap(outbox.enqueueSequence(
                [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
                pendingGenerationRetirements: file.retirements, direct: file.ledger
            ).first)
            if acknowledged {
                _ = try outbox.recordDirectUploadAcceptance(itemID: item.id, receiverIdentity: binding,
                                                           sleepChecked: true, onNewAcceptance: {})
            }
            let url = directory.appendingPathComponent(".enqueue-transaction")
            let original = try String(contentsOf: url, encoding: .utf8)
            let modified = original.replacingOccurrences(of: file.ledger.checkpoints[1].cursorValue, with: UUID().uuidString)
            XCTAssertNotEqual(original, modified)
            try Data(modified.utf8).write(to: url, options: .atomic)
            XCTAssertThrowsError(try FileOutbox(directory: directory).pendingItems())
            XCTAssertThrowsError(try outbox.directFinalizationRecordReady(receiverIdentity: binding))
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), modified)
            XCTAssertEqual(FileManager.default.fileExists(atPath: item.fileURL.path), !acknowledged)
        }
    }

    func testChunkedQueueListsWithoutHashingAndRevalidatesOnlyLeasedBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let batches = try (0..<100).map { try fragment("heart_rate", index: $0) }
        let ledger = try DirectUploadLedger(batches: batches, generation: generation, generations: [:], checkpoints: [])
        let bytes = try batches.map(encoder.encode)
        let items = try FileOutbox(directory: directory).enqueueSequence(bytes, receiverIdentity: binding, direct: ledger)
        let reopened = try FileOutbox(directory: directory)
        var hashSizes: [Int] = []
        reopened.observeDirectPayloadHash = { hashSizes.append($0) }
        for _ in 0..<3 {
            let snapshot = try reopened.uploadablePendingItems(for: binding)
            XCTAssertEqual(snapshot.count, 100)
            let window = try reopened.directUploadWindow(snapshot, generation: generation, owned: [], limit: 3)
            XCTAssertEqual(window, [items[0]])
        }
        XCTAssertEqual(hashSizes, [])
        XCTAssertEqual(try reopened.payloadForDirectLease(items[0], generation: generation), bytes[0])
        XCTAssertEqual(hashSizes, [bytes[0].count])
        try bytes[1].write(to: items[0].fileURL, options: .atomic)
        XCTAssertThrowsError(try reopened.payloadForDirectLease(items[0], generation: generation))
        XCTAssertEqual(hashSizes, [bytes[0].count, bytes[1].count])
    }

    func testLegacyPreviewV2IsHeldWithoutBlessingPayloadsOrReceipts() throws {
        for accepted in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = try XCTUnwrap(pack(raw.enumerated().map { try fragment($1, index: $0) }).first)
            let queue = try FileOutbox(directory: directory)
            let item = try XCTUnwrap(queue.enqueueSequence(
                [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
                pendingGenerationRetirements: file.retirements, direct: file.ledger
            ).first)
            if accepted {
                _ = try queue.recordDirectUploadAcceptance(itemID: item.id, receiverIdentity: binding,
                                                          sleepChecked: true, onNewAcceptance: {})
            }
            let url = directory.appendingPathComponent(".enqueue-transaction")
            var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var transactions = try XCTUnwrap(journal["transactions"] as? [[String: Any]])
            var entries = try XCTUnwrap(transactions[0]["entries"] as? [[String: Any]])
            XCTAssertEqual(transactions[0]["version"] as? Int, 3)
            transactions[0]["version"] = 2
            transactions[0]["integritySHA256"] = nil
            entries[0]["directPayloadSHA256"] = nil
            transactions[0]["entries"] = entries
            journal["transactions"] = transactions
            let original = try JSONSerialization.data(withJSONObject: journal)
            try original.write(to: url, options: .atomic)
            let held = try FileOutbox(directory: directory)
            XCTAssertTrue(held.requiresLegacyDirectDrain)
            XCTAssertThrowsError(try held.directFinalizationRecordReady(receiverIdentity: binding)) {
                XCTAssertEqual($0 as? FileOutboxCompatibilityError, .unverifiedDirectLedger)
            }
            XCTAssertThrowsError(try held.payloadForDirectLease(item, generation: generation))
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(FileManager.default.fileExists(atPath: item.fileURL.path), !accepted)
        }
    }

    func testRetrySnapshotKeepsDeferredLeasesAndPermanentHoldsSeparate() throws {
        for status in [nil, 500, 401, 403, 422] as [Int?] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let batch = try fragment("heart_rate", index: 0)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            let queue = try FileOutbox(directory: root)
            let items = try queue.enqueueSequence([encoder.encode(batch)], receiverIdentity: binding, direct: ledger)
            let id = try XCTUnwrap(items.first?.id)
            try queue.recordDirectFailure(itemID: id, generation: generation, status: status, now: start)
            let reopened = try FileOutbox(directory: root)
            let evidence = try reopened.directScheduleEvidence(items, generation: generation, now: start)
            XCTAssertEqual(evidence.leased, ["heart_rate"])
            XCTAssertTrue(try reopened.directUploadWindow(items, generation: generation, owned: [], limit: 1, now: start).isEmpty)
            let hold = try reopened.directHold(items, generation: generation)
            if status == nil || status == 500 {
                XCTAssertNil(hold)
                XCTAssertEqual(evidence.due, start.addingTimeInterval(30))
            } else {
                XCTAssertNil(evidence.due)
                XCTAssertEqual(hold, status == 422 ? .rejected : .credentials)
            }
            XCTAssertEqual(try reopened.pendingItems(), items)
        }
    }

    func testRetryEligibilityPreservesPredecessorsAndReservesAnOverdueProbe() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try FileOutbox(directory: directory)
        let items = try (raw + ["heart_rate", "resting_heart_rate", "hydration"]).enumerated().map { index, type in
            let batch = try fragment(type, index: index, deletion: index == 3)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            return try XCTUnwrap(queue.enqueueSequence([encoder.encode(batch)], receiverIdentity: binding, direct: ledger).first)
        }
        func window(_ delta: TimeInterval = 0) throws -> [FileOutboxItem] {
            try FileOutbox(directory: directory).directUploadWindow(
                items, generation: generation, owned: [], limit: 3, now: start.addingTimeInterval(delta)
            )
        }
        for _ in 0..<3 { XCTAssertEqual(try window(), Array(items.prefix(3))) }
        XCTAssertEqual(try window(), [items[0], items[1], items[5]])
        for item in items.prefix(3) {
            try queue.recordDirectFailure(itemID: item.id, generation: generation, status: 422, now: start)
        }
        XCTAssertEqual(try window(86_400), [items[4], items[5]])
        try queue.recordDirectFailure(itemID: items[4].id, generation: generation, status: 500, now: start)
        try queue.recordDirectFailure(itemID: items[5].id, generation: generation, status: nil, now: start)
        XCTAssertEqual(try window(29), [])
        XCTAssertEqual(try window(30), [items[4], items[5]])
        for status in [401, 403] {
            try queue.recordDirectFailure(itemID: items[4].id, generation: generation, status: status, now: start)
            XCTAssertEqual(try window(86_400), [])
        }
    }

    func testClearPendingRetiresSealedEntriesBeforeReconciliation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try FileOutbox(directory: root)
        for file in try pack(raw.enumerated().map { try fragment($1, index: $0) }, records: 1) {
            _ = try queue.enqueueSequence(
                [file.payload], receiverIdentity: binding, cursorCheckpoint: file.ledger.checkpoints.first,
                pendingGenerationRetirements: file.retirements, direct: file.ledger
            )
        }
        XCTAssertEqual(try queue.clearPending(), raw.count)
        let reopened = try FileOutbox(directory: root)
        XCTAssertFalse(reopened.clearIntentIsActive)
        XCTAssertTrue(try reopened.pendingItems().isEmpty)
        XCTAssertTrue(try reopened.pendingCursorCheckpoints().isEmpty)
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
        // A repaired connection may reclaim these bytes, never the old lease.
        let repaired = "g2"
        XCTAssertThrowsError(try queue.uploadablePendingItems(for: "other"))
        let prefix = try queue.uploadablePendingItems(for: binding)
        let window = try queue.directUploadWindow(prefix, generation: repaired, owned: [], limit: 3)
        XCTAssertEqual(window, [item])
        XCTAssertEqual(try queue.payloadForDirectLease(XCTUnwrap(window.first), generation: repaired), file.payload)
        try pending.markPendingObserverTypeCodes(["heart_rate"])
        func accept(_ lease: String) throws -> DirectUploadFinalizationOutcome {
            try DirectUploadFinalizer.finish(
                descriptor: .init(itemID: item.id, receiverGeneration: lease, receiverBindingID: binding),
                completion: try BatchResponseFixture.completion(),
                currentReceiverGeneration: repaired, currentReceiverBindingID: binding,
                recoverSleepBaseline: { _, _ in XCTFail() }
            ) { id, receiver in
                _ = try queue.recordDirectUploadAcceptance(itemID: id, receiverIdentity: receiver,
                                                           sleepChecked: true, onNewAcceptance: {})
            }
        }
        XCTAssertEqual(try accept(generation), .stale)
        XCTAssertEqual(try queue.pendingItems(), [item])
        XCTAssertEqual(try accept(repaired), .retired)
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
            let scope = try DirectUploadLedger(batches: [batch], generation: generation, generations: ["steps": 4], checkpoints: [])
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
        let prefix = try queue.uploadablePendingItems(for: binding)
        XCTAssertEqual(try queue.directUploadWindow(prefix, generation: "g2", owned: [], limit: 3), [held])
        XCTAssertTrue(try queue.directUploadWindow(prefix, generation: "g2", owned: [sleep.id], limit: 3).isEmpty)
        XCTAssertEqual(try window([]), [steps, sleep, heart])
        XCTAssertEqual(try window([held.id]), [steps, sleep])
        XCTAssertEqual(try window([held.id, sleep.id]), [steps])
        XCTAssertEqual(try window([held.id, sleep.id, steps.id]), [])
        let cursor = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors"))
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: queue, cursorStore: cursor, proofStore: nil,
                                                      pendingGenerationStore: nil)
        for accepted in [sleep, steps, heart] {
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
                itemID: accepted.id, receiverBindingID: binding, sleepChecked: true
            ))
        }
        let reopened = try FileOutbox(directory: root)
        XCTAssertEqual(try reopened.repairState(binding: binding, connection: generation).rawAcknowledged["steps"], 4)
        XCTAssertNil(try reopened.repairState(binding: binding, connection: "other").rawAcknowledged["steps"])
        XCTAssertEqual(try window([held.id]), [daily, deletion])
    }
}
