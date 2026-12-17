import XCTest
@testable import HealthBridgeCompanionCore

final class AutomaticSyncOutboxDiagnosticTests: XCTestCase {
    @MainActor
    func testOptInStageDurationsAreBoundedAndSurviveLateCallbackAndStaleDraft() throws {
        let name = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("diagnostics.json")
        let store = AutomaticSyncDiagnosticStore(fileURL: file, preferences: defaults)
        XCTAssertFalse(store.timingEnabled)
        let legacy = AutomaticSyncDiagnosticDraft(reason: .launchCatchUp)
        XCTAssertTrue(store.record(legacy.record))
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh)
        draft.notePlan([.steps])
        draft.noteOpportunity(.init(
            app: .background, protectedDataAvailable: true, budgetSeconds: 20,
            queued: 4, inFlight: 1, oldestRead: .sixTo24Hours, oldestSealed: .underFifteenMinutes
        ))
        let plan = AutomaticReadPlan(continuation: ["steps", "hydration", "nike_fuel"],
                                     priorities: ["hydration": .waitingForCoverage, "nike_fuel": .probe],
                                     highWater: true)
        draft.noteSelection(plan, highWater: true, held: [])
        draft.noteAttempt(.steps)
        draft.noteQueryStarted()
        draft.noteQuery(.noRecords, newestSampleAge: nil, now: now)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("queue"))
        outbox.automaticSyncDiagnosticStore = store
        outbox.automaticSyncDiagnosticDraft = draft
        let bytes = Data("synthetic-payload synthetic-secret synthetic-anchor synthetic-measurement".utf8)
        let item = try outbox.enqueue(bytes, receiverIdentity: "synthetic-receiver")
        store.noteResume(item.id, file: item.fileURL)
        let restarted = AutomaticSyncDiagnosticStore(fileURL: file, preferences: defaults)
        let metrics = AutomaticSyncNetworkTiming(resume: now, network: now.addingTimeInterval(1),
                                                  responseEnd: now.addingTimeInterval(4))
        XCTAssertTrue(restarted.updateStage(item.id) {
            $0.callback(status: 202, metrics: metrics, now: now.addingTimeInterval(10))
        })
        let callback = ContinuousClock.now
        XCTAssertTrue(restarted.updateStage(item.id) {
            $0.stage = .accepted
            $0.callbackToAcceptanceMS = AutomaticSyncStageTiming.elapsed(since: callback)
        })
        XCTAssertEqual(restarted.latestRecord?.causalChain?.lanes.first?.timing?.stage, .accepted)
        restarted.noteFinalized(item.id, callback: callback)
        XCTAssertTrue(store.recordFinal(draft.record))
        XCTAssertEqual(store.history.first?.runID, legacy.runID)
        let chain = try XCTUnwrap(store.latestRecord?.causalChain)
        XCTAssertEqual(chain.opportunity?.waitingForCoverage, 1)
        XCTAssertEqual(chain.opportunity?.backpressure, 1)
        XCTAssertEqual(chain.opportunity?.eligible, 1)
        let timing = try XCTUnwrap(chain.lanes.first?.timing)
        XCTAssertEqual(timing.stage, .finalized)
        XCTAssertNotNil(timing.queryToSealMS)
        XCTAssertNotNil(timing.sealToResumeMS)
        XCTAssertEqual(timing.resumeToNetworkMS, 1000)
        XCTAssertEqual(timing.networkToResponseMS, 3000)
        XCTAssertEqual(timing.responseToCallbackMS, 6000)
        XCTAssertNotNil(timing.callbackToFinalizeMS)
        XCTAssertEqual(timing.response, .success)
        XCTAssertNil(AutomaticSyncStageTiming.milliseconds(.infinity))
        XCTAssertNil(AutomaticSyncStageTiming.milliseconds(-1))
        XCTAssertEqual(AutomaticSyncOpportunityTiming.age(now.addingTimeInterval(1), now: now, count: 1), .unknown)
        let json = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        for forbidden in ["synthetic-", "https:", "file:", "credential", "cursor", "anchor", "payload", "token"] {
            XCTAssertFalse(json.lowercased().contains(forbidden))
        }
        defaults.set(false, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        XCTAssertFalse(store.updateStage(item.id) { $0.stage = .callback })
    }

    func testRealFIFOEnqueueAndFlushCorrelateAfterRestartWithoutChangingPayload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AutomaticSyncDiagnosticStore(fileURL: directory.appendingPathComponent("diagnostics.json"))
        let outbox = try FileOutbox(directory: directory.appendingPathComponent("outbox"))
        let draft = AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh)
        draft.notePlan([.sleep])
        draft.noteAttempt(.sleep)
        draft.noteQuery(.records, newestSampleAge: 60)
        outbox.automaticSyncDiagnosticStore = store
        outbox.automaticSyncDiagnosticDraft = draft
        let payload = Data("synthetic-payload-must-not-enter-diagnostics".utf8)
        let items = try outbox.enqueueSequence([payload, payload], receiverIdentity: "synthetic-local-binding")
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.first?.outbox, .queued)
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.first?.pendingItems.count, 2)
        XCTAssertEqual(try Data(contentsOf: items[0].fileURL), payload)
        let restarted = try FileOutbox(directory: outbox.directoryURL)
        restarted.automaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore(fileURL: store.fileURL)
        let result = try await restarted.flushPending(receiverIdentity: "synthetic-local-binding") { _, bytes in
            XCTAssertEqual(bytes, payload)
        }
        XCTAssertEqual(result.uploadedCount, 2)
        XCTAssertEqual(store.counter(for: .enqueue)?.count, 1)
        XCTAssertEqual(store.counter(for: .acknowledgment)?.count, 2)
        XCTAssertEqual(store.latestRecord?.runID, draft.runID)
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.first?.delivery, .accepted)
        let json = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
        XCTAssertFalse(json.contains("synthetic-payload"))
        XCTAssertFalse(json.contains("synthetic-local-binding"))
    }

    func testObserverACKOrderingAndDiagnosticFailureDoNotBlockRealFIFO() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try FileOutbox(directory: directory.appendingPathComponent("outbox"))
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data().write(to: blocker)
        let store = AutomaticSyncDiagnosticStore(fileURL: blocker.appendingPathComponent("diagnostics.json"))
        let draft = AutomaticSyncDiagnosticDraft(reason: .observer(typeCode: "sleep_analysis"))
        draft.notePlan([.sleep])
        draft.noteAttempt(.sleep)
        draft.noteQuery(.records, newestSampleAge: nil)
        outbox.automaticSyncDiagnosticStore = store
        outbox.automaticSyncDiagnosticDraft = draft
        _ = try outbox.enqueue(Data("synthetic".utf8), receiverIdentity: "synthetic-binding")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        let result = try await outbox.flushPending(receiverIdentity: "synthetic-binding") { _, _ in }
        XCTAssertEqual(result.uploadedCount, 1)
        XCTAssertEqual(draft.record.causalChain?.lanes.first?.delivery, .accepted)
        XCTAssertFalse(store.recordFinal(draft.record))
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
    }
}
