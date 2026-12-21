import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class AutomaticSyncContinuationTests: XCTestCase {
    @MainActor
    func testJournalUpgradeCorruptSidecarAndUncertainReplacement() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let url = root.appendingPathComponent("pending")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        func open() -> BackgroundSyncSettingsStore {
            BackgroundSyncSettingsStore(userDefaults: defaults,
                observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: url))
        }
        try Data(#"{"version":1,"generations":{"active_energy":7}}"#.utf8).write(to: url)
        try Data("{".utf8).write(to: url.appendingPathExtension("schedule"))
        let original = try open().loadPendingObserverTypeCodeGenerations()
        XCTAssertEqual(original, ["energy": 7])
        let store = open()
        let next = try store.admitObserver("energy")
        XCTAssertEqual(next, 8)
        try open().clearPendingObserverTypeCodes(matching: original, typeCodes: ["energy"])
        XCTAssertEqual(try open().loadPendingObserverTypeCodeGenerations(), ["energy": 8])
        try open().clearPendingObserverTypeCodes(matching: ["energy": 8], typeCodes: ["energy"])
        defaults.set(["energy": 7], forKey: "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations")
        XCTAssertEqual(try open().admitObserver("energy"), 9)
        try Data("{".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try open().loadPendingObserverTypeCodeGenerations())
        XCTAssertThrowsError(try open().admitObserver("energy"))
        store.recordMissedObserver(scope: "a")
        XCTAssertFalse(open().needsObserverRecovery(scope: "b"))
        XCTAssertThrowsError(try open().recoverMissedObserver(scope: "a", eligible: ["steps"]))
        XCTAssertTrue(open().needsObserverRecovery(scope: "a"))
        try Data(#"{"version":1,"generations":{"energy":9}}"#.utf8).write(to: url, options: .atomic)
        try open().recoverMissedObserver(scope: "a", eligible: ["steps"])
        XCTAssertFalse(open().needsObserverRecovery(scope: "a"))
        XCTAssertEqual(try open().loadPendingObserverTypeCodeGenerations(), ["energy": 9, "steps": 1])
    }

    @MainActor
    func testOneReadBudgetsRotateEvenAfterRepeatedDeferralAndNewSteps() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let lanes = ["steps", "heart_rate", "weight", "energy", "hydration", "workouts"]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let initial = BackgroundSyncSettingsStore(userDefaults: defaults)
        try initial.markPendingObserverTypeCodes(Array(lanes.prefix(4)))
        try initial.markPendingObserverTypeCodes(Array(lanes.suffix(2)))
        var reads: [String] = []
        for minute in [0, 5, 15, 60, 360, 361, 362, 363, 364] {
            let store = BackgroundSyncSettingsStore(userDefaults: defaults)
            let tick = now.addingTimeInterval(Double(minute * 60))
            let stale = store.pendingObserverTypeCodeGenerations
            store.noteReadFailure(for: ["steps"], now: tick)
            store.noteReadFailure(for: ["steps"], now: tick)
            try store.markPendingObserverTypeCodes(["steps"])
            try store.clearPendingObserverTypeCodes(matching: stale, typeCodes: ["steps"])
            XCTAssertNotNil(store.readyGenerations(store.pendingObserverTypeCodeGenerations, now: tick)["steps"])
            var budget = minute == 0 ? 0 : 1
            let engine = AutomaticSyncEngine(pendingStore: store, processType: { lane, pending in
                reads.append(lane)
                budget -= 1
                return .retryableReadFailureCovering(pending.filter { $0.key == lane })
            }, canStartAutomaticRead: { budget > 0 })
            try await engine.requestRun(reason: .directProcessing)
            XCTAssertEqual(budget, 0)
        }
        XCTAssertEqual(Set(reads), Set(lanes))
    }

    @MainActor
    func testAdmissionFailureBeforeAndAfterAtomicReplacementPreservesRecoveryIntent() throws {
        final class Faults: FileManager, @unchecked Sendable {
            var before = false
            override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                          attributes: [FileAttributeKey: Any]? = nil) throws {
                if before { throw CocoaError(.fileWriteUnknown) }
                try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
            }
            override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let url = root.appendingPathComponent("pending")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let disk = FileBackgroundObserverDirtinessStore(fileURL: url)
        try disk.saveGenerations(["heart_rate": 1])
        let faults = Faults()
        let store = BackgroundSyncSettingsStore(userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: url, fileManager: faults))
        for before in [true, false] {
            faults.before = before
            XCTAssertThrowsError(try store.admitObserver("heart_rate"))
            store.recordMissedObserver(scope: "scope")
            XCTAssertEqual(try disk.loadGenerations()["heart_rate"], before ? 1 : 2)
        }
        let recovered = BackgroundSyncSettingsStore(userDefaults: defaults, observerDirtinessStore: disk)
        try recovered.recoverMissedObserver(scope: "scope", eligible: ["heart_rate"])
        XCTAssertEqual(try disk.loadGenerations()["heart_rate"], 3)
        XCTAssertFalse(recovered.needsObserverRecovery(scope: "scope"))
        try recovered.ensureSleepRead(afterFullPage: true)
        XCTAssertTrue(try recovered.hasSleepSuccessor())
        try recovered.markPendingObserverTypeCodes(["sleep_analysis"])
        try recovered.clearPendingObserverTypeCodes(matching: ["sleep_analysis": 1], typeCodes: ["sleep_analysis"])
        XCTAssertTrue(try recovered.hasSleepSuccessor())
        try recovered.clearPendingObserverTypeCodes(matching: ["sleep_analysis": 2], typeCodes: ["sleep_analysis"])
        XCTAssertFalse(try recovered.hasSleepSuccessor())
    }

    @MainActor
    func testInvalidPrimaryGenerationIsUnavailable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"version":1,"generations":{"heart_rate":0}}"#.utf8).write(to: url)
        XCTAssertThrowsError(try FileBackgroundObserverDirtinessStore(fileURL: url).loadGenerations())
    }

    @MainActor
    func testRawAndRepairRotationSurvivesIndependentAttemptsAndHighWater() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let active = ["steps", "energy"]
        let rare = ["distance_downhill_snow_sports", "nike_fuel"]
        let types = active + rare
        let store = BackgroundSyncSettingsStore(userDefaults: defaults)
        try store.markPendingObserverTypeCodes(types)
        func plan() -> [AutomaticReadJob] {
            let owner = BackgroundSyncSettingsStore(userDefaults: defaults)
            return owner.readPlan(raw: owner.automaticSyncTypeCodesInContinuationOrder(types),
                                  daily: Set(types), proven: Set(active)).jobs
        }
        let initial = plan()
        XCTAssertEqual(initial.map(\.type), ["energy", "steps", "energy", "steps"] + rare + rare)
        XCTAssertEqual(initial.map(\.daily), [false, false, true, true, false, false, true, true])
        XCTAssertTrue(AutomaticReadPlan.highWater(files: 8, bytes: 0))
        XCTAssertTrue(AutomaticReadPlan.highWater(files: 1, bytes: 8_000_000))
        try store.recordAttempt(initial[2], in: types)
        XCTAssertEqual(Array(plan().prefix(2)), Array(initial.prefix(2)))
        XCTAssertEqual(plan()[2], initial[3])
        try store.recordAttempt(initial[0], in: types)
        XCTAssertEqual(plan().first, initial[1])
        XCTAssertEqual(plan()[2], initial[3])
    }

    @MainActor
    func testInterruptedMixedOpportunitiesReachLaterTypesEvenAfterObserverRetiresSuccessor() async throws {
        for retireSuccessor in [false, true] {
            let suiteName = "AutomaticSyncContinuationTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName + ".json")
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: file)
            }
            let dirtiness = FileBackgroundObserverDirtinessStore(fileURL: file)
            let store = BackgroundSyncSettingsStore(userDefaults: defaults, observerDirtinessStore: dirtiness)
            try store.markPendingObserverTypeCodes(["basal_energy", "heart_rate", "sleep_analysis", "workouts"])

            var mixedAttempts: [String] = []
            let engine = AutomaticSyncEngine(
                pendingStore: store,
                processType: { typeCode, _ in
                    if retireSuccessor, typeCode == "heart_rate" {
                        return .noPayload
                    }
                    mixedAttempts.append(typeCode)
                    withUnsafeCurrentTask { $0?.cancel() }
                    // The early lane cannot prove progress. Other lanes can finish
                    // their current operation but get no time for another type.
                    return typeCode == "basal_energy" ? .interruptedRead : .noPayload
                }
            )
            try await engine.requestRun(reason: .scheduledRefresh)
            let afterFirstExpiry = try dirtiness.loadGenerations()
            XCTAssertEqual(afterFirstExpiry, ["basal_energy": 1, "heart_rate": 1, "sleep_analysis": 1, "workouts": 1])

            if retireSuccessor {
                // Retire the saved successor via ACK between opportunities.
                try store.clearPendingObserverTypeCodes(matching: ["heart_rate": 1], typeCodes: ["heart_rate"])
                XCTAssertEqual(try dirtiness.loadGenerations(), ["basal_energy": 1, "sleep_analysis": 1, "workouts": 1])
            }
            let laterOpportunities: [AutomaticSyncReason] = retireSuccessor
                ? [.launchCatchUp, .scheduledRefresh]
                : [.launchCatchUp, .scheduledRefresh, .launchCatchUp]
            for opportunity in laterOpportunities {
                do {
                    try await engine.requestRun(reason: opportunity)
                } catch is CancellationError {
                    // A completed lane retires its generation before the check.
                }
            }

            let expectedAttempts = retireSuccessor
                ? ["basal_energy", "sleep_analysis", "workouts"]
                : ["basal_energy", "heart_rate", "sleep_analysis", "workouts"]
            XCTAssertEqual(mixedAttempts, expectedAttempts, "Observer retired saved successor: \(retireSuccessor)")
            XCTAssertEqual(try dirtiness.loadGenerations(), ["basal_energy": 1])
        }
    }
    @MainActor
    func testDeviceReplaySeparatesProvenRawFromLegacyMissedStatistics() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BackgroundSyncSettingsStore(userDefaults: defaults)
        let catalog = HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
        let front = ["steps", "stand_time", "heart_rate", "energy", "basal_energy", "sleep_analysis"]
        let rare = ["inhaler_usage", "flights_climbed", "hydration", "nike_fuel"]
        let others = catalog.filter { !front.contains($0) && !rare.contains($0) }
        let proven = Set(front + others.prefix(23))
        let dirty = front + Array(others.prefix(14)) + rare + Array(others.dropFirst(23).prefix(29))
        XCTAssertEqual(catalog.count, 72)
        XCTAssertEqual(proven.count, 29)
        XCTAssertEqual(Set(dirty).intersection(proven).count, 20)
        XCTAssertEqual(Set(dirty).subtracting(proven).count, 33)
        try store.markPendingObserverTypeCodes(Array(dirty))
        let key = "healthBridge.backgroundSync.schedule"
        var hints = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        let order = rare + Array(others.prefix(24)) + front + Array(others.dropFirst(24))
        let missed = Array(order.reversed().filter(FileOutbox.projectsDailyActivity).prefix(16))
        XCTAssertEqual(missed.count, 16)
        hints.removeValue(forKey: "cursorVersion")
        hints["order"] = order
        hints["missedDailyTurns"] = missed
        hints["deferredTurns"] = Dictionary(uniqueKeysWithValues: order.prefix(52).map { ($0, 2) })
        defaults.set(try JSONSerialization.data(withJSONObject: hints), forKey: key)
        let pending = try store.loadPendingObserverTypeCodeGenerations()
        let lanes = store.automaticSyncTypeCodesInContinuationOrder(Array(pending.keys))
        let plan = store.readPlan(raw: lanes, daily: Set(missed), proven: proven)
        let raw = plan.jobs.filter { !$0.daily }.map(\.type)
        XCTAssertEqual(Array(plan.jobs.prefix(20)).map(\.type), lanes.filter(proven.contains))
        XCTAssertEqual(Array(raw.prefix(20)), lanes.filter(proven.contains))
        XCTAssertTrue(Set(front).isSubset(of: raw.prefix(20)))
        try store.recordAttempt(AutomaticReadJob("steps"), in: lanes)
        let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        XCTAssertNil(migrated["deferredTurns"])
        XCTAssertNil(migrated["missedDailyTurns"])
        let resumed = store.readPlan(raw: [], daily: Set(missed), proven: proven)
        XCTAssertEqual(resumed.jobs.map(\.type), missed.filter(proven.contains) + missed.filter { !proven.contains($0) })
        XCTAssertEqual(try store.loadPendingObserverTypeCodeGenerations(), pending)
    }

    @MainActor
    func testPreflightAndLockDoNotSpendAnAttempt() async throws {
        for result in [AutomaticSyncTypeResult.blocked, .protectedDataUnavailable, .interruptedRead] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = BackgroundSyncSettingsStore(userDefaults: defaults)
            let lanes = ["heart_rate", "weight"]
            try store.markPendingObserverTypeCodes(lanes)
            let engine = AutomaticSyncEngine(pendingStore: store, processType: { _, _ in result })
            try await engine.requestRun(reason: .scheduledRefresh)
            let reopened = BackgroundSyncSettingsStore(userDefaults: defaults)
            XCTAssertEqual(reopened.automaticSyncTypeCodesInContinuationOrder(lanes).first,
                           result == .interruptedRead ? "weight" : "heart_rate")
            XCTAssertEqual(try reopened.loadPendingObserverTypeCodeGenerations(), ["heart_rate": 1, "weight": 1])
        }
    }
}
