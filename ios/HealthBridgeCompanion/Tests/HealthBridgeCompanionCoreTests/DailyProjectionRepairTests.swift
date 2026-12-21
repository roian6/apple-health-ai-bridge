import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class DailyProjectionRepairTests: XCTestCase {
    func testSameObservationQuantityDeletionWinsBeforeChunking() throws {
        // A duplicate addition would push 500 records into two batches or
        // put the addition two full batches ahead of its deletion.
        for (survivors, counts) in [(0, [1]), (499, [500]), (1_000, [500, 500, 1])] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let id = UUID()
            let recordID = "hk-quantity-energy-\(id.uuidString.lowercased())"
            let start = fixture.b.addingTimeInterval(60)
            let end = start.addingTimeInterval(120)
            let removed = HealthKitQuantitySampleSummary(
                uuid: id, typeCode: "active_energy", start: start, end: end, value: 1
            )
            let kept = (0..<survivors).map { _ in
                HealthKitQuantitySampleSummary(
                    uuid: UUID(), typeCode: "energy", start: fixture.end, end: fixture.end, value: 2
                )
            }
            var deletions = [HealthKitDeletedQuantitySample(uuid: id, typeCode: "energy", deletedAt: fixture.end)]
            if let first = kept.first {
                deletions.append(.init(uuid: first.uuid, typeCode: "weight", deletedAt: fixture.end))
            }
            let batches = GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(
                    typeCode: "energy", samples: [removed] + kept, deletedSamples: deletions,
                    anchorCursorValue: UUID().uuidString, windowStart: fixture.end, windowEnd: fixture.end
                ), generatedAt: fixture.end
            )
            XCTAssertEqual(batches.map { $0.samples.count + $0.deletedRecords.count }, counts)
            XCTAssertEqual(batches.flatMap(\.samples).count, survivors)
            XCTAssertFalse(batches.flatMap(\.samples).contains { $0.clientRecordID == recordID })
            XCTAssertEqual(batches.flatMap(\.deletedRecords).map(\.clientRecordID), [recordID])
            XCTAssertEqual(batches.first?.exportWindow.startTime, HealthBridgeUTCFormatter.string(from: start))
            XCTAssertTrue(batches.dropLast().allSatisfy { $0.sync.cursors.isEmpty })
            XCTAssertEqual(batches.last?.sync.cursors.count, 1)

            let order = try fixture.outbox.reserveDailyProjectionObservation()
            let prepared = try fixture.outbox.prepareProjectionRawBatches(
                batches, order: order, receiverBindingID: fixture.receiver, typeCode: "energy",
                fallbackStart: fixture.a, end: fixture.end, calendar: fixture.calendar
            )
            XCTAssertEqual(try fixture.repairStart(type: "energy"), fixture.b)
            // Force a second split by encoded size for the exact-limit chunk.
            let limit = survivors == 499
                ? try HealthBridgeBatchEncoder().encode(XCTUnwrap(prepared.first)).count - 1
                : DirectBatchPacker.maximumBytes
            let bytes = try prepared.flatMap { try DirectBatchPacker.encodeRawQuantity($0, byteLimit: limit) }
            XCTAssertEqual(bytes.count, survivors == 499 ? 2 : counts.count)
            for (index, payload) in bytes.enumerated() {
                let part = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
                let observation = try projectionObservation(part)
                XCTAssertEqual(observation.sequence, order.sequence)
                let intervals = observation.rawIntervals.filter { $0.clientRecordID == recordID }
                XCTAssertEqual(intervals, part.deletedRecords.isEmpty ? [] : [
                    .init(clientRecordID: recordID, start: start, end: end),
                ])
                try exportCollision(payload, name: "\(survivors)-\(index)")
            }
        }
    }

    func testSameObservationStepDeletionKeepsRawAndLegacyDayRepair() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ids = [UUID(), UUID()]
        let batch = try fixture.prepareAnchoredSteps(
            ids: ids, deletions: ids.map { .init(uuid: $0, deletedAt: fixture.end) }
        )
        let rawIDs = ids.map { "hk-step-sample-\($0.uuidString.lowercased())" }.sorted()
        let legacyID = "hk-steps-20240310"
        XCTAssertTrue(batch.samples.isEmpty)
        XCTAssertEqual(batch.deletedRecords.map(\.clientRecordID), rawIDs + [legacyID])
        XCTAssertEqual(try fixture.repairStart(type: "steps"), fixture.b)
        let observation = try projectionObservation(batch)
        XCTAssertEqual(observation.rawIntervals.map(\.clientRecordID), rawIDs + [legacyID])
        XCTAssertEqual(observation.rawIntervals.last, .init(
            clientRecordID: legacyID, start: fixture.b.addingTimeInterval(3_600), end: fixture.b.addingTimeInterval(3_720)
        ))
        XCTAssertEqual(try fixture.stepRetirementsForLastCompletedDay(), ["steps": 1])
        try exportCollision(HealthBridgeBatchEncoder().encode(batch), name: "steps-0")
    }

    func testOversizedStepsKeepEvidenceAndCommitOnlyAfterFinalACK() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let removed = UUID()
        let samples = ([removed] + (0..<500).map { _ in UUID() }).map {
            HealthKitStepSampleSummary(
                uuid: $0, start: fixture.b, end: fixture.b.addingTimeInterval(60), count: 1,
                provenance: .init(sourceName: String(repeating: "é", count: 5_100))
            )
        }
        let raw = StepCountSyncBatchFactory.makeAnchoredStepBatch(
            stepSamples: samples, deletedStepSamples: [.init(uuid: removed, deletedAt: fixture.end)],
            anchorCursorValue: "synthetic-step-anchor", windowStart: fixture.a,
            windowEnd: fixture.end, generatedAt: fixture.end
        )
        let order = try fixture.outbox.reserveDailyProjectionObservation()
        let batch = try XCTUnwrap(fixture.outbox.prepareProjectionRawBatches(
            [raw], order: order, receiverBindingID: fixture.receiver, typeCode: "steps",
            fallbackStart: fixture.a, end: fixture.end, calendar: fixture.calendar
        ).first)
        let encoder = HealthBridgeBatchEncoder()
        XCTAssertGreaterThan(try encoder.encode(batch).count, 5_000_000)
        XCTAssertEqual(batch.samples.count, 500)
        XCTAssertEqual(batch.deletedRecords.count, 2)
        XCTAssertEqual(try fixture.repairStart(type: "steps"), fixture.b)
        let kind = StepCountSyncBatchFactory.anchoredCursorKind
        let source = fixture.source.sourceKey
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: fixture.receiver, sourceKey: source, cursorKind: kind, cursorValue: "synthetic-step-anchor"
        )
        let daily = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [.init(typeCode: "steps", dayStart: fixture.b, dayEnd: fixture.end, value: 500,
                               calendarDay: "2024-03-10", timeZoneIdentifier: fixture.calendar.timeZone.identifier)],
            typeCodes: ["steps"], windowStart: fixture.b, windowEnd: fixture.end, generatedAt: fixture.end
        ))
        let complete = try DailyProjectionObservation(
            order: fixture.outbox.reserveDailyProjectionObservation(), typeCode: "steps", statisticsWindow: daily.exportWindow
        ).appending(to: daily)
        try exportCollision(encoder.encode(complete), name: "repair")
        for (route, limit) in [("mailbox", DeliveryProtocolV1.maxPayloadBytes), ("direct", DirectBatchPacker.maximumBytes)] {
            let payloads = try DirectBatchPacker.encodeRawQuantity(batch, byteLimit: limit)
            XCTAssertGreaterThan(payloads.count, 1)
            var parts: [HealthBridgeBatchV1] = []
            for (index, bytes) in payloads.enumerated() {
                XCTAssertLessThanOrEqual(bytes.count, limit)
                if route == "mailbox" { try DeliveryProtocolV1.validatePayload(bytes) }
                let part = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
                parts.append(part)
                XCTAssertEqual(try encoder.encode(part).count, bytes.count)
                XCTAssertLessThanOrEqual(part.samples.count + part.deletedRecords.count, 500)
                XCTAssertEqual(part.sync.cursors.contains { $0.cursorKind == kind }, index == payloads.count - 1)
                let evidence = try projectionObservation(part)
                XCTAssertEqual(evidence.sequence, order.sequence)
                XCTAssertEqual(evidence.namespace, order.namespace)
                XCTAssertEqual(Set(evidence.rawIntervals.map(\.clientRecordID)),
                               Set(part.samples.map(\.clientRecordID) + part.deletedRecords.map(\.clientRecordID)))
                try exportCollision(bytes, name: "\(route)-\(index)")
            }
            XCTAssertTrue(parts.flatMap(\.samples) == batch.samples)
            XCTAssertTrue(parts.flatMap(\.deletedRecords) == batch.deletedRecords)
            guard route == "direct" else { continue }
            let ledger = try DirectUploadLedger(
                batches: parts, generation: "generation", generations: ["steps": 1], checkpoints: [checkpoint]
            )
            let items = try fixture.outbox.enqueueSequence(
                payloads, receiverIdentity: fixture.receiver, cursorCheckpoint: checkpoint, direct: ledger
            )
            let dailyLedger = try DirectUploadLedger(
                batches: [complete], generation: "generation", generations: ["steps": 1], checkpoints: []
            )
            let dailyItem = try XCTUnwrap(fixture.outbox.enqueueSequence(
                [encoder.encode(complete)], receiverIdentity: fixture.receiver, direct: dailyLedger
            ).first)
            let store = try FileSyncCursorStore(fileURL: fixture.directory.appendingPathComponent("cursors"))
            for (index, item) in (items + [dailyItem]).enumerated() {
                try fixture.reopen()
                let queue = fixture.outbox
                let window = try queue.directUploadWindow(queue.pendingItems(), generation: "generation", owned: [], limit: 3)
                XCTAssertEqual(window.map(\.id), [item.id])
                if index < items.count {
                    XCTAssertTrue(try queue.payloadForDirectLease(item, generation: "generation") == payloads[index])
                    XCTAssertNil(try store.cursorValue(receiverBindingID: fixture.receiver, sourceKey: source, cursorKind: kind))
                    XCTAssertEqual(try fixture.repairStart(type: "steps"), fixture.b)
                } else {
                    XCTAssertTrue(try store.cursorValue(receiverBindingID: fixture.receiver, sourceKey: source,
                                                        cursorKind: kind) == checkpoint.cursorValue)
                }
                let finalizer = OutboxDeliveryCursorFinalizer(outbox: queue, cursorStore: store)
                _ = try finalizer.recordDirectReceiverAcceptance(itemID: item.id, receiverBindingID: fixture.receiver)
            }
            XCTAssertNil(try fixture.repairStart(type: "steps"))
        }
    }

    func testOversizedTombstoneOnlyAndRecordBoundaries() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let empty = try fixture.prepareAnchoredSteps(ids: [])
        let evidence = try projectionObservation(empty)
        for count in [500, 501, 30_000] {
            let deleted = (0..<count).map { _ in
                HealthBridgeDeletedRecord(recordFamily: "sample", sourceKey: fixture.source.sourceKey,
                    clientRecordID: "hk-step-sample-\(UUID().uuidString.lowercased())", deletedAt: empty.generatedAt)
            }
            let batch = HealthBridgeBatchV1(
                generatedAt: empty.generatedAt, exportWindow: empty.exportWindow, sources: empty.sources,
                healthTypes: empty.healthTypes, samples: [], workouts: [], sleepSessions: [],
                deletedRecords: deleted, sync: empty.sync
            )
            if count == 30_000 { XCTAssertGreaterThan(try HealthBridgeBatchEncoder().encode(batch).count, 5_000_000) }
            let pages = try DirectBatchPacker.encodeRawQuantity(batch)
            XCTAssertEqual(pages.count, (count + 499) / 500)
            let parts = try pages.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
            XCTAssertTrue(parts.flatMap(\.deletedRecords) == deleted)
            XCTAssertTrue(parts.dropLast().allSatisfy { $0.sync.cursors.count == 1 })
            XCTAssertEqual(parts.last?.sync.cursors.count, 2)
            for part in parts { XCTAssertEqual(try projectionObservation(part), evidence) }
        }
    }

    func testOversizedSingleStepFailsClosedAtCanonicalByteBoundaries() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let template = try fixture.prepareAnchoredSteps()
        let sample = try XCTUnwrap(template.samples.first)
        func single(_ padding: Int) -> HealthBridgeBatchV1 {
            let padded = HealthBridgeSample(
                clientRecordID: sample.clientRecordID, sourceKey: sample.sourceKey, typeCode: sample.typeCode,
                startTime: sample.startTime, endTime: sample.endTime, value: sample.value, unit: sample.unit,
                metadata: ["healthkit_source_name": String(repeating: "x", count: padding)]
            )
            return HealthBridgeBatchV1(
                generatedAt: template.generatedAt, exportWindow: template.exportWindow, sources: template.sources,
                healthTypes: template.healthTypes, samples: [padded], workouts: [], sleepSessions: [],
                deletedRecords: [], sync: template.sync
            )
        }
        let overhead = try HealthBridgeBatchEncoder().encode(single(0)).count
        for limit in [DeliveryProtocolV1.maxPayloadBytes, DirectBatchPacker.maximumBytes] {
            let bytes = try DirectBatchPacker.encodeRawQuantity(single(limit - overhead), byteLimit: limit)
            XCTAssertEqual(bytes.map(\.count), [limit])
            XCTAssertThrowsError(try DirectBatchPacker.encodeRawQuantity(single(limit - overhead + 1), byteLimit: limit))
        }
        let exact = try DirectBatchPacker.encodeRawQuantity(single(5_000_000 - overhead))
        XCTAssertEqual(exact.map(\.count), [5_000_000])
        try exportCollision(XCTUnwrap(exact.first), name: "exact-limit")
        XCTAssertThrowsError(try DirectBatchPacker.encodeRawQuantity(single(5_000_001 - overhead)))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testReceiverSizedDailyRepairRoundTripsAtTheDirectLimit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let start = Date(timeIntervalSince1970: 1_609_459_200)
        let end = start.addingTimeInterval(1_000 * 86_400)
        let types = HealthBridgeBackgroundSync.dailyActivityTypeCodes
        let aggregates = types.flatMap { type in
            (0..<1_000).map { index in
                let day = start.addingTimeInterval(Double(index * 86_400))
                return HealthKitDailyActivityAggregate(
                    typeCode: type, dayStart: day, dayEnd: day.addingTimeInterval(86_400), value: 1,
                    calendarDay: String(HealthBridgeUTCFormatter.string(from: day).prefix(10)), timeZoneIdentifier: "UTC"
                )
            }
        }
        var batch = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: aggregates, typeCodes: types, windowStart: start, windowEnd: end, generatedAt: end
        ))
        let order = try fixture.outbox.reserveDailyProjectionObservation()
        for type in types {
            batch = try DailyProjectionObservation(
                order: order, typeCode: type, statisticsWindow: batch.exportWindow
            ).appending(to: batch)
        }
        let bytes = try HealthBridgeBatchEncoder().encode(batch)
        XCTAssertGreaterThan(bytes.count, 4_000_000)
        XCTAssertLessThanOrEqual(bytes.count, 5_000_000)
        let item = try fixture.outbox.enqueue(bytes, receiverIdentity: fixture.receiver)
        try fixture.reopen()
        XCTAssertTrue(try fixture.outbox.payloadForDirectLease(item, generation: "generation") == bytes)
        XCTAssertThrowsError(try BatchPayloadLimit.check([bytes], mailbox: true))
        try exportCollision(bytes, name: "daily-repair")
    }

    func testIndependentDirectACKBehindHeldSequenceSurvivesReopen() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let encoder = HealthBridgeBatchEncoder()
        let steps = try fixture.prepareAnchoredSteps()
        let bytes = try encoder.encode(steps)
        try fixture.outbox.stageEnqueueSequenceForTesting(
            [bytes, bytes], receiverIdentity: fixture.receiver, stagedPayloadCount: 2
        )
        let staged = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "staged" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let large = bytes + Data(repeating: 32, count: BatchPayloadLimit.direct)
        try large.write(to: XCTUnwrap(staged.last))
        let first = try XCTUnwrap(staged.first)
        try FileManager.default.moveItem(at: first, to: first.deletingPathExtension().appendingPathExtension("json"))
        try fixture.reopen()
        let workout = WorkoutSyncBatchFactory.makeAnchoredWorkoutBatch(
            workouts: [.init(uuid: UUID(), workoutType: "running", start: fixture.b, end: fixture.end,
                             durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil)],
            deletedWorkouts: [], anchorCursorValue: "synthetic-workout", windowStart: fixture.b, windowEnd: fixture.end
        )
        let cursor = try XCTUnwrap(workout.sync.cursors.first)
        let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: fixture.receiver, sourceKey: cursor.sourceKey,
                                                     cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue)
        let ledger = try DirectUploadLedger(batches: [workout], generation: "g1", generations: [:], checkpoints: [checkpoint])
        let dependent = try DirectUploadLedger(batches: [steps], generation: "g1", generations: [:], checkpoints: [])
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence([bytes], receiverIdentity: fixture.receiver, direct: dependent))
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence([encoder.encode(workout)], receiverIdentity: "other", direct: ledger))
        let item = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [encoder.encode(workout)], receiverIdentity: fixture.receiver, cursorCheckpoint: checkpoint, direct: ledger
        ).first)
        try fixture.reopen()
        XCTAssertEqual(try fixture.outbox.pendingQueueSnapshot().count, 3)
        let candidates = try fixture.outbox.uploadablePendingItems(for: fixture.receiver)
        XCTAssertEqual(try fixture.outbox.directUploadWindow(candidates, generation: "g1", owned: [], limit: 3), [item])
        _ = try fixture.outbox.recordDirectUploadAcceptance(
            itemID: item.id, receiverIdentity: fixture.receiver, sleepChecked: true, onNewAcceptance: {}
        )
        try fixture.reopen()
        let store = try FileSyncCursorStore(fileURL: fixture.directory.appendingPathComponent("cursors"))
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: store)
        XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: fixture.receiver))
        XCTAssertEqual(try store.cursorValue(receiverBindingID: fixture.receiver, sourceKey: cursor.sourceKey,
                                             cursorKind: cursor.cursorKind), cursor.cursorValue)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.outbox.pendingQueueSnapshot().count, 2)
        XCTAssertTrue(try Data(contentsOf: XCTUnwrap(staged.last)) == large)
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence([bytes], receiverIdentity: fixture.receiver, direct: dependent))
    }

    @MainActor
    func testNutritionSplitKeepsEarlierLogicalPositionAcrossStagedTail() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let parent = try NutritionOrderingTests.workoutBatch(energy: 10, includesNutrition: true, source: fixture.source)
        let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: fixture.receiver, sourceKey: fixture.source.sourceKey,
                                                     cursorKind: "dietary_protein", cursorValue: "synthetic-checkpoint")
        _ = try fixture.outbox.enqueueSequence([parent], receiverIdentity: fixture.receiver, cursorCheckpoint: checkpoint)
        let tail = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
            + Data(repeating: 32, count: DeliveryProtocolV1.maxPayloadBytes)
        try fixture.outbox.stageEnqueueSequenceForTesting([tail], receiverIdentity: fixture.receiver, stagedPayloadCount: 1)
        let store = try FileSyncCursorStore(fileURL: fixture.directory.appendingPathComponent("cursors"))
        for supported in [false, true] {
            try fixture.reopen()
            let outbox = fixture.outbox
            try await outbox.prepareNutritionCompatibility()
            let child = try XCTUnwrap(outbox.nutritionCompatibleItems(
                for: fixture.receiver, support: supported ? .supported : .unsupported
            ).first)
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: child.fileURL))
            XCTAssertEqual(batch.workouts.count, supported ? 0 : 1)
            XCTAssertEqual(batch.samples.count, supported ? 1 : 0)
            XCTAssertTrue(child.id.hasPrefix(supported ? "00000000000000000004-" : "00000000000000000003-"))
            let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: store)
            XCTAssertEqual(try finalizer.recordDirectReceiverAcceptance(
                itemID: child.id, receiverBindingID: fixture.receiver
            ), supported)
            XCTAssertEqual(try store.cursorValue(receiverBindingID: fixture.receiver, sourceKey: fixture.source.sourceKey,
                                                cursorKind: checkpoint.cursorKind), supported ? checkpoint.cursorValue : nil)
        }
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.outbox.pendingQueueSnapshot().count, 1)
    }

    func testLegacyOversizedStagedTailCannotPublishAnyMemberOrLoseEarlierACK() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let end = fixture.end
        let batch = WorkoutSyncBatchFactory.makeAnchoredWorkoutBatch(
            workouts: [.init(uuid: UUID(), workoutType: "running", start: fixture.b, end: end,
                             durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil)],
            deletedWorkouts: [], anchorCursorValue: "synthetic-workout-anchor",
            windowStart: fixture.b, windowEnd: end, generatedAt: end
        )
        let cursor = try XCTUnwrap(batch.sync.cursors.first)
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: fixture.receiver, sourceKey: cursor.sourceKey,
            cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue
        )
        let earlier = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: fixture.receiver, cursorCheckpoint: checkpoint
        ).first)
        try fixture.outbox.stageEnqueueSequenceForTesting(
            [Data([2]), Data([3])], receiverIdentity: fixture.receiver, stagedPayloadCount: 2
        )
        let staged = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "staged" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertEqual(staged.count, 2)
        try Data(repeating: 32, count: 5_000_001).write(to: XCTUnwrap(staged.last))
        try fixture.reopen()
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [earlier.id])
        XCTAssertNotNil(try fixture.outbox.recordDirectUploadAcceptance(
            itemID: earlier.id, receiverIdentity: fixture.receiver, sleepChecked: true, onNewAcceptance: {}
        ))
        try fixture.reopen()
        let store = try FileSyncCursorStore(fileURL: fixture.directory.appendingPathComponent("cursors"))
        func committed() throws -> String? {
            try store.cursorValue(receiverBindingID: fixture.receiver, sourceKey: cursor.sourceKey, cursorKind: cursor.cursorKind)
        }
        XCTAssertNil(try committed())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: store)
        XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: fixture.receiver))
        XCTAssertTrue(try committed() == cursor.cursorValue)
        try fixture.reopen()
        XCTAssertTrue(try fixture.outbox.pendingCursorCheckpoints().isEmpty)
        XCTAssertEqual(try fixture.outbox.directHold(fixture.outbox.pendingItems(), generation: "generation"), .oversized)
        XCTAssertThrowsError(try fixture.outbox.uploadablePendingItems(for: fixture.receiver))
        XCTAssertThrowsError(try fixture.outbox.enqueue(Data([4]), receiverIdentity: fixture.receiver))
        XCTAssertTrue(staged.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .allSatisfy { !$0.hasSuffix(".json") })
    }

    func testLegacyOversizedDirectLeaseAndPlainFlushHoldWithoutSending() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let legacy = try fixture.outbox.enqueue(Data([1]), receiverIdentity: fixture.receiver)
        try Data(repeating: 32, count: 5_000_001).write(to: legacy.fileURL)
        try fixture.reopen()
        XCTAssertThrowsError(try fixture.outbox.payloadForDirectLease(legacy, generation: "generation"))
        let summary = try await fixture.outbox.flushPending(receiverIdentity: fixture.receiver) { _, _ in
            XCTFail("Oversized bytes must not reach transport")
        }
        XCTAssertEqual(summary.failedCount, 1)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [legacy.id])
    }

    @MainActor
    func testFittingWorkoutCannotReleaseCheckpointWithOversizedDietaryRemainder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let mixed = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: NutritionOrderingTests.workoutBatch(
            energy: 10, includesNutrition: true, source: fixture.source
        ))
        let sample = try XCTUnwrap(mixed.samples.first)
        let large = HealthBridgeSample(
            clientRecordID: sample.clientRecordID, sourceKey: sample.sourceKey, typeCode: sample.typeCode,
            startTime: sample.startTime, endTime: sample.endTime, value: sample.value, unit: sample.unit,
            metadata: ["healthkit_source_name": String(repeating: "x", count: DeliveryProtocolV1.maxPayloadBytes)]
        )
        let parent = HealthBridgeBatchV1(
            generatedAt: mixed.generatedAt, exportWindow: mixed.exportWindow, sources: mixed.sources,
            healthTypes: mixed.healthTypes, samples: [large], workouts: mixed.workouts,
            sleepSessions: [], deletedRecords: [], sync: mixed.sync
        )
        let encoder = HealthBridgeBatchEncoder()
        let supported = try XCTUnwrap(NutritionCompatibility.supportedProjection(parent))
        XCTAssertLessThan(try encoder.encode(supported).count, DeliveryProtocolV1.maxPayloadBytes)
        XCTAssertGreaterThan(try encoder.encode(NutritionCompatibility.nutritionRemainder(parent)).count,
                             DeliveryProtocolV1.maxPayloadBytes)
        let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: fixture.receiver, sourceKey: fixture.source.sourceKey,
                                                     cursorKind: "dietary_protein", cursorValue: "synthetic-checkpoint")
        let bytes = try encoder.encode(parent)
        let items = try fixture.outbox.enqueueSequence([bytes], receiverIdentity: fixture.receiver, cursorCheckpoint: checkpoint)
        try await fixture.outbox.prepareNutritionCompatibility()
        XCTAssertTrue(try fixture.outbox.nutritionCompatibleItems(for: fixture.receiver, support: .unsupported).isEmpty)
        try fixture.reopen()
        XCTAssertEqual(try fixture.outbox.pendingItems(), items)
        XCTAssertTrue(try Data(contentsOf: XCTUnwrap(items.first).fileURL) == bytes)
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), checkpoint)
    }

    @MainActor
    func testOversizedNutritionTailDefersDependentCursorAndPreservesHead() async throws {
        for legacy in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let steps = try fixture.prepareAnchoredSteps()
            let bytes = try HealthBridgeBatchEncoder().encode(steps)
            let head = try fixture.outbox.enqueue(bytes, receiverIdentity: fixture.receiver)
            let source = HealthBridgeSource(sourceKey: fixture.source.sourceKey,
                                            name: String(repeating: "x", count: 1_100_000), kind: .phone)
            let mixed = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: NutritionOrderingTests.workoutBatch(
                energy: 1, includesNutrition: true, source: source
            ))
            let parent = HealthBridgeBatchV1(
                generatedAt: mixed.generatedAt, exportWindow: mixed.exportWindow, sources: mixed.sources,
                healthTypes: mixed.healthTypes, samples: mixed.samples, workouts: mixed.workouts,
                sleepSessions: [], deletedRecords: [], sync: steps.sync
            )
            _ = try fixture.outbox.enqueue(HealthBridgeBatchEncoder().encode(parent), receiverIdentity: fixture.receiver)
            _ = try fixture.outbox.enqueue(bytes, receiverIdentity: fixture.receiver)
            if legacy {
                var manifest = try fixture.manifest()
                var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
                entries[1]["nutritionOrderingVersion"] = nil
                manifest["entries"] = entries
                try fixture.writeManifest(manifest)
                try fixture.reopen()
            }
            try await fixture.outbox.prepareNutritionCompatibility()
            for support in [NutritionSupport.unknown, .unsupported, .supported] {
                XCTAssertEqual(try fixture.outbox.nutritionCompatibleItems(
                    for: fixture.receiver, support: support
                ).map(\.id), [head.id])
                XCTAssertEqual(try fixture.outbox.preparedNutritionItems(
                    for: fixture.receiver, support: support
                ).map(\.id), [head.id])
            }
            XCTAssertEqual(try fixture.outbox.pendingItems().count, 3)
        }
    }

    func testOversizedSequenceRejectedBeforeAnyPublication() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tooLarge = Data(repeating: 32, count: 5_000_001)
        XCTAssertEqual(DirectBatchPacker.maximumBytes, 4_000_000)
        for count in [4_000_001, 5_000_000] {
            let item = try fixture.outbox.enqueue(tooLarge.prefix(count), receiverIdentity: fixture.receiver)
            XCTAssertEqual(try fixture.outbox.payloadForDirectLease(item, generation: "generation").count, count)
            try fixture.outbox.markUploaded(item)
        }
        let mailboxLimit = DeliveryProtocolV1.maxPayloadBytes
        XCTAssertNoThrow(try BatchPayloadLimit.check([tooLarge.prefix(mailboxLimit)], mailbox: true))
        XCTAssertThrowsError(try BatchPayloadLimit.check([tooLarge.prefix(mailboxLimit + 1)], mailbox: true))
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence([Data([1]), tooLarge], receiverIdentity: fixture.receiver))
        XCTAssertThrowsError(try fixture.outbox.enqueueIfAbsent(tooLarge, receiverIdentity: fixture.receiver))
        try fixture.reopen()
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)

        // A stricter server can reject even valid bytes. Preserve them for
        // explicit recovery without retrying on every automatic wake.
        let item = try fixture.outbox.enqueue(Data([1]), receiverIdentity: fixture.receiver)
        try fixture.outbox.recordDirectFailure(itemID: item.id, generation: "generation", status: 413)
        try fixture.reopen()
        let pending = try fixture.outbox.pendingItems()
        XCTAssertEqual(pending.map(\.id), [item.id])
        XCTAssertTrue(try fixture.outbox.directUploadWindow(
            pending, generation: "generation", owned: [], limit: 3, now: .distantFuture
        ).isEmpty)
    }

    private func exportCollision(_ payload: Data, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent("collision-\(name).json")
        try payload.write(to: url, options: .withoutOverwriting)
    }

    private func projectionObservation(_ batch: HealthBridgeBatchV1) throws -> DailyProjectionObservation {
        let cursor = try XCTUnwrap(batch.sync.cursors.first {
            $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix)
        })
        return try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
    }

    func testPairedLegacyStepsTombstoneStaysOnWireWithoutWideningRepair() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }

        let batch = try fixture.prepareAnchoredSteps()

        XCTAssertEqual(batch.deletedRecords, [HealthBridgeDeletedRecord(
            recordFamily: "sample", sourceKey: fixture.source.sourceKey, clientRecordID: "hk-steps-20240310",
            deletedAt: HealthBridgeUTCFormatter.string(from: fixture.end)
        )])
        XCTAssertEqual(try fixture.repairStart(type: "steps"), fixture.b)
        XCTAssertEqual(try fixture.stepRetirementsForLastCompletedDay(), ["steps": 1])
    }

    func testLegacyIndexSurvivesInterruptedMigrationAndStaysOffQueuePath() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
        let order = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
        var legacy = try fixture.manifest()
        var intervals: [String: [String: Int]] = [:]
        for index in 0..<6_980 {
            let key = [fixture.receiver, fixture.source.sourceKey, fixture.type, String(index) + String(repeating: "x", count: 84)]
            intervals[key.joined(separator: "\n")] = ["start": 500_000_000 + index, "end": 500_000_100 + index]
        }
        legacy["projectionIntervals"] = intervals
        for _ in 0..<2 {
            // On replay the sidecar exists but the atomic FIFO replacement never happened.
            try fixture.writeManifest(legacy)
            try fixture.reopen()
            var migrated = try fixture.manifest()
            XCTAssertNil(migrated["projectionIntervals"])
            XCTAssertNotNil(migrated.removeValue(forKey: "projectionIndex"))
            XCTAssertNotNil(migrated.removeValue(forKey: "projectionIndexSeal"))
            XCTAssertEqual(migrated as NSDictionary, legacy.filter { $0.key != "projectionIntervals" } as NSDictionary)
            XCTAssertLessThan(try Data(contentsOf: fixture.directory.appendingPathComponent(".fifo-sequence")).count, 25 * 1024)
        }
        let url = try XCTUnwrap(fixture.indexFiles().first)
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(try JSONDecoder().decode([String: [String: Int]].self, from: bytes) == intervals)
        XCTAssertTrue(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try Data("broken".utf8).write(to: url)
        try fixture.reopen()
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertNil(try fixture.repairStart())
        let next = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
        XCTAssertEqual(next.namespace, order.namespace)
        XCTAssertGreaterThan(next.sequence, order.sequence)
        let batch = try fixture.batch([(fixture.a, 1)])
        XCTAssertThrowsError(try fixture.outbox.prepareProjectionRawBatches(
            [batch], order: next, receiverBindingID: fixture.receiver, typeCode: fixture.type,
            fallbackStart: fixture.a, end: fixture.end, calendar: fixture.calendar))
        try bytes.write(to: url)
        try fixture.outbox.prepareObservationOrder(for: nil)
        XCTAssertTrue(try fixture.indexFiles().isEmpty)
        XCTAssertNil(try fixture.manifest()["projectionIndex"])
    }

    func testLostOrReplacedIndexReferenceCannotRetireHistoryOrPermitDowngrade() throws {
        for damage in ["typo", "missing", "null", "different", "both", "wrongType"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            _ = try fixture.prepareAnchoredSteps()
            let original = try XCTUnwrap(fixture.indexFiles().first)
            let bytes = try Data(contentsOf: original)
            XCTAssertNotEqual(try fixture.outbox.downgradeReadiness(), .ready)
            XCTAssertThrowsError(try FileOutbox.assertReadableByLegacyV3Reader(directory: fixture.directory))
            var broken = try fixture.manifest()
            let reference = try XCTUnwrap(broken.removeValue(forKey: "projectionIndex"))
            if damage == "both" { broken.removeValue(forKey: "projectionIndexSeal") }
            if damage == "typo" { broken["projectionIndey"] = reference }
            if damage == "null" { broken["projectionIndex"] = NSNull() }
            if damage == "wrongType" {
                broken["projectionIndex"] = 3
                broken["version"] = 4
            }
            if damage == "different" {
                let digest = String(repeating: "a", count: 64)
                try Data("{}".utf8).write(to: fixture.directory.appendingPathComponent(".projection-intervals-" + digest))
                broken["projectionIndex"] = digest
            }
            try fixture.writeManifest(broken)
            if damage == "wrongType" {
                XCTAssertEqual(try fixture.outbox.downgradeReadiness(), .hold(.v4Manifest))
            }
            XCTAssertThrowsError(try fixture.outbox.pendingItems(), damage)
            XCTAssertThrowsError(try fixture.reopen(), damage)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), damage)
            XCTAssertEqual(try? Data(contentsOf: original), bytes, damage)
            XCTAssertEqual(try fixture.manifest() as NSDictionary, broken as NSDictionary)
        }
    }

    func testUncommittedIndexCannotReplaceLiveHistoryOrSurviveConfirmedDisconnect() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
        let id = UUID()
        _ = try fixture.prepareAnchoredSteps(ids: [id])
        let sequence = fixture.directory.appendingPathComponent(".fifo-sequence")
        let before = try Data(contentsOf: sequence)
        let active = try XCTUnwrap(fixture.indexFiles().first)
        let bytes = try Data(contentsOf: active)
        _ = try fixture.prepareAnchoredSteps(ids: [UUID()])
        let staged = try XCTUnwrap(fixture.indexFiles().first)
        XCTAssertNotEqual(staged, active)
        // Recreate the cut after the second index rename but before FIFO publication.
        try bytes.write(to: active)
        try before.write(to: sequence, options: .atomic)
        try fixture.reopen()
        XCTAssertEqual(Set(try fixture.indexFiles()), [active, staged])
        try Data("corrupt".utf8).write(to: active)
        try fixture.reopen()
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        try bytes.write(to: active)
        XCTAssertEqual(try Data(contentsOf: sequence), before)
        _ = try fixture.prepareAnchoredSteps(ids: [id])
        XCTAssertEqual(try fixture.indexFiles(), [active])
        XCTAssertEqual(try Data(contentsOf: active), bytes)
        try FileManager.default.removeItem(at: sequence)
        XCTAssertThrowsError(try fixture.reopen())
        XCTAssertEqual(try Data(contentsOf: active), bytes)
        try before.write(to: sequence)
        try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
        try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
        _ = try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .unpaired)
        XCTAssertTrue(try fixture.indexFiles().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sequence.path))
    }

    func testMovedRecordThenLateDeletionReplaysLastIndexedDay() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = UUID()
        for (offset, start) in [fixture.a, fixture.b, nil].enumerated() {
            try fixture.reopen()
            let order = try fixture.outbox.reserveDailyProjectionObservation()
            let changes = HealthKitAnchoredQuantityChanges(typeCode: fixture.type, samples: start.map {
                [.init(uuid: id, typeCode: fixture.type, start: $0, end: $0.addingTimeInterval(60), value: 1)]
            } ?? [], deletedSamples: start == nil ? [.init(uuid: id, typeCode: fixture.type, deletedAt: fixture.end)] : [],
                anchorCursorValue: UUID().uuidString, windowStart: fixture.a, windowEnd: fixture.end)
            _ = try fixture.outbox.prepareProjectionRawBatches(
                GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(changes: changes, generatedAt: fixture.end),
                order: order, receiverBindingID: fixture.receiver, typeCode: fixture.type,
                fallbackStart: fixture.end, end: fixture.end, calendar: fixture.calendar)
            let table = try XCTUnwrap(fixture.manifest()["projectionRepairs"] as? [String: [[String: NSNumber]]])
            let updated = table.values.flatMap { $0 }.filter { $0["sequence"]?.uint64Value == order.sequence }
            let days = updated.compactMap { $0["start"]?.doubleValue }.sorted()
            XCTAssertEqual(days, [[fixture.a], [fixture.a, fixture.b], [fixture.b]][offset].map(\.timeIntervalSinceReferenceDate))
            XCTAssertEqual(try fixture.indexFiles().count, 1)
        }
    }

    func testPrivateResetPreservesObservationOrderForLaterTombstone() throws {
        let id = UUID()
        for stream in ["control", "reset"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
            var orders: [DailyProjectionObservationOrder] = []
            for index in 0...2 {
                if index == 1, stream == "reset" {
                    try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
                    try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
                    _ = try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner))
                    try fixture.reopen()
                    XCTAssertNil(try fixture.repairStart())
                    XCTAssertTrue(try fixture.indexFiles().isEmpty)
                }
                let order = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
                orders.append(order)
                let type = fixture.type
                let changes = HealthKitAnchoredQuantityChanges(
                    typeCode: type, samples: index == 2 ? [] : [
                        .init(uuid: id, typeCode: type, start: fixture.a, end: fixture.b, value: 1)
                    ], deletedSamples: index == 2 ? [.init(uuid: id, typeCode: type, deletedAt: fixture.end)] : [],
                    anchorCursorValue: UUID().uuidString, windowStart: fixture.a, windowEnd: fixture.end
                )
                let batches = GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                    changes: changes, generatedAt: fixture.end
                )
                let observed = try XCTUnwrap(fixture.outbox.prepareProjectionRawBatches(
                    batches, order: order, receiverBindingID: fixture.receiver, typeCode: type,
                    fallbackStart: fixture.a, end: fixture.end, calendar: fixture.calendar
                ).first)
                XCTAssertEqual(observed.deletedRecords.count, index == 2 ? 1 : 0)
                XCTAssertEqual(observed.samples.count, index == 2 ? 0 : 1)
                if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
                    let file = URL(fileURLWithPath: directory).appendingPathComponent("\(stream)-\(index).json")
                    try HealthBridgeBatchEncoder().encode(observed).write(to: file, options: .withoutOverwriting)
                }
            }
            XCTAssertEqual(Set(orders.map(\.namespace)).count, 1)
            XCTAssertLessThan(orders[0].sequence, orders[1].sequence)
            XCTAssertLessThan(orders[1].sequence, orders[2].sequence)
        }
    }

    func testMigrationPreservesLegacyFIFOHighWaterAcrossInterruptedReset() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let legacy = try fixture.outbox.reserveDailyProjectionObservation()
        _ = try fixture.queue([(fixture.a, 6)], order: legacy)
        let next = try XCTUnwrap(try fixture.manifest()["nextSequence"] as? UInt64)
        XCTAssertGreaterThan(next, legacy.sequence + 1)
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
        try fixture.outbox.prepareObservationReset(retaining: owner)
        let file = fixture.outbox.observationURL
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(".fifo-sequence"))
        try fixture.reopen()
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation(for: owner))
        let result = try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner))
        XCTAssertEqual(result.removedPayloadCount, 1)
        let first = try result.outbox.reserveDailyProjectionObservation(for: owner)
        XCTAssertEqual(first.namespace, legacy.namespace)
        XCTAssertEqual(first.sequence, next)
    }

    func testLegacyResetWithoutNamespaceRequiresEverySequenceAccountedFor() throws {
        for missingOrder in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            _ = try fixture.outbox.enqueue(HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make()),
                                           receiverIdentity: fixture.receiver)
            if missingOrder {
                _ = try fixture.outbox.reserveDailyProjectionObservation()
                var damaged = try fixture.manifest()
                damaged.removeValue(forKey: "observationNamespace")
                try fixture.writeManifest(damaged)
            }
            try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
            if missingOrder {
                XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
                XCTAssertTrue(fixture.outbox.destructiveRecoveryIsRequested)
            } else {
                let reset = try FileOutbox.completeConfirmedTerminalReset(
                    directory: fixture.directory, observationReset: .retained(owner)
                )
                XCTAssertEqual(try reset.outbox.reserveDailyProjectionObservation(for: owner).sequence, 2)
            }
        }
    }

    func testInterruptedLegacyResetAccountsForRenamedPrefixAndStagedTailWithoutPublication() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let large = bytes + Data(repeating: 32, count: DeliveryProtocolV1.maxPayloadBytes)
        try fixture.outbox.stageEnqueueSequenceForTesting(
            [bytes, large], receiverIdentity: fixture.receiver, stagedPayloadCount: 2
        )
        let staged = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "staged" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let first = try XCTUnwrap(staged.first)
        let last = try XCTUnwrap(staged.last)
        try FileManager.default.moveItem(at: first, to: first.deletingPathExtension().appendingPathExtension("json"))
        try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
        try fixture.reopen()
        try fixture.outbox.prepareObservationReset(retaining: owner)
        XCTAssertFalse(try fixture.outbox.hasIssuedObservation())
        XCTAssertEqual(try fixture.manifest()["nextSequence"] as? Int, 1)
        XCTAssertTrue(try Data(contentsOf: last) == large)
        XCTAssertFalse(FileManager.default.fileExists(atPath: last.deletingPathExtension().appendingPathExtension("json").path))
        try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
        let reset = try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner))
        XCTAssertTrue(try reset.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try reset.outbox.reserveDailyProjectionObservation(for: owner).sequence, 3)
    }

    func testLegacyResetRejectsAmbiguousStagedEvidence() throws {
        enum Damage: CaseIterable { case foreign, gap, missing, duplicate, reversed, orphan, observation, turn, malformed }
        for damage in Damage.allCases {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            if damage == .gap {
                _ = try fixture.outbox.reserveDailyProjectionObservation()
                var manifest = try fixture.manifest()
                manifest.removeValue(forKey: "observationNamespace")
                try fixture.writeManifest(manifest)
            }
            let batch = try fixture.batch([])
            let observed = try DailyProjectionObservation(
                order: .init(namespace: UUID().uuidString.lowercased(), sequence: 1),
                typeCode: fixture.type, statisticsWindow: batch.exportWindow
            ).appending(to: batch)
            let bytes = try HealthBridgeBatchEncoder().encode(damage == .observation ? observed : batch)
            try fixture.outbox.stageEnqueueSequenceForTesting(
                [bytes, damage == .malformed ? Data([1]) : bytes],
                receiverIdentity: damage == .foreign ? "different" : fixture.receiver,
                stagedPayloadCount: damage == .missing ? 1 : 2
            )
            if damage == .turn {
                var manifest = try fixture.manifest()
                manifest["rawStepsTurn"] = ["binding": fixture.receiver, "connection": "legacy", "generation": 1] as [String: Any]
                try fixture.writeManifest(manifest)
            }
            if damage == .orphan { try bytes.write(to: fixture.directory.appendingPathComponent("orphan.staged")) }
            let files = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "staged" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let last = try XCTUnwrap(files.last)
            let final = last.deletingPathExtension().appendingPathExtension("json")
            if damage == .duplicate { try FileManager.default.copyItem(at: last, to: final) }
            if damage == .reversed { try FileManager.default.moveItem(at: last, to: final) }
            try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
            try fixture.reopen()
            XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner), "\(damage)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path), "\(damage)")
            XCTAssertTrue(fixture.outbox.destructiveRecoveryIsRequested)
        }
    }

    func testMissingLegacyNamespaceCannotHideQueuedStagedOrSplitObservations() throws {
        for location in ["queued", "staged", "split"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            let plain = try fixture.batch([(fixture.a, 6)])
            let observed = try DailyProjectionObservation(
                order: .init(namespace: UUID().uuidString.lowercased(), sequence: 50),
                typeCode: fixture.type, statisticsWindow: plain.exportWindow
            ).appending(to: plain)
            let encoder = HealthBridgeBatchEncoder()
            let payload = try encoder.encode(observed)
            let parent = try fixture.outbox.enqueue(encoder.encode(plain), receiverIdentity: fixture.receiver)
            if location == "split" {
                let children = try fixture.outbox.enqueueSequence(
                    [encoder.encode(plain), encoder.encode(plain)], receiverIdentity: fixture.receiver
                )
                var manifest = try fixture.manifest()
                let digest = String(repeating: "a", count: 64)
                manifest["version"] = 5
                manifest["nutritionSplits"] = [[
                    "parentID": parent.id, "receiverIdentity": fixture.receiver,
                    "supportedID": children[0].id, "remainderID": children[1].id,
                    "parentSHA256": digest, "supportedSHA256": digest, "remainderSHA256": digest,
                    "cursors": [], "supportedAccepted": false, "remainderAccepted": false, "retiringParent": false,
                    "supportedPayload": payload.base64EncodedString(),
                    "remainderPayload": try encoder.encode(plain).base64EncodedString()
                ] as [String: Any]]
                try fixture.writeManifest(manifest)
            } else {
                let destination = location == "queued" ? parent.fileURL
                    : parent.fileURL.deletingPathExtension().appendingPathExtension("staged")
                try payload.write(to: destination, options: .atomic)
            }
            if location != "split" {
                XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation(), location)
            }
            try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
            XCTAssertNoThrow(try fixture.outbox.pendingItems(), location)
            XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner), location)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: parent.fileURL.path))
        }
    }

    func testMissingOrderingStateDoesNotBecomeAFreshInstallation() throws {
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: "synthetic-receiver")
        for marker in ["clear", "terminal", "none"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let fifo = fixture.directory.appendingPathComponent(".fifo-sequence")
            try FileManager.default.removeItem(at: fifo)
            switch marker {
            case "clear": try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
            case "terminal": try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
            default: break
            }
            try fixture.reopen()
            _ = try fixture.outbox.pendingItems()
            if marker != "none" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: fifo.path))
                XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner))
                XCTAssertTrue(fixture.outbox.destructiveRecoveryIsRequested)
            } else {
                XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: owner))
                XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation(for: owner))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
        }
    }

    func testLegacyNamespaceWithoutUnambiguousMatchingBindingStaysPrivate() throws {
        for evidence in ["none", "foreign", "mixed"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            let order = try fixture.outbox.reserveDailyProjectionObservation()
            if evidence != "none" {
                try fixture.note(try fixture.batch([]), order: order, receiver: "previous-binding")
            }
            if evidence == "mixed" { try fixture.note(try fixture.batch([]), order: order) }
            XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: owner))
            try FileOutbox.beginTerminalResetRequest(directory: fixture.directory)
            XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
        }
    }

    func testOnlyFreshEnrollmentAcceptsEmptyLegacyProjectionTables() throws {
        for hasEvidence in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "new-installation", receiverBindingID: fixture.receiver)
            var manifest = try fixture.manifest()
            manifest["nextSequence"] = 2
            for field in ["projectionIntervals", "projectionHistory", "projectionRepairs", "projectionCompleted", "projectionProbes"] {
                manifest[field] = [String: Any]()
            }
            if hasEvidence {
                let key = [fixture.receiver, "apple_health.phone", fixture.type].joined(separator: "\n")
                manifest["projectionHistory"] = [key: fixture.a.timeIntervalSinceReferenceDate]
            }
            try fixture.writeManifest(manifest)
            XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: owner))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
            if hasEvidence {
                XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
            } else {
                XCTAssertNoThrow(try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
                try fixture.reopen()
                XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation(for: owner).sequence, 2)
            }
        }
    }

    func testLegacyCounterMustExceedAllProjectionEvidence() throws {
        for field in ["projectionRepairs", "projectionCompleted", "outstanding", "acknowledged", "queued"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
            var manifest = try fixture.manifest()
            manifest["nextSequence"] = 50
            try fixture.writeManifest(manifest)
            if field == "queued" {
                let delivery = try fixture.queue([(fixture.a, 6)])
                let observed = try DailyProjectionObservation(
                    order: .init(namespace: delivery.order.namespace, sequence: 52), typeCode: fixture.type,
                    statisticsWindow: fixture.batch([]).exportWindow
                ).appending(to: fixture.batch([(fixture.a, 6)]))
                try JSONEncoder().encode(observed).write(to: delivery.item.fileURL, options: .atomic)
            } else {
                if field == "outstanding" || field == "projectionRepairs" {
                    try fixture.noteEmpty(start: fixture.a, end: fixture.end)
                } else {
                    try fixture.accept(fixture.queue([(fixture.a, 6)]))
                }
                manifest = try fixture.manifest()
                if field == "acknowledged" || field == "outstanding" {
                    manifest.removeValue(forKey: "projectionRepairs")
                    manifest.removeValue(forKey: "projectionCompleted")
                    let probes = try XCTUnwrap(manifest["projectionProbes"] as? [String: [String: Any]])
                    XCTAssertNotNil(probes.values.first?[field])
                } else {
                    manifest.removeValue(forKey: "projectionProbes")
                    XCTAssertNotNil(manifest[field])
                }
                manifest["nextSequence"] = 2
                try fixture.writeManifest(manifest)
            }
            XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: owner), field)
            try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
            XCTAssertThrowsError(try fixture.outbox.prepareObservationReset(retaining: owner), field)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
        }
    }

    func testStagedCheckpointHardeningFailureCannotReplacePublishedOrder() throws {
        final class Fault: FileManager, @unchecked Sendable {
            override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
                if path.hasSuffix(".staged") { throw CocoaError(.fileWriteNoPermission) }
                return try super.attributesOfItem(atPath: path)
            }
        }
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
        let url = fixture.outbox.observationURL
        let before = try Data(contentsOf: url)
        let parent = url.deletingLastPathComponent()
        XCTAssertEqual(try parent.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let failing = try FileOutbox(directory: fixture.directory, fileManager: Fault())
        XCTAssertThrowsError(try failing.reserveDailyProjectionObservation(for: owner))
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [url.lastPathComponent])
    }

    func testResetRejectsMissingCorruptAndForeignObservationState() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
        let first = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
        let file = fixture.outbox.observationURL
        let saved = try Data(contentsOf: file)
        let item = try fixture.outbox.enqueue(Data("synthetic".utf8), receiverIdentity: fixture.receiver)
        try FileOutbox.beginDestructiveRecovery(directory: fixture.directory)
        for other in [
            try FileOutbox.ObservationOwner(installationID: "different", receiverBindingID: fixture.receiver),
            try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: "other")
        ] {
            XCTAssertThrowsError(try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(other)))
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner)))
        var damaged = saved
        damaged[0] ^= 1
        try damaged.write(to: file)
        XCTAssertThrowsError(try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner)))
        XCTAssertTrue(fixture.outbox.clearIntentIsActive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.fileURL.path))
        try saved.write(to: file)
        let restored = try FileOutbox.completeConfirmedTerminalReset(directory: fixture.directory, observationReset: .retained(owner))
        let next = try restored.outbox.reserveDailyProjectionObservation(for: owner)
        XCTAssertEqual(next.namespace, first.namespace)
        XCTAssertGreaterThan(next.sequence, first.sequence)
    }

    func testReopenedFIFOBehindCheckpointCannotReuseReservationOrChangeInstallation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = try FileOutbox.ObservationOwner(installationID: "synthetic", receiverBindingID: fixture.receiver)
        try fixture.outbox.prepareObservationOrder(for: owner, freshInstallation: true)
        let old = try fixture.manifest()
        let first = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
        try fixture.writeManifest(old)
        try fixture.reopen()
        let next = try fixture.outbox.reserveDailyProjectionObservation(for: owner)
        XCTAssertEqual(next.namespace, first.namespace)
        XCTAssertGreaterThan(next.sequence, first.sequence)
        let changed = try FileOutbox.ObservationOwner(installationID: "changed", receiverBindingID: fixture.receiver)
        XCTAssertThrowsError(try fixture.outbox.prepareObservationOrder(for: changed))
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation(for: changed))
        let replacement = try FileOutbox.ObservationOwner(installationID: "changed", receiverBindingID: "other")
        try fixture.outbox.prepareObservationOrder(for: replacement, freshInstallation: true)
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation(for: owner))
        let other = try fixture.outbox.reserveDailyProjectionObservation(for: replacement)
        XCTAssertNotEqual(other.namespace, first.namespace)
    }

    func testUnknownRawStepsDeletionStillWidensRepairWithPairedLegacyTombstone() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let deletedID = UUID()

        let batch = try fixture.prepareAnchoredSteps(
            deletions: [HealthKitDeletedStepSample(uuid: deletedID, deletedAt: fixture.end)]
        )

        XCTAssertEqual(batch.deletedRecords.map(\.clientRecordID), [
            "hk-step-sample-\(deletedID.uuidString.lowercased())", "hk-steps-20240310",
        ])
        XCTAssertEqual(try fixture.repairStart(type: "steps"), fixture.a)
        XCTAssertTrue(try fixture.stepRetirementsForLastCompletedDay().isEmpty)
    }

    func testManifestReadObservesSameSizeReplacementAndRejectsInvalidBytes() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var manifest = try fixture.manifest()
        manifest["nextSequence"] = 100
        try fixture.writeManifest(manifest)
        XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation().sequence, 100)
        let url = fixture.directory.appendingPathComponent(".fifo-sequence")
        let prior = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        manifest = try fixture.manifest()
        manifest["nextSequence"] = 201
        try fixture.writeManifest(manifest)
        XCTAssertEqual(try Data(contentsOf: url).count, prior.count)
        try FileManager.default.setAttributes(
            [.modificationDate: try XCTUnwrap(attributes[.modificationDate])],
            ofItemAtPath: url.path
        )
        XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation().sequence, 201)
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation())
    }

    func testPartialWindowRetainsACKedMissingDayAcrossACKRestartAndStrictlyNewerCoverage() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let seed = try fixture.queue([(fixture.a, 6), (fixture.b, 6)])
        XCTAssertNil(try fixture.repairStart())
        try fixture.accept(seed)
        try fixture.noteEmpty(start: fixture.a, end: fixture.b)
        XCTAssertEqual(try fixture.repairStart(), fixture.a)

        let partial = try fixture.queue([(fixture.a, 7)])
        XCTAssertTrue(partial.retirements.isEmpty)
        XCTAssertEqual(try fixture.repairStart(), fixture.a)
        try fixture.accept(partial)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        try fixture.reopen()
        XCTAssertEqual(try fixture.repairStart(), fixture.b)

        let equal = try fixture.queue([(fixture.b, 9)], order: partial.order, start: fixture.b)
        XCTAssertTrue(equal.retirements.isEmpty)
        try fixture.accept(equal)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        let older = try fixture.queue([(fixture.b, 9)], order: seed.order, start: fixture.b)
        try fixture.accept(older)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)

        let recovered = try fixture.queue([(fixture.b, 9)], start: fixture.b)
        XCTAssertEqual(recovered.retirements, [fixture.type: 1])
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        XCTAssertThrowsError(try fixture.outbox.recordDirectUploadAccepted(
            itemID: recovered.item.id, receiverIdentity: "unrelated-receiver"
        ))
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        try fixture.accept(recovered)
        try fixture.reopen()
        XCTAssertNil(try fixture.repairStart())
        try fixture.note(try fixture.batch([], start: fixture.b), order: partial.order, start: fixture.b)
        XCTAssertNil(try fixture.repairStart(), "An older empty observation cannot reopen newer ACKed coverage.")
        try fixture.note(try fixture.batch([], start: fixture.b), order: recovered.order, start: fixture.b)
        XCTAssertNil(try fixture.repairStart(), "Equal-order unknown cannot replace an ACKed completed observation.")
    }

    func testOnlyACKedCompletedZeroBecomesKnownNotBlankIncompleteOpenOrUnacceptedDays() throws {
        for mode in ["zero", "blank", "incomplete", "open", "unaccepted"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let values: [(Date, Double)] = mode == "blank" ? [(fixture.a, 6)] : [(fixture.a, 6), (fixture.b, 0)]
            let seed = try fixture.queue(
                values, end: mode == "open" ? fixture.b.addingTimeInterval(3600) : fixture.end,
                incompleteDay: mode == "incomplete" ? fixture.b : nil
            )
            if mode != "unaccepted" { try fixture.accept(seed) }
            let order = try fixture.outbox.reserveDailyProjectionObservation()
            let batch = try fixture.batch([(fixture.a, 7)])
            try fixture.note(batch, order: order)
            XCTAssertEqual(try fixture.repairStart(), mode == "zero" ? fixture.b : nil, mode)
        }
    }

    func testCompletedEvidenceIsIsolatedByReceiverSourceTypeAndCompletedWindow() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.accept(fixture.queue([(fixture.a, 6), (fixture.b, 6)]))
        let otherSource = HealthBridgeSource(sourceKey: "synthetic.other", name: "Synthetic", kind: .phone)
        for (receiver, source, type, end) in [
            ("other-receiver", fixture.source, fixture.type, fixture.end),
            (fixture.receiver, otherSource, fixture.type, fixture.end),
            (fixture.receiver, fixture.source, "energy", fixture.end),
            (fixture.receiver, fixture.source, fixture.type, fixture.b),
        ] {
            let order = try fixture.outbox.reserveDailyProjectionObservation()
            let batch = try fixture.batch([(fixture.a, 7)], type: type, source: source, end: end)
            _ = try XCTUnwrap(
                GenericQuantityCoveragePolicy.canonicalTypeCode(for: type) == type
                    && HealthKitTypeCatalog.entry(for: type) != nil
                    && batch.sources.map(\.sourceKey) == [source.sourceKey]
                    && batch.samples.count == 1
                    && batch.samples.allSatisfy({ $0.typeCode == type && $0.sourceKey == source.sourceKey })
                    ? true : nil,
                "SETUP: isolation requires supported canonical samples matching the requested source and type."
            )
            try fixture.note(batch, order: order, receiver: receiver, type: type, end: end)
            XCTAssertNil(try fixture.outbox.projectionRepairStart(
                receiverBindingID: receiver, sourceKey: source.sourceKey, typeCodes: [type]
            ))
        }
        XCTAssertNil(try fixture.repairStart())
        let partial = try fixture.queue([(fixture.a, 7)])
        try fixture.accept(partial)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
    }

    func testIncompleteOrOpenReplacementCannotRetireMissingCompletedDayBeforeRealNewZeroACK() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.accept(fixture.queue([(fixture.a, 6), (fixture.b, 6)]))
        let incomplete = try fixture.queue([(fixture.a, 7), (fixture.b, 0)], incompleteDay: fixture.b)
        XCTAssertTrue(incomplete.retirements.isEmpty)
        try fixture.accept(incomplete)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        let open = try fixture.queue([(fixture.a, 7), (fixture.b, 0)], end: fixture.b.addingTimeInterval(3600))
        XCTAssertTrue(open.retirements.isEmpty)
        try fixture.accept(open)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        let zero = try fixture.queue([(fixture.b, 0)], start: fixture.b)
        XCTAssertEqual(zero.retirements, [fixture.type: 1])
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        try fixture.accept(zero)
        XCTAssertNil(try fixture.repairStart())
    }

    func testLegacyOptionalFieldAbsencePreservesActualFIFOReservationAndRepairs() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.accept(fixture.queue([(fixture.a, 6), (fixture.b, 6)]))
        try fixture.noteEmpty(start: fixture.b, end: fixture.end)
        let pending = try fixture.queue([(fixture.a, 7)], end: fixture.b)
        var legacy = try fixture.manifest()
        legacy.removeValue(forKey: "projectionCompleted")
        try fixture.writeManifest(legacy)

        try fixture.reopen()
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [pending.item.id])
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        XCTAssertEqual(try Data(contentsOf: pending.item.fileURL), pending.bytes)
        XCTAssertEqual(try fixture.manifest() as NSDictionary, legacy as NSDictionary)
        let next = try fixture.outbox.reserveDailyProjectionObservation()
        XCTAssertEqual(next.namespace, pending.order.namespace)
        XCTAssertGreaterThan(next.sequence, pending.order.sequence)
        try fixture.accept(pending)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        let partial = try fixture.queue([(fixture.a, 7)])
        try fixture.accept(partial)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)

        let historyOnly = try Fixture()
        defer { historyOnly.remove() }
        try historyOnly.accept(historyOnly.queue([(historyOnly.a, 6), (historyOnly.b, 6)]))
        var old = try historyOnly.manifest()
        old.removeValue(forKey: "projectionCompleted")
        try historyOnly.writeManifest(old)
        try historyOnly.reopen()
        try historyOnly.accept(historyOnly.queue([(historyOnly.a, 7)]))
        XCTAssertNil(try historyOnly.repairStart(), "A legacy history floor cannot prove that B was completed.")
    }

    func testDSTMissingDayUsesExactBoundariesDeduplicatesAndKeepsFullUInt64Fences() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.outbox.reserveDailyProjectionObservation()
        var manifest = try fixture.manifest()
        manifest["nextSequence"] = NSNumber(value: UInt64.max - 8)
        try fixture.writeManifest(manifest)
        try fixture.reopen()
        let seed = try fixture.queue([(fixture.a, 6), (fixture.b, 0)])
        XCTAssertEqual(seed.order.sequence, UInt64.max - 8)
        try fixture.accept(seed)
        let partial = try fixture.queue([(fixture.a, 7)])
        try fixture.note(try fixture.batch([(fixture.a, 7)]), order: partial.order)
        try fixture.accept(partial)
        let key = fixture.receiver + "\n" + fixture.source.sourceKey + "\n" + fixture.type
        let repairs = try XCTUnwrap((try fixture.manifest()["projectionRepairs"] as? [String: [[String: Any]]])?[key])
        XCTAssertEqual(repairs.count, 1)
        let repair = try XCTUnwrap(repairs.first)
        let start = try XCTUnwrap(repair["start"] as? Double)
        let end = try XCTUnwrap(repair["end"] as? Double)
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: start), fixture.b)
        XCTAssertEqual(Date(timeIntervalSinceReferenceDate: end), fixture.end)
        XCTAssertEqual(end - start, 23 * 3600)
        XCTAssertEqual((repair["sequence"] as? NSNumber)?.uint64Value, partial.order.sequence)
        let recovered = try fixture.queue([(fixture.b, 9)], start: fixture.b)
        try fixture.accept(recovered)
        XCTAssertNil(try fixture.repairStart())
        XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation().sequence, UInt64.max - 2)
        XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation().sequence, UInt64.max - 1)
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation())
    }

    func testAllEmptyUnknownWindowRemainsConservativeWithoutInventingKnownDays() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.noteEmpty(start: fixture.a, end: fixture.end)
        XCTAssertEqual(try fixture.repairStart(), fixture.a)
        try fixture.reopen()
        XCTAssertEqual(try fixture.repairStart(), fixture.a)
        let aOnly = try fixture.queue([(fixture.a, 6)])
        try fixture.accept(aOnly)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        let bOnly = try fixture.queue([(fixture.b, 0)], start: fixture.b)
        XCTAssertEqual(try fixture.repairStart(), fixture.b)
        try fixture.accept(bOnly)
        XCTAssertNil(try fixture.repairStart())
    }

    func testOnlyAcknowledgedAmbiguityDelaysTheSameScopeAndDeadlineSurvivesRestart() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var now = fixture.end
        func priority(
            at date: Date, generation: Int = 1, history: HealthHistoryDepth = .allAvailable,
            calendar: Calendar? = nil, unlockedAt: Date? = nil,
            binding: String? = nil, source: String? = nil
        ) throws -> FileOutbox.DailyCoverage? {
            try fixture.outbox.dailyCoverage(
                receiverBindingID: binding ?? fixture.receiver, sourceKey: source ?? fixture.source.sourceKey,
                pending: [fixture.type: generation], history: history, now: date,
                calendar: calendar ?? fixture.calendar, unlockedAt: unlockedAt
            )[fixture.type]
        }

        for delay: TimeInterval in [900, 3600, 21600, 21600] {
            let fence = try fixture.queue([], end: now)
            XCTAssertTrue(fence.retirements.isEmpty)
            XCTAssertNotEqual(try priority(at: now), .waitingForCoverage)
            try fixture.accept(fence)
            try fixture.reopen()
            let before = now.addingTimeInterval(delay - 1)
            XCTAssertEqual(try priority(at: before), .waitingForCoverage)
            XCTAssertNil(try priority(at: before, generation: 2))
            XCTAssertNil(try priority(at: before, binding: "other"))
            XCTAssertNil(try priority(at: before, source: "other"))
            XCTAssertEqual(try priority(at: before, history: .lastDays(7)), .changed)
            XCTAssertEqual(try priority(at: before, unlockedAt: before), .changed)
            XCTAssertEqual(try priority(at: now.addingTimeInterval(86400)), .changed)
            var other = fixture.calendar
            other.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
            XCTAssertEqual(try priority(at: before, calendar: other), .changed)
            XCTAssertEqual(try fixture.repairStart(), fixture.a)
            now = now.addingTimeInterval(delay)
            XCTAssertEqual(try priority(at: now), .due)
        }

        let zero = try fixture.queue([(fixture.a, 0), (fixture.b, 0)], end: now)
        XCTAssertEqual(zero.retirements, [fixture.type: 1])
        try fixture.accept(zero)
        try fixture.reopen()
        XCTAssertNil(try priority(at: now))
        XCTAssertNil(try fixture.repairStart())
    }

    func testLegacyOutstandingWorkSurvivesReopenWithoutTreatingOffersAsRawProof() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.outbox.reserveDailyProjectionObservation()
        let proof: [String: Any] = ["binding": fixture.receiver, "connection": "current", "generation": 7]
        var legacy = try fixture.manifest()
        legacy["dailyQuantityTurns"] = ["energy": proof]
        legacy["offeredDailyTurn"] = proof
        try fixture.writeManifest(legacy)
        try fixture.reopen()
        let outstanding = try fixture.outbox.repairState(binding: fixture.receiver, connection: "current")
        XCTAssertEqual(outstanding.outstanding, ["steps", "energy"])
        XCTAssertEqual(outstanding.rawAcknowledged, ["energy": 7])
        legacy["rawStepsTurn"] = proof
        try fixture.writeManifest(legacy)
        try fixture.reopen()
        XCTAssertEqual(try fixture.outbox.repairState(binding: fixture.receiver,
            connection: "current").rawAcknowledged, ["steps": 7, "energy": 7])
        XCTAssertTrue(try fixture.outbox.repairState(binding: fixture.receiver, connection: "other").outstanding.isEmpty)
        XCTAssertTrue(try fixture.outbox.repairState(binding: "other", connection: "current").outstanding.isEmpty)
    }

    private final class Fixture {
        let directory: URL
        var outbox: FileOutbox
        let receiver = "synthetic-receiver"
        let source = HealthBridgeAppleHealthSource.phone
        let type = "basal_energy"
        let calendar: Calendar
        let a: Date
        let b: Date
        let end: Date

        struct Delivery {
            let item: FileOutboxItem
            let order: DailyProjectionObservationOrder
            let retirements: [String: Int]
            let bytes: Data
        }

        init() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var local = Calendar(identifier: .gregorian)
            local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
            let first = try XCTUnwrap(local.date(from: DateComponents(year: 2024, month: 3, day: 9)))
            let second = try XCTUnwrap(local.date(byAdding: .day, value: 1, to: first))
            let last = try XCTUnwrap(local.date(byAdding: .day, value: 1, to: second))
            directory = root
            outbox = try FileOutbox(directory: root)
            calendar = local
            a = first
            b = second
            end = last
        }

        func remove() {
            try? FileManager.default.removeItem(at: outbox.observationURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: directory)
        }
        func reopen() throws { outbox = try FileOutbox(directory: directory) }

        func batch(
            _ values: [(Date, Double)], type: String? = nil, source: HealthBridgeSource? = nil,
            start: Date? = nil, end: Date? = nil, incompleteDay: Date? = nil
        ) throws -> HealthBridgeBatchV1 {
            let actualType = type ?? self.type
            let actualSource = source ?? self.source
            let aggregates = try values.map { day, value in
                HealthKitDailyActivityAggregate(
                    typeCode: actualType, dayStart: day,
                    dayEnd: try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day)),
                    value: value, isComplete: day != incompleteDay,
                    timeZoneIdentifier: calendar.timeZone.identifier
                )
            }
            let batch = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
                aggregates: aggregates, typeCodes: [actualType], windowStart: start ?? a,
                windowEnd: end ?? self.end, generatedAt: end ?? self.end
            ))
            return HealthBridgeBatchV1(
                generatedAt: batch.generatedAt, exportWindow: batch.exportWindow, sources: [actualSource],
                healthTypes: batch.healthTypes, samples: batch.samples.map { sample in
                    HealthBridgeSample(
                        clientRecordID: sample.clientRecordID, sourceKey: actualSource.sourceKey,
                        typeCode: sample.typeCode, startTime: sample.startTime, endTime: sample.endTime,
                        value: sample.value, unit: sample.unit, metadata: sample.metadata
                    )
                }, workouts: [], sleepSessions: [], deletedRecords: [], sync: batch.sync
            )
        }

        func note(
            _ batch: HealthBridgeBatchV1, order: DailyProjectionObservationOrder,
            receiver: String? = nil, type: String? = nil, start: Date? = nil, end: Date? = nil
        ) throws {
            try outbox.noteProjectionStatisticsWindow(
                batch: batch, order: order, receiverBindingID: receiver ?? self.receiver,
                typeCodes: [type ?? self.type], start: start ?? a, end: end ?? self.end, calendar: calendar,
                directGenerations: [type ?? self.type: 1]
            )
        }

        func noteEmpty(start: Date, end: Date) throws {
            let order = try outbox.reserveDailyProjectionObservation()
            try note(try batch([], start: start, end: end), order: order, start: start, end: end)
        }

        func queue(
            _ values: [(Date, Double)], order: DailyProjectionObservationOrder? = nil,
            start: Date? = nil, end: Date? = nil, incompleteDay: Date? = nil
        ) throws -> Delivery {
            let reserved = try order ?? outbox.reserveDailyProjectionObservation()
            let batch = try batch(values, start: start, end: end, incompleteDay: incompleteDay)
            try note(batch, order: reserved, start: start, end: end)
            let observed = try DailyProjectionObservation(
                order: reserved, typeCode: type, statisticsWindow: batch.exportWindow
            ).appending(to: batch)
            let retirements = try outbox.projectionRetirementsCovered(
                [type: 1], batch: observed, order: reserved, receiverBindingID: receiver
            )
            let bytes = try JSONEncoder().encode(observed)
            let item = try XCTUnwrap(outbox.enqueueSequence(
                [bytes], receiverIdentity: receiver, pendingGenerationRetirements: retirements
            ).first)
            return Delivery(item: item, order: reserved, retirements: retirements, bytes: bytes)
        }

        func accept(_ delivery: Delivery) throws {
            if let record = try outbox.recordDirectUploadAccepted(itemID: delivery.item.id, receiverIdentity: receiver) {
                try outbox.acknowledgeFinalizationRecord(record)
            }
        }

        func repairStart(type: String? = nil) throws -> Date? {
            try outbox.projectionRepairStart(
                receiverBindingID: receiver, sourceKey: source.sourceKey, typeCodes: [type ?? self.type]
            )
        }

        func prepareAnchoredSteps(
            ids: [UUID] = [UUID()], deletions: [HealthKitDeletedStepSample] = []
        ) throws -> HealthBridgeBatchV1 {
            let samples = ids.enumerated().map { index, id in
                let start = b.addingTimeInterval(3_600 + Double(index * 60))
                return HealthKitStepSampleSummary(uuid: id, start: start, end: start.addingTimeInterval(60), count: 17)
            }
            let batch = StepCountSyncBatchFactory.makeAnchoredStepBatch(
                stepSamples: samples, deletedStepSamples: deletions, anchorCursorValue: "synthetic-step-anchor",
                windowStart: a, windowEnd: end, generatedAt: end
            )
            let order = try outbox.reserveDailyProjectionObservation()
            return try XCTUnwrap(outbox.prepareProjectionRawBatches(
                [batch], order: order, receiverBindingID: receiver, typeCode: "steps",
                fallbackStart: a, end: end, calendar: calendar
            ).first)
        }

        func stepRetirementsForLastCompletedDay() throws -> [String: Int] {
            let order = try outbox.reserveDailyProjectionObservation()
            let daily = try batch([(b, 4_321)], type: "steps", start: b)
            try note(daily, order: order, type: "steps", start: b)
            return try outbox.projectionRetirementsCovered(
                ["steps": 1], batch: daily, order: order, receiverBindingID: receiver
            )
        }

        func indexFiles() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".projection-intervals-") }
        }

        func manifest() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(".fifo-sequence"))) as? [String: Any])
        }

        func writeManifest(_ value: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
                .write(to: directory.appendingPathComponent(".fifo-sequence"), options: .atomic)
        }
    }
}
