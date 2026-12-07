import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

@MainActor
final class Issue196PredecessorRecoveryTests: XCTestCase {
    private let binding = "receiver-a"
    private let generation = "generation-a"

    func testBeforeAckRecoveryLeavesPayloadAndProgressAlone() async throws {
        let fixture = try Fixture("before-ack")
        defer { fixture.remove() }
        let id = try XCTUnwrap(fixture.archive.ids["sleep-sleep"])
        let state = try fixture.open()
        let recovered = try await state.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation, sleepStore: state.sleep, validate: {}
        )
        XCTAssertFalse(recovered)
        XCTAssertNil(try state.outbox.acceptedFinalizationHold())
        XCTAssertEqual(try state.outbox.uploadablePendingItems(for: binding).map(\.id), [id])
        XCTAssertEqual(try state.background.loadPendingObserverTypeCodeGenerations(), fixture.archive.generations)
        try fixture.assertUnchanged("outbox/\(id).json", "outbox/.enqueue-transaction", "sleep.json",
                                    "sleep.json.pending", "cursors.json", "observer-dirtiness.json")
    }

    func testSleepCutsWithoutExactProofRemainHeldAcrossRestartWithoutRepost() async throws {
        for cut in ["ack-recorded", "payload-unlinked", "fifo-manifest-written", "sleep-pending-unlinked"] {
            let fixture = try Fixture(cut)
            defer { fixture.remove() }
            let id = try XCTUnwrap(fixture.archive.ids["sleep-sleep"])
            let outboxURL = fixture.root.appendingPathComponent("outbox")
            XCTAssertEqual(FileManager.default.fileExists(atPath: outboxURL.appendingPathComponent(id + ".json").path),
                           cut == "ack-recorded", cut)
            for restart in 0..<2 {
                let context = "\(cut), restart=\(restart)"
                let state = try fixture.open()
                let pending = try state.sleep.loadPendingTransition()
                if cut == "sleep-pending-unlinked" {
                    XCTAssertNil(pending, context)
                } else {
                    let tracked = try XCTUnwrap(pending, context)
                    XCTAssertEqual(tracked.outboxItemID, id, context)
                    XCTAssertNotEqual(try state.sleep.loadManifest(), tracked.manifest, context)
                }
                XCTAssertTrue(try state.outbox.pendingItems().isEmpty, context)
                try fixture.assertEmptyFIFO(nextSequence: 2, context: context)
                XCTAssertEqual(try state.outbox.acceptedFinalizationHold()?.reason, .proofMissing, context)
                let recovered = try await state.finalizer.finalizeDirectAcknowledgments(
                    receiverBindingID: binding, receiverGeneration: generation, sleepStore: state.sleep, validate: {}
                )
                XCTAssertFalse(recovered, context)
                XCTAssertTrue(try state.outbox.pendingItems().isEmpty, context)
                try fixture.assertEmptyFIFO(nextSequence: 2, context: context)
                XCTAssertTrue(try state.outbox.hasUncheckedDirectAcknowledgment(
                    itemID: id, receiverBindingID: binding
                ), context)
                XCTAssertEqual(try state.sleep.loadPendingTransition(), pending, context)
                XCTAssertEqual(try state.background.loadPendingObserverTypeCodeGenerations(), fixture.archive.generations, context)
                try fixture.assertUnchanged("outbox/.enqueue-transaction", "sleep.json", "sleep.json.pending",
                                            "cursors.json", "observer-dirtiness.json")
                try await assertNoPost(state.outbox)
            }
        }
    }

    func testPayloadlessSleepWithExactCommittedManifestRecoversOnce() async throws {
        let fixture = try Fixture("sleep-manifest-written")
        defer { fixture.remove() }
        let state = try fixture.open()
        let pending = try XCTUnwrap(state.sleep.loadPendingTransition())
        let id = try XCTUnwrap(fixture.archive.ids["sleep-sleep"])
        XCTAssertEqual(pending.outboxItemID, id)
        XCTAssertEqual(try state.sleep.loadManifest(), pending.manifest)
        XCTAssertNil(try state.outbox.pendingItem(id: id))
        try await assertNoPost(state.outbox)
        let stale = try await state.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: "other-generation", sleepStore: state.sleep, validate: {}
        )
        XCTAssertFalse(stale)
        try fixture.assertUnchanged("outbox/.enqueue-transaction", "sleep.json", "sleep.json.pending",
                                    "cursors.json", "observer-dirtiness.json")
        XCTAssertEqual(try state.background.loadPendingObserverTypeCodeGenerations(), fixture.archive.generations)
        let recovered = try await state.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation, sleepStore: state.sleep, validate: {}
        )
        XCTAssertTrue(recovered)
        let reopened = try fixture.open()
        XCTAssertNil(try reopened.sleep.loadPendingTransition())
        XCTAssertNil(try reopened.outbox.acceptedFinalizationHold())
        XCTAssertNil(try reopened.outbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertTrue(try reopened.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        try fixture.assertUnchanged("sleep.json", "cursors.json")
        let replay = try await reopened.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation, sleepStore: reopened.sleep, validate: {}
        )
        XCTAssertFalse(replay)
        try await assertNoPost(reopened.outbox)
    }

    func testPayloadlessNonSleepReceiptReplaysCursorBoundaryWithoutSleepAuthority() async throws {
        for cut in ["before-cursor", "cursor-written", "transaction-unlinked"] {
            let fixture = try Fixture(cut)
            defer { fixture.remove() }
            let state = try fixture.open()
            let id = try XCTUnwrap(fixture.archive.ids["steps-steps"])
            XCTAssertNil(try state.outbox.pendingItem(id: id), cut)
            XCTAssertEqual(try state.outbox.directFinalizationRecordReady(receiverIdentity: binding)?.itemIDs,
                           cut == "transaction-unlinked" ? nil : [id], cut)
            XCTAssertEqual(try stepsCursor(state), cut == "before-cursor" ? "steps-old" : "steps-new", cut)
            let recovered = try await state.finalizer.finalizeDirectAcknowledgments(
                receiverBindingID: binding, receiverGeneration: generation,
                sleepStore: { XCTFail("Non-Sleep receipt must not consult the Sleep store"); return state.sleep }(),
                validate: {}
            )
            XCTAssertEqual(recovered, cut != "transaction-unlinked", cut)
            let reopened = try fixture.open()
            XCTAssertEqual(try stepsCursor(reopened), "steps-new", cut)
            if cut != "before-cursor" { try fixture.assertUnchanged("cursors.json") }
            XCTAssertNil(try reopened.outbox.directFinalizationRecordReady(receiverIdentity: binding), cut)
            XCTAssertFalse(try reopened.finalizer.finalizeDirectAcknowledgments(receiverBindingID: binding), cut)
            XCTAssertEqual(try reopened.background.loadPendingObserverTypeCodeGenerations(), fixture.archive.generations, cut)
            try fixture.assertUnchanged("observer-dirtiness.json")
            try await assertNoPost(reopened.outbox)
        }
    }

    func testMixedFIFORecoversExactSleepReceiptButNotOtherReadySleep() async throws {
        let fixture = try Fixture("mixed-ready")
        defer { fixture.remove() }
        let olderID = try XCTUnwrap(fixture.archive.ids["mixed-older"])
        let stepsID = try XCTUnwrap(fixture.archive.ids["mixed-steps"])
        let targetID = try XCTUnwrap(fixture.archive.ids["mixed-sleep"])
        let state = try fixture.open()
        XCTAssertEqual(try state.outbox.directFinalizationRecordReady(receiverIdentity: binding)?.itemIDs, [stepsID])
        XCTAssertEqual(try state.sleep.loadPendingTransition()?.outboxItemID, targetID)
        let stepsRecovered = try await state.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation,
            sleepStore: { XCTFail("Earlier non-Sleep ACK must not touch Sleep"); return state.sleep }(), validate: {}
        )
        XCTAssertTrue(stepsRecovered)
        XCTAssertEqual(try stepsCursor(state), "steps-new")
        try fixture.assertUnchanged("sleep.json", "sleep.json.pending", "observer-dirtiness.json")
        XCTAssertEqual(try state.background.loadPendingObserverTypeCodeGenerations(), fixture.archive.generations)

        // Both accepts had identical Sleep payload bytes, but only the later
        // item's ID is named by the committed pending transition.
        for id in [olderID, targetID] {
            let ready = try state.outbox.directFinalizationRecordReady(receiverIdentity: binding) { _, unchecked, _ in
                unchecked.contains(id)
            }
            XCTAssertEqual(ready?.itemIDs, [id])
        }
        let wrongItem = try await state.finalizer.recoverDirectSleepAcknowledgment(
            itemID: olderID, receiverBindingID: binding, receiverGeneration: generation, sleepStore: state.sleep, validate: {}
        )
        XCTAssertFalse(wrongItem)
        try fixture.assertUnchanged("sleep.json", "sleep.json.pending")
        let exactItem = try await state.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation, sleepStore: state.sleep, validate: {}
        )
        XCTAssertTrue(exactItem)
        let reopened = try fixture.open()
        XCTAssertNil(try reopened.sleep.loadPendingTransition())
        try fixture.assertUnchanged("sleep.json")
        XCTAssertTrue(try reopened.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertEqual(try reopened.outbox.directFinalizationRecordReady(receiverIdentity: binding)?.itemIDs, [olderID])
        XCTAssertTrue(try reopened.outbox.hasUncheckedDirectAcknowledgment(itemID: olderID, receiverBindingID: binding))
        XCTAssertEqual(try reopened.outbox.acceptedFinalizationHold()?.reason, .proofMissing)
        let replay = try await reopened.finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: generation, sleepStore: reopened.sleep, validate: {}
        )
        XCTAssertFalse(replay)
        XCTAssertNil(try reopened.cursors.cursorValue(receiverBindingID: binding, sourceKey: "older-sleep-source",
                                                     cursorKind: SleepSyncBatchFactory.anchoredCursorKind))
        XCTAssertEqual(try stepsCursor(reopened), "steps-new")
        try await assertNoPost(reopened.outbox)
    }

    private func stepsCursor(_ state: Fixture.Opened) throws -> String? {
        try state.cursors.cursorValue(receiverBindingID: binding, sourceKey: "steps-source",
                                      cursorKind: StepCountSyncBatchFactory.anchoredCursorKind)
    }

    private func assertNoPost(_ outbox: FileOutbox) async throws {
        try await Self.assertNoPost(directory: outbox.directoryURL, binding: binding)
    }

    private nonisolated static func assertNoPost(directory: URL, binding: String) async throws {
        let coldOutbox = try FileOutbox(directory: directory)
        let result = try await coldOutbox.flushPending(receiverIdentity: binding) { item, _ in
            XCTFail("Previously accepted item was selected for POST: \(item.id)")
        }
        XCTAssertEqual(result.attemptedCount, 0)
    }
}

