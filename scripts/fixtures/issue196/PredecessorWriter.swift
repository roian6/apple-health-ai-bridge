// Fixture generator only. Copy this file to Tests/HealthBridgeCompanionCoreTests/
// in an isolated `git archive 8eefdd25cd6bbf5d9949f8efefe8fd4b58721d25` export.
// Run from that export's ios/HealthBridgeCompanion directory on macOS:
//   HB196_FIXTURE=/absolute/output.json swift test --filter PredecessorWriter/testCapture
// UUIDs are newly allocated on each run; never normalize the emitted store bytes.
import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

@MainActor
final class PredecessorWriter: XCTestCase {
    func testCapture() async throws {
        let output = try XCTUnwrap(ProcessInfo.processInfo.environment["HB196_FIXTURE"])
        var archive = Archive()
        let binding = "receiver-a"
        let generation = "generation-a"
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let steps = try HealthBridgeBatchEncoder().encode(StepCountSyncBatchFactory.makeAnchoredStepBatch(
            changes: HealthKitAnchoredStepChanges(
                stepSamples: [HealthKitStepSampleSummary(
                    uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000196")),
                    start: start, end: start.addingTimeInterval(60), count: 19
                )], deletedStepSamples: [], anchorCursorValue: "steps-new",
                windowStart: start, windowEnd: start.addingTimeInterval(3600)
            ), generatedAt: start.addingTimeInterval(3600)
        ))
        let stepsCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: "steps-source",
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind, cursorValue: "steps-new"
        )
        let olderCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: "older-sleep-source",
            cursorKind: SleepSyncBatchFactory.anchoredCursorKind, cursorValue: "older-new"
        )
        let initial = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable,
            historyStartDate: nil, sourceKey: "sleep-source"
        )
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: initial,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [HealthKitSleepChildSample(
                    uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000197")),
                    stage: "core", start: start, end: start.addingTimeInterval(3600)
                )], deletedSamples: [], anchorCursorValue: "sleep-new", receivedAt: start.addingTimeInterval(7200)
            ), receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil
        ))
        let sleepBytes = try HealthBridgeBatchEncoder().encode(transition.batch)
        let suite = "Issue196.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: workspace) }
        for scenario in ["sleep", "steps", "mixed"] {
            let root = workspace.appendingPathComponent(scenario)
            let observers = BackgroundSyncSettingsStore(userDefaults: defaults,
                observerDirtinessStore: FileBackgroundObserverDirtinessStore(
                    fileURL: root.appendingPathComponent("observer-dirtiness.json")
                ))
            try observers.markPendingObserverTypeCodes(["sleep_analysis"])
            archive.generations = try observers.loadPendingObserverTypeCodeGenerations()
            let outboxURL = root.appendingPathComponent("outbox")
            let fault = UnlinkCut()
            let outbox = try FileOutbox(directory: outboxURL, fileManager: fault)
            let cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
            try cursors.saveCursorValue("steps-old", receiverBindingID: binding,
                sourceKey: stepsCheckpoint.sourceKey, cursorKind: stepsCheckpoint.cursorKind)

            if scenario != "sleep" {
                let item = try XCTUnwrap(outbox.enqueueSequence(
                    [steps], receiverIdentity: binding, cursorCheckpoint: stepsCheckpoint
                ).first)
                archive.ids[scenario + "-steps"] = item.id
                _ = try XCTUnwrap(outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: binding))
                if scenario == "steps" {
                    try archive.capture("before-cursor", root)
                    let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursors)
                    fault.url = outboxURL.appendingPathComponent(".enqueue-transaction")
                    XCTAssertThrowsError(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: binding)) {
                        XCTAssertTrue($0 is UnlinkCut.Stop)
                    }
                    try archive.capture("cursor-written", root)
                    fault.url = nil
                    XCTAssertTrue(try finalizer.finalizeDirectAcknowledgments(receiverBindingID: binding))
                    try archive.capture("transaction-unlinked", root)
                    continue
                }
                // Core control: a cursor-backed Sleep record makes two independent
                // Sleep receipts ready without inventing a second live Sleep journal.
                let older = try XCTUnwrap(outbox.enqueueSequence(
                    [sleepBytes], receiverIdentity: binding, cursorCheckpoint: olderCheckpoint
                ).first)
                archive.ids["mixed-older"] = older.id
                _ = try XCTUnwrap(outbox.recordDirectUploadAccepted(itemID: older.id, receiverIdentity: binding))
            }

            // Match the published App's observer-backed enqueueIfAbsent call
            // (no cursor checkpoint) and its assigned pending transition.
            let sleep = try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json"))
            try sleep.saveManifest(initial)
            let item = try outbox.enqueueIfAbsent(sleepBytes, receiverIdentity: binding,
                pendingGenerationRetirements: archive.generations).item
            archive.ids[scenario + "-sleep"] = item.id
            let pending = SleepSyncPendingTransition(payload: sleepBytes, manifest: transition.manifest,
                receiverBindingID: binding, connectionGeneration: generation, outboxItemID: item.id)
            try sleep.savePendingTransition(pending)
            if scenario == "sleep" {
                try archive.capture("before-ack", root)
                fault.url = item.fileURL
                for (name, after) in [("ack-recorded", false), ("payload-unlinked", true)] {
                    fault.after = after
                    XCTAssertThrowsError(try outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: binding)) {
                        XCTAssertTrue($0 is UnlinkCut.Stop)
                    }
                    try archive.capture(name, root)
                }
                fault.url = nil
            }
            _ = try XCTUnwrap(outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: binding))
            if scenario == "sleep" { try archive.capture("fifo-manifest-written", root) }
            // Compose the ACK writer with the published Sleep store's commit
            // and unlink (separate owners). These are Core boundary controls,
            // not a claim that every cut is one App callback's serial order.
            try sleep.saveManifest(pending.manifest)
            try archive.capture(scenario == "mixed" ? "mixed-ready" : "sleep-manifest-written", root)
            if scenario == "sleep" {
                try sleep.clearPendingTransition(id: pending.id)
                try archive.capture("sleep-pending-unlinked", root)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        var data = try encoder.encode(archive)
        data.append(0x0a)
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}

private struct Archive: Encodable {
    let predecessor = "8eefdd25cd6bbf5d9949f8efefe8fd4b58721d25"
    var ids: [String: String] = [:]
    var generations: [String: Int] = [:]
    var bytes: [Data] = []
    var cuts: [String: [String: Int]] = [:]

    mutating func capture(_ cut: String, _ root: URL) throws {
        let files = FileManager.default
        var tree: [String: Int] = [:]
        for path in try files.subpathsOfDirectory(atPath: root.path).sorted() {
            let url = root.appendingPathComponent(path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let data = try Data(contentsOf: url)
            let index = bytes.firstIndex(of: data) ?? bytes.count
            if index == bytes.count { bytes.append(data) }
            tree[path] = index
        }
        cuts[cut] = tree
    }
}

private final class UnlinkCut: FileManager, @unchecked Sendable {
    struct Stop: Error {}
    var url: URL?
    var after = false

    override func removeItem(at url: URL) throws {
        guard url.path == self.url?.path else { return try super.removeItem(at: url) }
        if after { try super.removeItem(at: url) }
        throw Stop()
    }
}
