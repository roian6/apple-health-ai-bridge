import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class OutboxPendingGenerationFinalizationTests: XCTestCase {
    func testPendingProgressHoldsScopeGenerationAndCursorToReceiver() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxReceiverProgressHoldsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-b", sourceKey: "synthetic-source",
            cursorKind: GenericQuantityForegroundSyncPolicy.cursorKind(for: "heart_rate"),
            cursorValue: "heart-b"
        )
        _ = try outbox.enqueueSequence(
            [Data("synthetic-b".utf8)], receiverIdentity: "receiver-b",
            cursorCheckpoint: checkpoint,
            pendingGenerationRetirements: ["heart_rate": 1]
        )

        let receiverA = try outbox.pendingProgressHolds(
            intersecting: ["heart_rate"], receiverIdentity: "receiver-a"
        )
        let receiverB = try outbox.pendingProgressHolds(
            intersecting: ["heart_rate"], receiverIdentity: "receiver-b"
        )

        XCTAssertTrue(receiverA.generationRetirementTypeCodes.isEmpty)
        XCTAssertTrue(receiverA.cursorCheckpoints.isEmpty)
        XCTAssertEqual(receiverB.generationRetirementTypeCodes, ["heart_rate"])
        XCTAssertEqual(receiverB.cursorCheckpoints, [checkpoint])
    }

    func testPendingProgressHoldsCollectGenerationAndAllCursorsFromOneSnapshot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxPendingProgressHoldsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        let heartCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "heart-anchor",
            cursorValue: "heart-v1"
        )
        let basalCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "basal-anchor",
            cursorValue: "basal-v1"
        )
        _ = try outbox.enqueueSequence(
            [Data("heart".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: heartCheckpoint,
            pendingGenerationRetirements: ["heart_rate": 1]
        )
        _ = try outbox.enqueueSequence(
            [Data("basal".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: basalCheckpoint,
            pendingGenerationRetirements: [:]
        )

        let holds = try outbox.pendingProgressHolds(
            intersecting: Set(["heart_rate", "basal_energy", "sleep_analysis"])
        )

        XCTAssertEqual(holds.generationRetirementTypeCodes, Set(["heart_rate"]))
        XCTAssertEqual(holds.cursorCheckpoints, [heartCheckpoint, basalCheckpoint])
    }

    func testEmptyGenerationHoldQueryDoesNotTouchJournal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxEmptyGenerationHoldTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        try Data("not-a-journal".utf8).write(
            to: root.appendingPathComponent(".enqueue-transaction")
        )

        XCTAssertTrue(try outbox.pendingGenerationRetirementTypeCodes(intersecting: []).isEmpty)
    }

    func testIndependentStagedSequencesFinalizeOwnProgressInFIFOOrder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxPendingGenerationTests-\(UUID().uuidString)")
        let outboxDirectory = root.appendingPathComponent("outbox")
        let cursorURL = root.appendingPathComponent("cursors.json")
        let pendingURL = root.appendingPathComponent("pending.json")
        let suiteName = "OutboxPendingGenerationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let pendingStore = BackgroundSyncSettingsStore(
            userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: pendingURL)
        )
        try pendingStore.markPendingObserverTypeCodes(["heart_rate", "steps"])
        let generations = try pendingStore.loadPendingObserverTypeCodeGenerations()
        let stepsCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "steps-anchor",
            cursorValue: "steps-v1"
        )
        let heartCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "heart-anchor",
            cursorValue: "heart-v1"
        )
        let outbox = try FileOutbox(directory: outboxDirectory)
        let stepsItem = try XCTUnwrap(outbox.enqueueSequence(
            [Data("steps".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: stepsCheckpoint,
            pendingGenerationRetirements: ["steps": try XCTUnwrap(generations["steps"])],
            stepsRawAndDailyCoverage: true
        ).first)
        let heartItem = try XCTUnwrap(outbox.enqueueSequence(
            [Data("heart".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: heartCheckpoint,
            pendingGenerationRetirements: [
                "heart_rate": try XCTUnwrap(generations["heart_rate"]),
            ]
        ).first)
        XCTAssertEqual(try outbox.pendingItems().map(\.id), [stepsItem.id, heartItem.id])
        XCTAssertTrue(try outbox.hasPendingGenerationRetirements([
            "steps": try XCTUnwrap(generations["steps"]),
        ]))
        XCTAssertFalse(try outbox.hasPendingGenerationRetirements(["steps": 2]))
        XCTAssertEqual(
            try outbox.pendingGenerationRetirementTypeCodes(intersecting: Set(["steps"])),
            Set(["steps"])
        )
        XCTAssertEqual(
            try outbox.pendingGenerationRetirementTypeCodes(
                intersecting: Set(["heart_rate", "sleep_analysis"])
            ),
            Set(["heart_rate"])
        )
        XCTAssertTrue(try outbox.pendingGenerationRetirementTypeCodes(
            intersecting: Set(["sleep_analysis"])
        ).isEmpty)

        let cursorStore = try FileSyncCursorStore(fileURL: cursorURL)
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: try FileOutbox(directory: outboxDirectory),
            cursorStore: cursorStore,
            pendingGenerationStore: pendingStore
        )
        XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(
            itemID: heartItem.id,
            receiverBindingID: "receiver-a"
        ))
        XCTAssertNil(try cursorStore.cursorValue(
            receiverBindingID: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "heart-anchor"
        ))
        XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
            itemID: stepsItem.id,
            receiverBindingID: "receiver-a"
        ))
        XCTAssertEqual(
            try cursorStore.cursorValue(
                receiverBindingID: "receiver-a",
                sourceKey: "synthetic-source",
                cursorKind: "steps-anchor"
            ),
            "steps-v1"
        )
        XCTAssertNil(try cursorStore.cursorValue(
            receiverBindingID: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "heart-anchor"
        ))
        XCTAssertEqual(
            try pendingStore.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": try XCTUnwrap(generations["heart_rate"])]
        )

        XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: "receiver-a"
        ))
        XCTAssertEqual(
            try cursorStore.cursorValue(
                receiverBindingID: "receiver-a",
                sourceKey: "synthetic-source",
                cursorKind: "heart-anchor"
            ),
            "heart-v1"
        )
        XCTAssertTrue(try pendingStore.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertTrue(try outbox.pendingGenerationRetirementTypeCodes(
            intersecting: Set(["steps", "heart_rate"])
        ).isEmpty)
    }

    func testLegacyCursorlessRawRetainsStepsAndProvenCursorlessDailyRetiresAfterRelaunch() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StepsCoverageTests-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("outbox")
        let suiteName = "StepsCoverageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let pendingStore = BackgroundSyncSettingsStore(
            userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(
                fileURL: root.appendingPathComponent("pending.json")
            )
        )
        try pendingStore.markPendingObserverTypeCodes(["steps"])
        let original = try pendingStore.loadPendingObserverTypeCodeGenerations()
        let start = Date(timeIntervalSince1970: 1_699_920_000)
        let end = start.addingTimeInterval(86_400)
        let raw = StepCountSyncBatchFactory.makeAnchoredStepBatch(
            changes: HealthKitAnchoredStepChanges(
                stepSamples: [HealthKitStepSampleSummary(
                    uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000058")),
                    start: start, end: start.addingTimeInterval(60), count: 17
                )],
                deletedStepSamples: [], anchorCursorValue: "synthetic-anchor",
                windowStart: start, windowEnd: end
            ),
            generatedAt: end
        )
        let outbox = try FileOutbox(directory: directory)
        let rawItem = try XCTUnwrap(outbox.enqueueSequence(
            [try HealthBridgeBatchEncoder().encode(raw)],
            receiverIdentity: "receiver-a",
            pendingGenerationRetirements: original
        ).first)
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(
            contentsOf: directory.appendingPathComponent(".enqueue-transaction")
        )) as? [String: Any])
        XCTAssertEqual(journal["version"] as? Int, 2)
        let transaction = try XCTUnwrap((journal["transactions"] as? [[String: Any]])?.first)
        XCTAssertNil(transaction["cursorCheckpoint"])
        XCTAssertNil(transaction["stepsRawAndDailyCoverage"])
        XCTAssertEqual(transaction["pendingGenerationRetirements"] as? [String: Int], original)
        XCTAssertFalse(try outbox.hasPendingGenerationRetirements(original))
        XCTAssertFalse(try outbox.hasPendingGenerationRetirement(typeCode: "steps", generation: 1))

        let rawRecord = try XCTUnwrap(outbox.recordDirectUploadAccepted(
            itemID: rawItem.id, receiverIdentity: "receiver-a"
        ))
        XCTAssertNil(rawRecord.cursorCheckpoint)
        XCTAssertEqual(rawRecord.pendingGenerationRetirements, original)
        XCTAssertTrue(rawRecord.eligiblePendingGenerationRetirements.isEmpty)
        let relaunched = try FileOutbox(directory: directory)
        let cursorStore = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: relaunched, cursorStore: cursorStore, pendingGenerationStore: pendingStore
        )
        XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: "receiver-a"))
        XCTAssertEqual(try pendingStore.loadPendingObserverTypeCodeGenerations(), original)
        XCTAssertTrue(try relaunched.pendingItems().isEmpty)
        XCTAssertFalse(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: "receiver-a"))

        let daily = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [HealthKitDailyActivityAggregate(
                typeCode: "steps", dayStart: start, dayEnd: end, value: 4_321
            )],
            typeCodes: ["steps"], windowStart: start, windowEnd: end, generatedAt: end
        ))
        let dailyItem = try XCTUnwrap(relaunched.enqueueSequence(
            [try HealthBridgeBatchEncoder().encode(daily)],
            receiverIdentity: "receiver-a",
            pendingGenerationRetirements: original,
            stepsRawAndDailyCoverage: true
        ).first)
        XCTAssertTrue(try relaunched.hasPendingGenerationRetirements(original))
        let dailyRecord = try XCTUnwrap(relaunched.recordDirectUploadAccepted(
            itemID: dailyItem.id, receiverIdentity: "receiver-a"
        ))
        XCTAssertNil(dailyRecord.cursorCheckpoint)
        XCTAssertEqual(dailyRecord.stepsRawAndDailyCoverage, true)
        XCTAssertEqual(dailyRecord.eligiblePendingGenerationRetirements, original)
        XCTAssertEqual(try pendingStore.loadPendingObserverTypeCodeGenerations(), original)
        let recoveredFinalizer = OutboxDeliveryCursorFinalizer(
            outbox: try FileOutbox(directory: directory), cursorStore: cursorStore,
            pendingGenerationStore: pendingStore
        )
        XCTAssertTrue(try recoveredFinalizer.finalizeDirectAcknowledgments(receiverBindingID: "receiver-a"))
        XCTAssertTrue(try pendingStore.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertTrue(try FileOutbox(directory: directory).pendingItems().isEmpty)
        XCTAssertFalse(try recoveredFinalizer.finalizeDirectAcknowledgments(receiverBindingID: "receiver-a"))
    }

    func testRetirementTokensSurviveRelaunchWithoutCursorAndBecomeReadyAfterWholeSequence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxPendingGenerationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let retirements = ["heart_rate": 7]
        let initial = try FileOutbox(directory: directory)
        let items = try initial.enqueueSequence(
            [Data("one".utf8), Data("two".utf8)],
            receiverIdentity: "receiver-a",
            pendingGenerationRetirements: retirements
        )

        let firstAcceptance = try FileOutbox(directory: directory)
            .recordDirectUploadAccepted(
                itemID: items[0].id,
                receiverIdentity: "receiver-a"
            )
        XCTAssertNil(firstAcceptance)

        let finalAcceptance = try XCTUnwrap(
            FileOutbox(directory: directory).recordDirectUploadAccepted(
                itemID: items[1].id,
                receiverIdentity: "receiver-a"
            )
        )
        XCTAssertNil(finalAcceptance.cursorCheckpoint)
        XCTAssertEqual(finalAcceptance.pendingGenerationRetirements, retirements)
    }

    func testFinalizerCommitsProgressRetiresOnlyMatchingGenerationsAndIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxPendingGenerationTests-\(UUID().uuidString)")
        let outboxDirectory = root.appendingPathComponent("outbox")
        let cursorURL = root.appendingPathComponent("cursors.json")
        let pendingURL = root.appendingPathComponent("pending.json")
        let suiteName = "OutboxPendingGenerationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let pendingStore = BackgroundSyncSettingsStore(
            userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: pendingURL)
        )
        try pendingStore.markPendingObserverTypeCodes([
            "heart_rate", "oxygen_saturation",
        ])
        let retirements = try pendingStore.loadPendingObserverTypeCodeGenerations()
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "receiver-a",
            sourceKey: "synthetic-source",
            cursorKind: "synthetic-anchor",
            cursorValue: "anchor-v2",
            coreLaneUploadProof: .steps
        )
        let outbox = try FileOutbox(directory: outboxDirectory)
        let item = try XCTUnwrap(outbox.enqueueSequence(
            [Data("payload".utf8)],
            receiverIdentity: "receiver-a",
            cursorCheckpoint: checkpoint,
            pendingGenerationRetirements: retirements
        ).first)
        try pendingStore.markPendingObserverTypeCodes(["heart_rate"])

        let cursorStore = try FileSyncCursorStore(fileURL: cursorURL)
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: try FileOutbox(directory: outboxDirectory),
            cursorStore: cursorStore,
            proofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            pendingGenerationStore: pendingStore
        )
        XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
            itemID: item.id,
            receiverBindingID: "receiver-a"
        ))

        XCTAssertEqual(
            try cursorStore.cursorValue(
                receiverBindingID: checkpoint.receiverIdentity,
                sourceKey: checkpoint.sourceKey,
                cursorKind: checkpoint.cursorKind
            ),
            checkpoint.cursorValue
        )
        XCTAssertTrue(
            CoreLaneUploadProofStore(userDefaults: defaults).hasUploadedRecords(
                lane: .steps,
                receiverBindingID: checkpoint.receiverIdentity
            )
        )
        XCTAssertEqual(
            try pendingStore.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": 2]
        )

        let relaunched = OutboxDeliveryCursorFinalizer(
            outbox: try FileOutbox(directory: outboxDirectory),
            cursorStore: cursorStore,
            proofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            pendingGenerationStore: pendingStore
        )
        XCTAssertFalse(try relaunched.recordDirectReceiverAcceptance(
            itemID: item.id,
            receiverBindingID: "receiver-a"
        ))
        XCTAssertEqual(
            try pendingStore.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": 2]
        )
    }
}