@MainActor
private final class Fixture {
    struct Archive: Decodable {
        let predecessor: String
        let ids: [String: String]
        let generations: [String: Int]
        let bytes: [Data]
        let cuts: [String: [String: Int]]
    }

    struct Opened {
        let outbox: FileOutbox
        let cursors: FileSyncCursorStore
        let sleep: FileSleepSyncManifestStore
        let background: BackgroundSyncSettingsStore
        var finalizer: OutboxDeliveryCursorFinalizer {
            OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursors, pendingGenerationStore: background)
        }
    }

    private let suite: String
    let root: URL
    let archive: Archive
    private let files: [String: Int]

    init(_ cut: String) throws {
        let resource = try XCTUnwrap(Bundle.module.url(forResource: "Issue196Predecessor", withExtension: "json"))
        archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: resource))
        XCTAssertEqual(archive.predecessor, "8eefdd25cd6bbf5d9949f8efefe8fd4b58721d25")
        files = try XCTUnwrap(archive.cuts[cut])
        suite = "Issue196PredecessorRecovery.\(UUID())"
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        for (path, index) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try archive.bytes[index].write(to: url)
        }
    }

    func open() throws -> Opened {
        Opened(outbox: try FileOutbox(directory: root.appendingPathComponent("outbox")),
               cursors: try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json")),
               sleep: try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json")),
               background: BackgroundSyncSettingsStore(
                   userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                   observerDirtinessStore: FileBackgroundObserverDirtinessStore(
                       fileURL: root.appendingPathComponent("observer-dirtiness.json")
                   )
               ))
    }

    func assertEmptyFIFO(
        nextSequence: UInt64,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let url = root.appendingPathComponent("outbox/.fifo-sequence")
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
            context,
            file: file,
            line: line
        )
        let entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]], context, file: file, line: line)
        XCTAssertTrue(entries.isEmpty, context, file: file, line: line)
        let persistedNextSequence = try XCTUnwrap(
            manifest["nextSequence"] as? NSNumber,
            context,
            file: file,
            line: line
        )
        XCTAssertEqual(persistedNextSequence.uint64Value, nextSequence, context, file: file, line: line)
    }

    func assertUnchanged(_ paths: String..., file: StaticString = #filePath, line: UInt = #line) throws {
        for path in paths {
            let url = root.appendingPathComponent(path)
            if let index = files[path] {
                XCTAssertEqual(try Data(contentsOf: url), archive.bytes[index], path, file: file, line: line)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), path, file: file, line: line)
            }
        }
    }

    func remove() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        XCTAssertNoThrow(try FileManager.default.removeItem(at: root))
    }
}
