import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class AutomaticSyncContinuationTests: XCTestCase {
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
        for (files, bytes) in [(4, 0), (1, 8_000_000)] {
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
                                     priorities: priorities, highWater: AutomaticReadPlan.highWater(files: 3, bytes: 7_999_999))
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
