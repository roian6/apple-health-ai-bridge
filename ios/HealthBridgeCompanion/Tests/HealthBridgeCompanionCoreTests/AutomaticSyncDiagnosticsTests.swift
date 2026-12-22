import XCTest
@testable import HealthBridgeCompanionCore

private final class DiagnosticReplacementFailure: FileManager {
    private(set) var interrupted = false

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        let attributes = try super.attributesOfItem(atPath: path)
        let url = URL(fileURLWithPath: path)
        if url.lastPathComponent.hasPrefix("diagnostic-write-"), !interrupted {
            // Remove the candidate after metadata lookup, before installation.
            try super.removeItem(at: url)
            interrupted = true
        }
        return attributes
    }
}

final class AutomaticSyncDiagnosticsTests: XCTestCase {
    @MainActor
    func testObserverAcknowledgesAtLocalBoundaryBeforeDiagnosticPersistence() async {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let draft = AutomaticSyncDiagnosticDraft(
            reason: .observer(typeCode: HealthBridgeHealthType.sleepAnalysis.typeCode)
        )
        draft.noteRunAccepted()
        draft.noteCompletion(.completed)
        var events: [String] = []
        var resumeContinuation: CheckedContinuation<Void, Never>?
        let startedAt = Date(timeIntervalSince1970: 1_788_000_000)

        let processing = Task { @MainActor in
            await AutomaticSyncObserverEventLifecycle.process(
                startedAt: startedAt,
                now: { startedAt.addingTimeInterval(0.25) },
                admissionHandler: {
                    events.append("admission")
                    return .continueProcessing
                },
                eventHandler: {
                    events.append("continuation started")
                    await withCheckedContinuation { continuation in
                        resumeContinuation = continuation
                    }
                    events.append("continuation finished")
                    return draft
                },
                acknowledge: {
                    events.append("acknowledge")
                    XCTAssertFalse(
                        FileManager.default.fileExists(atPath: fileURL.path),
                        "Diagnostic persistence must not begin before HealthKit is acknowledged."
                    )
                },
                persistDiagnostic: { completedDraft, latency in
                    events.append("persist")
                    completedDraft.noteObserverCompletionLatency(latency)
                    XCTAssertTrue(store.recordFinal(completedDraft.record))
                }
            )
        }

        while resumeContinuation == nil { await Task.yield() }
        XCTAssertEqual(events, ["admission", "continuation started"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        resumeContinuation?.resume()
        await processing.value

        XCTAssertEqual(events, [
            "admission", "continuation started", "continuation finished", "acknowledge", "persist",
        ])
        XCTAssertEqual(store.latestRecord?.observerCompletionLatencyBucket, .underOneSecond)
    }

    @MainActor
    func testObserverAdmissionCanFinishWithoutStartingContinuation() async {
        let draft = AutomaticSyncDiagnosticDraft(
            reason: .observer(typeCode: HealthBridgeHealthType.sleepAnalysis.typeCode)
        )
        var events: [String] = []
        await AutomaticSyncObserverEventLifecycle.process(
            startedAt: Date(timeIntervalSince1970: 1_788_000_000),
            admissionHandler: {
                events.append("admission")
                return .complete(draft)
            },
            eventHandler: {
                events.append("continuation")
                return nil
            },
            acknowledge: { events.append("acknowledge") },
            persistDiagnostic: { _, _ in events.append("persist") }
        )
        XCTAssertEqual(events, ["admission", "acknowledge", "persist"])
    }

    @MainActor
    func testObserverContinuationAcknowledgesAfterAcquisition() async {
        let draft = AutomaticSyncDiagnosticDraft(
            reason: .observer(typeCode: HealthBridgeHealthType.steps.typeCode)
        )
        var events: [String] = []
        await AutomaticSyncObserverEventLifecycle.process(
            startedAt: Date(timeIntervalSince1970: 1_788_000_000),
            admissionHandler: {
                events.append("admission")
                return .continueProcessing
            },
            eventHandler: {
                events.append("acquisition")
                return draft
            },
            acknowledge: { events.append("acknowledge") },
            persistDiagnostic: { _, _ in events.append("persist") }
        )

        XCTAssertEqual(
            events,
            ["admission", "acquisition", "acknowledge", "persist"]
        )
    }

    @MainActor
    func testCompactedMeasuredTailKeepsFinalTimingWhenFullDraftReturns() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = temporaryFileURL()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        let store = AutomaticSyncDiagnosticStore(fileURL: file, preferences: defaults)
        let draft = AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh)
        let types = HealthBridgeBackgroundSync.allKnownBackgroundDeliveryHealthTypes.map(\.typeCode)
        draft.notePlan(typeCodes: Array(types.prefix(11)))
        XCTAssertEqual(draft.record.causalChain?.lanes.count, 11)
        let tail = try XCTUnwrap(draft.record.causalChain?.lanes.last?.typeCode)
        draft.noteOpportunity(.init(app: .background, protectedDataAvailable: true, budgetSeconds: 20,
                                    queued: 1, inFlight: 0, oldestRead: .unknown, oldestSealed: .unknown))
        draft.noteAttempt(typeCode: tail)
        draft.noteQueryStarted()
        draft.noteQuery(.records, newestSampleAge: nil)
        let id = UUID()
        draft.noteQueued(itemIDs: [id], complete: true)
        XCTAssertTrue(store.recordFinal(draft.record))
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.count, 10)
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.last?.typeCode, tail)
        store.updateStage(id.uuidString) { $0.callback(status: 202, metrics: nil, now: Date()) }
        store.noteFinalized(id.uuidString, callback: .now)
        _ = await store.loadPresentation(timings: true)
        XCTAssertEqual(store.latestRecord?.causalChain?.lanes.last?.timing?.stage, .finalized)
        XCTAssertTrue(store.noteDelivery(itemID: id, outcome: .accepted))
        XCTAssertTrue(store.recordFinal(draft.record))
        let lanes = try XCTUnwrap(store.latestRecord?.causalChain?.lanes)
        XCTAssertEqual(lanes.last?.typeCode, tail)
        XCTAssertEqual(lanes.last?.timing?.stage, .finalized)
        XCTAssertEqual(lanes.last?.timing?.response, .success)
        XCTAssertEqual(lanes.last?.delivery, .accepted)
        XCTAssertTrue(lanes.last?.pendingItems.isEmpty == true)
        XCTAssertTrue(lanes.dropLast().allSatisfy { $0.timing == nil })
    }

    @MainActor
    func testStageMeasurementsRequireOptInAndOnlyRecordCatalogLanes() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let url = temporaryFileURL()
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        let store = AutomaticSyncDiagnosticStore(fileURL: url, preferences: defaults)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let types: Set<String> = ["heart_rate", "not-a-type", name]
        store.measure(.observer, types: types, now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        for tick in [0.0, 1.0] {
            store.measure(.pending, types: types, now: now.addingTimeInterval(tick),
                          ages: ["heart_rate": .oneToSixHours])
        }
        _ = await store.loadPresentation(timings: true)
        let saved = try XCTUnwrap(store.measurement(.pending, type: "heart_rate"))
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.latest, now.addingTimeInterval(1))
        XCTAssertEqual(saved.pendingAge, .oneToSixHours)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let stages = try XCTUnwrap(object["stages"] as? [String: Any])
        XCTAssertEqual(Array(stages.keys), ["heart_rate"])
        let fields = try XCTUnwrap(stages["heart_rate"] as? [Any])
        XCTAssertEqual(fields.count, 2)
        let measurement = try XCTUnwrap(fields.last as? [String: Any])
        XCTAssertEqual(Set(measurement.keys), ["count", "latest", "pendingAge"])
    }

    func testLocalEventCountersPersistOnlyOperationBuckets() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: url)
        let events: [AutomaticSyncDiagnosticStore.Event] = [
            .trigger, .lockedRead, .read, .enqueue, .expiration, .acknowledgment,
        ]
        for event in events {
            store.noteEvent(event, now: Date(timeIntervalSince1970: 1799))
            store.noteEvent(event, now: Date(timeIntervalSince1970: 1801))
        }
        let reopened = AutomaticSyncDiagnosticStore(fileURL: url)
        for event in events {
            XCTAssertEqual(reopened.counter(for: event)?.count, 2)
            XCTAssertEqual(reopened.counter(for: event)?.latestQuarterHour, 2)
        }
        let data = try Data(contentsOf: url)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let counters = try XCTUnwrap(object["events"] as? [Any])
        XCTAssertEqual(counters.count, events.count * 2)
        for counter in counters.compactMap({ $0 as? [String: Int] }) {
            XCTAssertEqual(counter, ["count": 2, "latestQuarterHour": 2])
        }
    }

    func testDefaultStoreCapAndAtomicRecovery() throws {
        XCTAssertEqual(AutomaticSyncDiagnosticStore().fileURL.lastPathComponent, "automatic-sync-diagnostics.json")
        for useOverride in [false, true] {
            let file = temporaryFileURL()
            let directory = file.deletingLastPathComponent()
            let files = FileManager.default
            defer { try? files.removeItem(at: directory) }
            func open() -> AutomaticSyncDiagnosticStore {
                if useOverride { return AutomaticSyncDiagnosticStore(fileURL: file, maximumRecordCount: 100) }
                return AutomaticSyncDiagnosticStore(fileURL: file)
            }
            let store = open()
            let ids = (0..<33).map { _ in UUID() }
            for id in ids {
                XCTAssertTrue(store.recordAccepted(makeRecord(runID: id, runOutcome: .accepted, remainingPendingLaneCount: 1)))
                XCTAssertTrue(store.recordFinal(makeRecord(runID: id, remainingPendingLaneCount: 0)))
            }
            let history = open().history
            XCTAssertEqual(history.map(\.runID), Array(ids.dropFirst()))
            XCTAssertTrue(history.allSatisfy { $0.runOutcome == .completed })
            for (url, mode) in [(directory, 0o700), (file, 0o600)] {
                let attributes = try files.attributesOfItem(atPath: url.path)
                XCTAssertEqual(attributes[.posixPermissions] as? Int, mode)
                XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            }
            XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path), ["state.json"])
            let prior = try FileHandle(forReadingFrom: file)
            defer { try? prior.close() }
            let bytes = try Data(contentsOf: file)
            XCTAssertTrue(store.record(makeRecord(remainingPendingLaneCount: 1)))
            XCTAssertEqual(try prior.readToEnd(), bytes, "Replacement must not rewrite the previous inode")
            // Trailing whitespace leaves valid JSON so a decoder error cannot mask an absent size bound.
            for damaged in [bytes + Data(repeating: 32, count: 512 * 1024 + 1 - bytes.count), Data("{".utf8)] {
                try damaged.write(to: file)
                XCTAssertTrue(open().history.isEmpty)
                XCTAssertTrue(open().record(makeRecord(remainingPendingLaneCount: 1)))
                XCTAssertEqual(open().history.count, 1)
            }
            let fault = DiagnosticReplacementFailure()
            let interrupted = AutomaticSyncDiagnosticStore(fileURL: file, fileManager: fault)
            let failed = makeRecord(remainingPendingLaneCount: 1)
            XCTAssertFalse(interrupted.record(failed))
            XCTAssertTrue(fault.interrupted)
            XCTAssertFalse(open().history.contains { $0.runID == failed.runID })
            XCTAssertFalse(try files.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
            XCTAssertTrue(open().record(failed))
            XCTAssertEqual(open().latestRecord?.runID, failed.runID)
        }
    }

    func testHistoryEvictsOldestRecordsAtBound() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(
            fileURL: fileURL,
            maximumRecordCount: 3
        )

        for remaining in 0..<5 {
            XCTAssertTrue(
                store.record(makeRecord(remainingPendingLaneCount: remaining))
            )
        }

        XCTAssertEqual(
            store.history.map(\.remainingPendingLaneCount),
            [2, 3, 4]
        )
    }

    func testMissingAndCorruptFilesRecoverWithoutThrowing() throws {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let missingStore = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        XCTAssertTrue(missingStore.history.isEmpty)

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not-json".utf8).write(to: fileURL, options: .atomic)
        let corruptStore = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        XCTAssertTrue(corruptStore.history.isEmpty)

        XCTAssertTrue(
            corruptStore.record(makeRecord(remainingPendingLaneCount: 1))
        )
        XCTAssertEqual(corruptStore.history.count, 1)
    }

    func testPendingLaneAgeUsesCoarseObservedDurationBuckets() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let firstSeen = Date(timeIntervalSince1970: 1_788_000_000)

        let initial = store.pendingSnapshot(
            pendingTypeCodes: [HealthBridgeHealthType.sleepAnalysis.typeCode],
            now: firstSeen
        )
        let aged = store.pendingSnapshot(
            pendingTypeCodes: [HealthBridgeHealthType.sleepAnalysis.typeCode],
            now: firstSeen.addingTimeInterval(25 * 60 * 60)
        )

        XCTAssertEqual(initial.oldestPendingLaneAgeBucket, .unknown)
        XCTAssertEqual(aged.pendingLaneCount, 1)
        XCTAssertEqual(aged.oldestPendingLane, .sleep)
        XCTAssertEqual(aged.oldestPendingLaneAgeBucket, .oneToThreeDays)
    }

    func testFailureRecoveryKeepsPendingAgeWhenDurableReloadIsUnavailable() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let firstSeen = Date(timeIntervalSince1970: 1_788_000_000)
        _ = store.pendingSnapshot(
            pendingTypeCodes: ["sleep_analysis"],
            now: firstSeen
        )
        let remaining = store.pendingSnapshot(
            pendingTypeCodes: ["sleep_analysis"],
            now: firstSeen.addingTimeInterval(25 * 60 * 60)
        )

        XCTAssertEqual(remaining.pendingLaneCount, 1)
        XCTAssertEqual(remaining.oldestPendingLane, .sleep)
        XCTAssertEqual(remaining.oldestPendingLaneAgeBucket, .oneToThreeDays)
    }

    func testQuantityPendingAgeTracksOnlyTheCoarseLane() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let firstSeen = Date(timeIntervalSince1970: 1_788_000_000)

        _ = store.pendingSnapshot(
            pendingTypeCodes: ["heart_rate"],
            now: firstSeen
        )
        let replacement = store.pendingSnapshot(
            pendingTypeCodes: ["respiratory_rate"],
            now: firstSeen.addingTimeInterval(25 * 60 * 60)
        )

        XCTAssertEqual(replacement.pendingLaneCount, 1)
        XCTAssertEqual(replacement.oldestPendingLane, .quantity)
        XCTAssertEqual(replacement.oldestPendingLaneAgeBucket, .oneToThreeDays)
    }

    func testRecoveryScrubsLegacyNonLanePendingKeysFromDisk() throws {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let fixture = """
        {
          "pendingSinceBucketByLane": {
            "quantity": 1986666,
            "quantity:legacy-deterministic-hash": 1986665
          },
          "records": [],
          "version": 1
        }
        """
        try Data(fixture.utf8).write(to: fileURL, options: .atomic)

        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        XCTAssertTrue(store.history.isEmpty)

        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
                as? [String: Any]
        )
        let pendingKeys = try XCTUnwrap(
            persisted["pendingSinceBucketByLane"] as? [String: Int]
        )
        XCTAssertEqual(Set(pendingKeys.keys), ["quantity"])
    }

    func testLatestLaneRenderingOmitsPrivateValuesAndIdentifiers() {
        let record = makeRecord(remainingPendingLaneCount: 1)

        XCTAssertEqual(
            record.latestLaneSummary,
            "trigger=observer/sleep; admission=accepted; selected=quantity; pending=2; oldest=sleep (observed pending 1–6h); outcome=completed; remaining=1; observer completion=5–30s"
        )
        XCTAssertFalse(record.latestLaneSummary.contains(record.runID.uuidString))
    }

    func testObserverCompletionLatencyUpdatesOnlyTheMatchingRun() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let sleepRunID = UUID()
        let stepsRunID = UUID()
        XCTAssertTrue(
            store.record(
                makeRecord(
                    runID: sleepRunID,
                    triggerLane: .sleep,
                    observerCompletionLatencyBucket: .pending,
                    remainingPendingLaneCount: 2
                )
            )
        )
        XCTAssertTrue(
            store.record(
                makeRecord(
                    runID: stepsRunID,
                    triggerLane: .steps,
                    observerCompletionLatencyBucket: .pending,
                    remainingPendingLaneCount: 1
                )
            )
        )

        XCTAssertTrue(
            store.noteObserverCompletionLatency(7, runID: sleepRunID)
        )

        XCTAssertEqual(
            store.history.map(\.observerCompletionLatencyBucket),
            [.fiveToThirtySeconds, .pending]
        )
    }

    func testAcceptedDeferredAndFailedOutcomesRemainDistinct() {
        let draft = AutomaticSyncDiagnosticDraft(
            reason: .observer(typeCode: HealthBridgeHealthType.sleepAnalysis.typeCode)
        )
        draft.noteRunAccepted()
        XCTAssertEqual(draft.record.runOutcome, .accepted)

        draft.noteCompletion(.deferred)
        XCTAssertEqual(draft.record.runOutcome, .deferred)

        draft.noteCompletion(.failed)
        XCTAssertEqual(draft.record.runOutcome, .failed)
        XCTAssertEqual(draft.record.failure, .unknown)
    }

    func testFailureClassificationSeparatesStageCategoryAndCancellation() {
        for stage in [
            AutomaticSyncDiagnosticFailureStage.read,
            .store,
            .encoding,
            .transport,
        ] {
            XCTAssertEqual(
                AutomaticSyncDiagnosticFailure.classified(
                    stage: stage,
                    isCancellation: false
                ),
                AutomaticSyncDiagnosticFailure(
                    stage: stage,
                    category: .operationFailed
                )
            )
        }
        XCTAssertEqual(
            AutomaticSyncDiagnosticFailure.classified(
                stage: .transport,
                isCancellation: true
            ),
            AutomaticSyncDiagnosticFailure(
                stage: .transport,
                category: .cancellation
            )
        )
        XCTAssertEqual(
            AutomaticSyncDiagnosticFailure.classified(
                stage: .unknown,
                isCancellation: false
            ),
            .unknown
        )
    }

    func testTypedFailureRoundTripsWithoutAnArbitraryErrorStringField() throws {
        let rawPrivateError = "https://private.invalid/path Bearer synthetic-secret"
        let record = makeRecord(
            failure: AutomaticSyncDiagnosticFailure(
                stage: .encoding,
                category: .operationFailed
            ),
            remainingPendingLaneCount: 1
        )

        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(
            AutomaticSyncDiagnosticRecord.self,
            from: data
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let failure = try XCTUnwrap(object["failure"] as? [String: String])

        XCTAssertEqual(decoded.failure, record.failure)
        XCTAssertEqual(failure, ["category": "operation_failed", "stage": "encoding"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(rawPrivateError))
    }

    func testLatestLaneRenderingIncludesOnlyBoundedFailureMetadata() {
        let record = makeRecord(
            failure: AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            remainingPendingLaneCount: 1
        )

        XCTAssertTrue(record.latestLaneSummary.contains("failure=read/operation_failed"))
        XCTAssertFalse(record.latestLaneSummary.contains("NSError"))
        XCTAssertFalse(record.latestLaneSummary.contains("http"))
    }

    func testUnknownFutureFailureEnumsDecodeAsUnknownWithoutDroppingRecord() throws {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let baseData = try JSONEncoder().encode(
            makeRecord(remainingPendingLaneCount: 1)
        )
        var record = try XCTUnwrap(
            JSONSerialization.jsonObject(with: baseData) as? [String: Any]
        )
        record["failure"] = [
            "category": "future_failure_category",
            "stage": "future_failure_stage",
        ]
        let snapshot: [String: Any] = [
            "pendingSinceBucketByLane": [:],
            "records": [record],
            "version": 1,
        ]
        try JSONSerialization.data(withJSONObject: snapshot)
            .write(to: fileURL, options: .atomic)

        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)

        XCTAssertEqual(store.history.count, 1)
        XCTAssertEqual(store.latestRecord?.failure, .unknown)
    }

    func testLegacyJSONWithoutFailureMetadataRetainsItsRecord() throws {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let legacyRecordData = try JSONEncoder().encode(
            makeRecord(remainingPendingLaneCount: 1)
        )
        var legacyRecord = try XCTUnwrap(
            JSONSerialization.jsonObject(with: legacyRecordData) as? [String: Any]
        )
        legacyRecord.removeValue(forKey: "failure")
        let snapshot: [String: Any] = [
            "pendingSinceBucketByLane": [:],
            "records": [legacyRecord],
            "version": 1,
        ]
        try JSONSerialization.data(withJSONObject: snapshot)
            .write(to: fileURL, options: .atomic)

        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)

        XCTAssertEqual(store.history.count, 1)
        XCTAssertNil(store.latestRecord?.failure)
    }

    func testFinalRecordPreservesTypedFailureOnAcceptedCheckpointReplacement() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let runID = UUID()
        XCTAssertTrue(
            store.recordAccepted(
                makeRecord(
                    runID: runID,
                    runOutcome: .accepted,
                    remainingPendingLaneCount: 1
                )
            )
        )

        XCTAssertTrue(
            store.recordFinal(
                makeRecord(
                    runID: runID,
                    runOutcome: .failed,
                    failure: AutomaticSyncDiagnosticFailure(
                        stage: .store,
                        category: .operationFailed
                    ),
                    remainingPendingLaneCount: 1
                )
            )
        )
        XCTAssertEqual(
            store.latestRecord?.failure,
            AutomaticSyncDiagnosticFailure(
                stage: .store,
                category: .operationFailed
            )
        )
    }

    func testFinalRecordReplacesOnlyItsDurableAcceptedCheckpoint() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let acceptedRunID = UUID()
        XCTAssertTrue(
            store.recordAccepted(
                makeRecord(
                    runID: acceptedRunID,
                    runOutcome: .accepted,
                    remainingPendingLaneCount: 2
                )
            )
        )

        XCTAssertTrue(
            store.recordFinal(
                makeRecord(
                    runID: acceptedRunID,
                    runOutcome: .completed,
                    remainingPendingLaneCount: 1
                )
            )
        )

        XCTAssertEqual(store.history.count, 1)
        XCTAssertEqual(store.history.first?.runOutcome, .completed)
    }

    func testSkippedAttemptCannotReplaceAnotherRunsAcceptedCheckpoint() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(fileURL: fileURL)
        let acceptedRunID = UUID()
        let skippedRunID = UUID()
        XCTAssertTrue(
            store.recordAccepted(
                makeRecord(
                    runID: acceptedRunID,
                    runOutcome: .accepted,
                    remainingPendingLaneCount: 2
                )
            )
        )

        XCTAssertTrue(
            store.recordFinal(
                makeRecord(
                    runID: skippedRunID,
                    runOutcome: .skipped,
                    remainingPendingLaneCount: 2
                )
            )
        )

        XCTAssertEqual(store.history.count, 2)
        XCTAssertEqual(store.history[0].runID, acceptedRunID)
        XCTAssertEqual(store.history[0].runOutcome, .accepted)
        XCTAssertEqual(store.history[1].runID, skippedRunID)
        XCTAssertEqual(store.history[1].runOutcome, .skipped)
    }

    func testBoundedHistoryPreservesTheActiveAcceptedCheckpoint() {
        let fileURL = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let store = AutomaticSyncDiagnosticStore(
            fileURL: fileURL,
            maximumRecordCount: 3
        )
        let acceptedRunID = UUID()
        XCTAssertTrue(
            store.recordAccepted(
                makeRecord(
                    runID: acceptedRunID,
                    runOutcome: .accepted,
                    remainingPendingLaneCount: 2
                )
            )
        )

        for _ in 0..<5 {
            XCTAssertTrue(
                store.record(
                    makeRecord(
                        runOutcome: .skipped,
                        remainingPendingLaneCount: 2
                    )
                )
            )
        }

        XCTAssertEqual(store.history.count, 3)
        XCTAssertTrue(store.history.contains(where: { $0.runID == acceptedRunID }))
    }

    private func makeRecord(
        runID: UUID = UUID(),
        triggerLane: AutomaticSyncDiagnosticLane = .sleep,
        runOutcome: AutomaticSyncDiagnosticRunOutcome = .completed,
        observerCompletionLatencyBucket: AutomaticSyncObserverCompletionLatencyBucket = .fiveToThirtySeconds,
        failure: AutomaticSyncDiagnosticFailure? = nil,
        remainingPendingLaneCount: Int
    ) -> AutomaticSyncDiagnosticRecord {
        AutomaticSyncDiagnosticRecord(
            runID: runID,
            wakeSource: .healthKitObserver,
            triggerReason: .observer,
            triggerLane: triggerLane,
            admissionResult: .accepted,
            selectedLane: .quantity,
            pendingLaneCount: 2,
            oldestPendingLane: .sleep,
            oldestPendingLaneAgeBucket: .oneToSixHours,
            runOutcome: runOutcome,
            observerCompletionLatencyBucket: observerCompletionLatencyBucket,
            failure: failure,
            remainingPendingLaneCount: remainingPendingLaneCount
        )
    }

    private func temporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "automatic-sync-diagnostics-\(UUID().uuidString)",
                isDirectory: true
            )
            .appendingPathComponent("state.json")
    }
}
