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
        ) throws -> AutomaticReadPriority? {
            try fixture.outbox.projectionProbePriorities(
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
            XCTAssertEqual(try priority(at: now), .probe)
        }

        let zero = try fixture.queue([(fixture.a, 0), (fixture.b, 0)], end: now)
        XCTAssertEqual(zero.retirements, [fixture.type: 1])
        try fixture.accept(zero)
        try fixture.reopen()
        XCTAssertNil(try priority(at: now))
        XCTAssertNil(try fixture.repairStart())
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

        func remove() { try? FileManager.default.removeItem(at: directory) }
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

        func manifest() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(".fifo-sequence"))) as? [String: Any])
        }

        func writeManifest(_ value: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
                .write(to: directory.appendingPathComponent(".fifo-sequence"), options: .atomic)
        }
    }
}
