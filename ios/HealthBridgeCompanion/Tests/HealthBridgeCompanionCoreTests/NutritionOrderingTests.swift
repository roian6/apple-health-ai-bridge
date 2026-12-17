import Foundation
import XCTest
#if canImport(HealthBridgeCompanion)
@testable import HealthBridgeCompanion
#else
@testable import HealthBridgeCompanionCore
#endif

final class NutritionOrderingTests: XCTestCase {
    @MainActor
    func testUncertainMixedParentFencesNewerWorkoutThroughReopenAndReselection() async throws {
        for supported in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var outbox = try FileOutbox(directory: root)
            let bytes = try makeBatch(energy: 10, includesNutrition: true)
            let parent = try outbox.enqueue(bytes, receiverIdentity: "synthetic")
            let newer = try outbox.enqueue(makeBatch(energy: 20, includesNutrition: false), receiverIdentity: "synthetic")
            try await outbox.prepareNutritionCompatibility()
            XCTAssertTrue(try outbox.nutritionCompatibleItems(
                for: "synthetic", support: .unknown, protectedItemIDs: [parent.id]
            ).isEmpty)
            try outbox.recordDirectFailure(itemID: parent.id, generation: "g1", status: nil)
            try outbox.recordDirectFailure(itemID: parent.id, generation: "g1", status: 500)
            outbox = try FileOutbox(directory: root)
            try await outbox.prepareNutritionCompatibility()
            XCTAssertTrue(try outbox.nutritionCompatibleItems(for: "synthetic", support: .unknown).isEmpty)
            XCTAssertTrue(try outbox.preparedNutritionItems(
                for: "synthetic", support: .unsupported, admittedItemIDs: [parent.id, newer.id]
            ).isEmpty)
            XCTAssertEqual(try outbox.pendingItems(), [parent, newer])
            XCTAssertEqual(try Data(contentsOf: parent.fileURL), bytes)
            if !supported { try outbox.recordDirectFailure(itemID: parent.id, generation: "g1", status: 422) }
            var workouts: [HealthBridgeWorkout] = []
            for _ in 0..<2 {
                let item = try XCTUnwrap(outbox.nutritionCompatibleItems(
                    for: "synthetic", support: supported ? .supported : .unsupported
                ).first)
                workouts += try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL)).workouts
                try outbox.markUploaded(item)
            }
            XCTAssertEqual(workouts.map(\.clientRecordID), ["synthetic-workout", "synthetic-workout"])
            XCTAssertEqual(workouts.map(\.energyKcal), [10, 20])
        }
    }

    @MainActor
    func testAcceptedChildReleasesConnectionWideAuthHoldBeforeRemainder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        _ = try outbox.enqueue(makeBatch(energy: 10, includesNutrition: true), receiverIdentity: "synthetic")
        let newer = try outbox.enqueue(makeBatch(energy: 20, includesNutrition: false), receiverIdentity: "synthetic")
        try await outbox.prepareNutritionCompatibility()
        let child = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .unsupported).first)
        try outbox.recordDirectFailure(itemID: child.id, generation: "g1", status: 401)
        XCTAssertTrue(try outbox.directUploadWindow([newer], generation: "g1", owned: [], limit: 1).isEmpty)
        try outbox.markUploaded(child)
        let reopened = try FileOutbox(directory: root)
        try await reopened.prepareNutritionCompatibility()
        let selected = try reopened.nutritionCompatibleItems(for: "synthetic", support: .unsupported)
        let window = try reopened.directUploadWindow(selected, generation: "g1", owned: [], limit: 1)
        XCTAssertEqual(window, [newer])
        try reopened.markUploaded(XCTUnwrap(window.first))
        XCTAssertTrue(try reopened.nutritionCompatibleItems(for: "synthetic", support: .unsupported).isEmpty)
    }

    @MainActor
    func testHoldMatchesLogicalSplitOrderAfterReopen() async throws {
        for rejectChild in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let queue = try FileOutbox(directory: root)
            _ = try queue.enqueue(makeBatch(energy: 10, includesNutrition: true), receiverIdentity: "synthetic")
            let newer = try queue.enqueue(makeBatch(energy: 20, includesNutrition: false), receiverIdentity: "synthetic")
            try await queue.prepareNutritionCompatibility()
            let child = try XCTUnwrap(queue.nutritionCompatibleItems(for: "synthetic", support: .unsupported).first)
            if !rejectChild { try queue.markUploaded(child) }
            try queue.recordDirectFailure(itemID: rejectChild ? child.id : newer.id, generation: "g1", status: 422)
            let reopened = try FileOutbox(directory: root)
            XCTAssertEqual(try reopened.directHold(reopened.pendingItems(), generation: "g1"), rejectChild ? .rejected : nil)
            try await reopened.prepareNutritionCompatibility()
            for support in [NutritionSupport.unsupported, .supported] {
                let logical = try reopened.nutritionCompatibleItems(for: "synthetic", support: support, directGeneration: "g1")
                let window = try reopened.directUploadWindow(logical, generation: "g1", owned: [], limit: 1)
                let blocked = rejectChild || support == .unsupported
                XCTAssertEqual(window.isEmpty, blocked)
                XCTAssertEqual(try reopened.directHold(reopened.pendingItems(), generation: "g1"), blocked ? .rejected : nil)
                if let first = window.first {
                    XCTAssertNotEqual(first.id, newer.id)
                    XCTAssertNotEqual(first.id, child.id)
                }
            }
        }
    }

    @MainActor
    func testHoldMatchesUnsplitDietaryAndWorkoutOrder() async throws {
        for rejectDietary in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let queue = try FileOutbox(directory: root)
            let mixed = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: makeBatch(energy: 10, includesNutrition: true))
            let dietary = try queue.enqueue(JSONEncoder().encode(NutritionCompatibility.nutritionRemainder(mixed)),
                                             receiverIdentity: "synthetic")
            let workout = try queue.enqueue(makeBatch(energy: 20, includesNutrition: false), receiverIdentity: "synthetic")
            try queue.recordDirectFailure(itemID: rejectDietary ? dietary.id : workout.id, generation: "g1", status: 422)
            let reopened = try FileOutbox(directory: root)
            try await reopened.prepareNutritionCompatibility()
            for support in [NutritionSupport.unsupported, .supported] {
                let logical = try reopened.nutritionCompatibleItems(for: "synthetic", support: support, directGeneration: "g1")
                let window = try reopened.directUploadWindow(logical, generation: "g1", owned: [], limit: 1)
                let eligible = support == .supported ? !rejectDietary : rejectDietary
                XCTAssertEqual(window, eligible ? [rejectDietary ? workout : dietary] : [])
                XCTAssertEqual(try reopened.directHold(reopened.pendingItems(), generation: "g1"), eligible ? nil : .rejected)
                if !rejectDietary, support == .unsupported {
                    // Neither a new connection nor a new queue can inherit the
                    // earlier negative capability result.
                    try reopened.recordDirectFailure(itemID: workout.id, generation: "g2", status: 422)
                    XCTAssertNil(try reopened.directHold(reopened.pendingItems(), generation: "g2"))
                    try reopened.recordDirectFailure(itemID: workout.id, generation: "g1", status: 422)
                    _ = try reopened.enqueue(makeBatch(energy: 30, includesNutrition: false), receiverIdentity: "synthetic")
                    try await reopened.prepareNutritionCompatibility()
                    XCTAssertNil(try reopened.directHold(reopened.pendingItems(), generation: "g1"))
                }
            }
        }
    }

    @MainActor
    func testCapabilityUpgradeDoesNotReplayAcknowledgedOlderWorkout() async throws {
        // Given acknowledged supported records followed by a newer acknowledged update.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        _ = try outbox.enqueue(makeBatch(energy: 10, includesNutrition: true), receiverIdentity: "synthetic")
        try await outbox.prepareNutritionCompatibility()
        for item in try outbox.nutritionCompatibleItems(for: "synthetic", support: .unsupported) {
            try outbox.markUploaded(item)
        }
        _ = try outbox.enqueue(makeBatch(energy: 20, includesNutrition: false), receiverIdentity: "synthetic")
        try await outbox.prepareNutritionCompatibility()
        for item in try outbox.nutritionCompatibleItems(for: "synthetic", support: .unsupported) {
            try outbox.markUploaded(item)
        }
        let reopened = try FileOutbox(directory: root)
        try await reopened.prepareNutritionCompatibility()

        // When nutrition becomes supported after reopening the durable queue.
        let selected = try reopened.nutritionCompatibleItems(for: "synthetic", support: .supported)
        let batches = try selected.map {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL))
        }

        // Then nutrition is still delivered without replaying stale supported values.
        XCTAssertEqual(batches.flatMap(\.samples).map(\.value), [12])
        XCTAssertTrue(batches.flatMap(\.workouts).isEmpty)
    }

    @MainActor
    func testSplitCheckpointWaitsForBothChildAcceptances() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: "synthetic", sourceKey: "synthetic.phone",
            cursorKind: "dietary_protein", cursorValue: "accepted"
        )
        _ = try outbox.enqueueSequence(
            [makeBatch(energy: 10, includesNutrition: true)],
            receiverIdentity: "synthetic", cursorCheckpoint: checkpoint
        )
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursors)
        try await outbox.prepareNutritionCompatibility()
        let supported = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .unknown).first)

        XCTAssertThrowsError(try outbox.markUploaded(supported))
        XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(
            itemID: supported.id, receiverBindingID: "synthetic"
        ))
        XCTAssertNil(try cursors.cursorValue(
            receiverBindingID: "synthetic", sourceKey: "synthetic.phone", cursorKind: "dietary_protein"
        ))
        let remainder = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .supported).first)
        XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
            itemID: remainder.id, receiverBindingID: "synthetic"
        ))

        XCTAssertEqual(try cursors.cursorValue(
            receiverBindingID: "synthetic", sourceKey: "synthetic.phone", cursorKind: "dietary_protein"
        ), "accepted")
        XCTAssertTrue(try FileOutbox(directory: outbox.directoryURL).pendingItems().isEmpty)
    }

    @MainActor
    func testOrdinaryFinalEntryCompletesTransactionAfterSplitAcceptance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        _ = try outbox.enqueueSequence(
            [makeBatch(energy: 10, includesNutrition: true), makeBatch(energy: 20, includesNutrition: false)],
            receiverIdentity: "synthetic",
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: "synthetic", sourceKey: "synthetic.phone",
                cursorKind: "dietary_protein", cursorValue: "complete"
            )
        )
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursors)
        try await outbox.prepareNutritionCompatibility()
        let supported = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .unknown).first)
        XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(
            itemID: supported.id, receiverBindingID: "synthetic"
        ))
        let remainder = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .supported).first)
        XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(
            itemID: remainder.id, receiverBindingID: "synthetic"
        ))
        let last = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .supported).first)

        let finalized = try finalizer.recordDirectReceiverAcceptance(itemID: last.id, receiverBindingID: "synthetic")

        XCTAssertTrue(finalized)
        XCTAssertEqual(try cursors.cursorValue(
            receiverBindingID: "synthetic", sourceKey: "synthetic.phone", cursorKind: "dietary_protein"
        ), "complete")
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
    }

    @MainActor
    func testSplitRecoversEveryPersistedBoundaryWithoutParentReplay() async throws {
        enum Interrupted: Error { case boundary }
        for boundary in NutritionSplitBoundary.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let outbox = try FileOutbox(directory: root)
            let bytes = try makeBatch(energy: 10, includesNutrition: true)
            let parent = try outbox.enqueue(bytes, receiverIdentity: "synthetic")
            var interrupted = false
            var received: [HealthBridgeBatchV1] = []
            outbox.nutritionSplitFault = {
                if $0 == boundary { interrupted = true; throw Interrupted.boundary }
            }
            do {
                try await outbox.prepareNutritionCompatibility()
                for support: NutritionSupport in [.unsupported, .supported] {
                    if let item = try outbox.nutritionCompatibleItems(for: "synthetic", support: support).first {
                        XCTAssertNotEqual(item.id, parent.id)
                        received.append(try JSONDecoder().decode(
                            HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL)
                        ))
                        try outbox.markUploaded(item)
                    }
                }
                XCTFail("Did not reach \(boundary)")
            } catch Interrupted.boundary {}
            XCTAssertTrue(interrupted)
            if FileManager.default.fileExists(atPath: parent.fileURL.path) {
                XCTAssertEqual(try Data(contentsOf: parent.fileURL), bytes)
            }
            let reopened = try FileOutbox(directory: root)
            try await reopened.prepareNutritionCompatibility()
            for _ in 0..<3 {
                guard let item = try reopened.nutritionCompatibleItems(for: "synthetic", support: .supported).first else { break }
                XCTAssertNotEqual(item.id, parent.id)
                received.append(try JSONDecoder().decode(
                    HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL)
                ))
                try reopened.markUploaded(item)
            }
            XCTAssertEqual(received.flatMap(\.workouts).map(\.energyKcal), [10], "\(boundary)")
            XCTAssertEqual(received.flatMap(\.samples).map(\.value), [12], "\(boundary)")
            XCTAssertTrue(try reopened.pendingItems().isEmpty, "\(boundary)")
        }
    }

    @MainActor
    func testLegacyMixedQueueIsHeldWithoutDeletingOriginal() async throws {
        struct Entry: Codable {
            let sequence: UInt64
            let id: String
            let receiverIdentity: String
        }
        struct Manifest: Codable {
            let version: Int
            let nextSequence: UInt64
            let entries: [Entry]
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        let bytes = try makeBatch(energy: 10, includesNutrition: true)
        let original = try outbox.enqueue(bytes, receiverIdentity: "synthetic")
        let manifestURL = root.appendingPathComponent(".fifo-sequence")
        let legacy = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        try JSONEncoder().encode(legacy).write(to: manifestURL, options: .atomic)
        let reopened = try FileOutbox(directory: root)
        try await reopened.prepareNutritionCompatibility()

        for support: NutritionSupport in [.unknown, .supported] {
            XCTAssertThrowsError(try reopened.nutritionCompatibleItems(for: "synthetic", support: support)) {
                guard case FileOutboxNutritionError.legacyProjectionRequiresRecovery = $0 else {
                    return XCTFail("Unexpected error: \($0)")
                }
            }
        }
        XCTAssertEqual(try Data(contentsOf: original.fileURL), bytes)
        XCTAssertEqual(try reopened.pendingItems().map(\.id), [original.id])
    }

    @MainActor
    func testSplitRejectsPayloadTamperingAndOldReader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        _ = try outbox.enqueue(makeBatch(energy: 10, includesNutrition: true), receiverIdentity: "synthetic")
        try await outbox.prepareNutritionCompatibility()
        let supported = try XCTUnwrap(outbox.nutritionCompatibleItems(for: "synthetic", support: .unknown).first)
        XCTAssertThrowsError(try FileOutbox.assertReadableByLegacyV3Reader(directory: root))

        let manifest = root.appendingPathComponent(".fifo-sequence")
        let original = try Data(contentsOf: manifest)
        var edited = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var entries = try XCTUnwrap(edited["entries"] as? [[String: Any]])
        entries[0]["directPayloadSHA256"] = String(repeating: "a", count: 64)
        edited["entries"] = entries
        try JSONSerialization.data(withJSONObject: edited).write(to: manifest, options: .atomic)
        XCTAssertThrowsError(try FileOutbox(directory: root)) {
            guard case FileOutboxNutritionError.invalidSplit = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        try original.write(to: manifest, options: .atomic)
        try makeBatch(energy: 99, includesNutrition: false).write(to: supported.fileURL, options: .atomic)

        XCTAssertThrowsError(try FileOutbox(directory: root)) {
            guard case FileOutboxNutritionError.invalidSplit = $0 else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
    }

    private func makeBatch(energy: Double, includesNutrition: Bool) throws -> Data {
        try Self.workoutBatch(energy: energy, includesNutrition: includesNutrition,
                              source: HealthBridgeSource(sourceKey: "synthetic.phone", name: "Synthetic Phone", kind: .phone))
    }

    static func workoutBatch(energy: Double, includesNutrition: Bool, source: HealthBridgeSource) throws -> Data {
        let window = HealthBridgeTimeWindow(
            startTime: "2026-10-01T00:00:00Z", endTime: "2026-10-02T00:00:00Z"
        )
        let nutrition = HealthBridgeHealthType(
            typeCode: "dietary_protein", displayName: "Protein", category: .nutrition,
            defaultUnit: "g", sensitivity: .moderate, aliases: []
        )
        let workout = HealthBridgeHealthType(
            typeCode: "workout", displayName: "Workout", category: .workout,
            defaultUnit: "s", sensitivity: .moderate, aliases: []
        )
        let batch = HealthBridgeBatchV1(
            generatedAt: window.endTime, exportWindow: window,
            sources: [source],
            healthTypes: includesNutrition ? [workout, nutrition] : [workout],
            samples: includesNutrition ? [HealthBridgeSample(
                clientRecordID: "synthetic-protein", sourceKey: source.sourceKey, typeCode: "dietary_protein",
                startTime: window.startTime, endTime: window.endTime, value: 12, unit: "g"
            )] : [],
            workouts: [HealthBridgeWorkout(
                clientRecordID: "synthetic-workout", sourceKey: source.sourceKey, workoutType: "running",
                startTime: window.startTime, endTime: window.endTime,
                durationSeconds: 60, energyKcal: energy
            )],
            sleepSessions: [], deletedRecords: [],
            sync: HealthBridgeSyncContext(syncWindow: window, cursors: [])
        )
        return try JSONEncoder().encode(batch)
    }
}
