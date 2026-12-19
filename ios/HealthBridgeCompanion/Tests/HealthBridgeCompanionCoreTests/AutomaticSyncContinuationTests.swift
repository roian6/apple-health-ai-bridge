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
        try initial.admitStaleTypes(for: .scheduledRefresh, eligible: Array(lanes.suffix(2)),
                                   pending: initial.pendingObserverTypeCodeGenerations, now: now)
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
                store.finishDeferredTurn(lane)
                return .deferredCovering(pending.filter { $0.key == lane })
            }, selectReads: { order, pending in
                let plan = AutomaticReadPlan(continuation: order, priorities: try store.speculativeReads(pending),
                    highWater: AutomaticReadPlan.highWater(files: minute == 0 ? 8 : 0, bytes: 0))
                let reserved = store.reserveDeferredTurn(plan.ordered, eligible: Set(plan.ordered))
                return reserved.map { first in [first] + plan.ordered.filter { $0 != first } } ?? plan.ordered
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
    func testHighWaterSuppressesReservedProbesAndChangedGenerationOvertakesDebt() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        func reopen() -> BackgroundSyncSettingsStore {
            BackgroundSyncSettingsStore(userDefaults: defaults, observerDirtinessStore:
                FileBackgroundObserverDirtinessStore(fileURL: root.appendingPathComponent("pending")))
        }
        let store = reopen()
        try store.admitStaleTypes(for: .launchCatchUp, eligible: ["hydration", "flights_climbed"], pending: [:])
        try store.markPendingObserverTypeCodes(["sleep_analysis", "steps", "heart_rate"])
        let changed = ["heart_rate", "sleep_analysis", "steps"]
        for (files, bytes) in [(8, 0), (1, 8_000_000)] {
            let owner = reopen()
            var reads: [String] = []
            let engine = AutomaticSyncEngine(pendingStore: owner, processType: { type, _ in
                reads.append(type)
                return .deferredCovering([type: 1])
            }, selectReads: { order, pending in
                AutomaticReadPlan(continuation: order, priorities: try owner.speculativeReads(pending),
                                  highWater: AutomaticReadPlan.highWater(files: files, bytes: bytes)).ordered
            })
            try await engine.requestRun(reason: .scheduledRefresh)
            XCTAssertEqual(reads, changed)
            XCTAssertEqual(try owner.loadPendingObserverTypeCodeGenerations().count, 5)
            await engine.cancelAndWait()
        }
        try store.markPendingObserverTypeCodes(["hydration"])
        let pending = try store.loadPendingObserverTypeCodeGenerations()
        var priorities = try reopen().speculativeReads(pending)
        XCTAssertEqual(Set(priorities.keys), ["flights_climbed"])
        priorities["distance_swimming"] = .probe
        priorities["nike_fuel"] = .probe
        let plan = AutomaticReadPlan(continuation: ["flights_climbed", "distance_swimming", "nike_fuel", "hydration"],
                                     priorities: priorities, highWater: AutomaticReadPlan.highWater(files: 7, bytes: 7_999_999))
        XCTAssertEqual(plan.ordered, ["hydration", "flights_climbed", "distance_swimming"])
        XCTAssertEqual(plan.deferredProbes, 1)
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
                    return typeCode == "basal_energy" ? .blocked : .noPayload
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
}
