import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

@MainActor
final class AnchoredSleepSyncPreparationTests: XCTestCase {
    func testPreparationKeepsMainActorResponsiveWhileProcessingRetainedHistory() async throws {
        let fixture = try makeEstablishedHistory()
        let barrier = SleepPreparationResponsivenessBarrier()
        let preparer = AnchoredSleepSyncPreparer(beforePreparation: {
            barrier.blockPreparation()
        })
        barrier.startDriver()

        let preparation = try await preparer.prepare(
            plan: fixture.plan,
            changes: fixture.changes,
            receiverSettingsGeneration: "synthetic-generation",
            historyDepth: .allAvailable,
            generatedAt: fixture.changes.receivedAt
        )

        await barrier.joinDriver()
        let observation = barrier.observation()
        XCTAssertTrue(observation.entered, "Exercise the real transition and encoding boundary.")
        XCTAssertTrue(observation.heartbeatBeforeRelease, "The UI executor must remain available during preparation.")
        let result = try XCTUnwrap(preparation)
        XCTAssertTrue(result.transition.batch.sleepSessions.isEmpty)
        XCTAssertTrue(result.transition.batch.deletedRecords.isEmpty)
        XCTAssertEqual(result.transition.manifest.activeChildSamples, fixture.manifest.activeChildSamples)
        XCTAssertEqual(result.transition.manifest.publishedSessions, fixture.manifest.publishedSessions)
        XCTAssertEqual(result.transition.manifest.nextRevisionSequence, fixture.manifest.nextRevisionSequence)
        XCTAssertEqual(result.transition.manifest.anchorCursorValue, "synthetic-next-anchor")
        XCTAssertEqual(
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: result.payload),
            result.transition.batch
        )
    }

    func testOversizedSleepBaselineAndRevisionFailBeforeJournaling() async throws {
        let fixture = try makeEstablishedHistory()
        let start = fixture.changes.receivedAt
        let children = (0..<60_000).map { index in
            let time = start.addingTimeInterval(Double(index))
            return HealthKitSleepChildSample(uuid: UUID(), stage: "core", start: time, end: time.addingTimeInterval(1))
        }
        let changes = HealthKitAnchoredSleepChanges(
            addedSamples: children, deletedSamples: [], anchorCursorValue: "synthetic-next",
            receivedAt: start.addingTimeInterval(60_001)
        )
        for baseline in [true, false] {
            let plan = AnchoredSleepManifestPlan(
                previousManifest: fixture.manifest, anchorCursorValue: baseline ? nil : fixture.manifest.anchorCursorValue,
                historyStartDate: nil, forceRepublishAll: baseline
            )
            do {
                let result = try await AnchoredSleepSyncPreparer().prepare(
                    plan: plan, changes: changes, receiverSettingsGeneration: "synthetic-generation",
                    historyDepth: .allAvailable, generatedAt: changes.receivedAt
                )
                XCTAssertGreaterThan(try XCTUnwrap(result).payload.count, 5_000_000)
                XCTFail("Oversized Sleep must fail before the caller can journal a transition")
            } catch let error as BatchSizeError {
                XCTAssertEqual(error, .sleepTransitionTooLarge)
                XCTAssertTrue(error.localizedDescription.contains("Sleep"))
            }
        }
    }

    func testSleepBaselineAndRevisionUseIdenticalBytesOnBothRoutes() async throws {
        let fixture = try makeEstablishedHistory()
        let generation = "synthetic-generation"
        let date = fixture.changes.receivedAt
        let reservation = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil,
            sourceKey: "apple_health.phone.00000000-0000-4000-8000-000000000001", baselineResetEpoch: 7,
            identityNamespace: UUID()
        )
        let removed = try XCTUnwrap(fixture.manifest.activeChildSamples.first)
        var manifest = reservation
        for (index, changes) in [
            HealthKitAnchoredSleepChanges(addedSamples: fixture.manifest.activeChildSamples, deletedSamples: [],
                                          anchorCursorValue: "synthetic-baseline", receivedAt: date),
            HealthKitAnchoredSleepChanges(addedSamples: [removed], deletedSamples: [.init(uuid: removed.uuid, deletedAt: date)],
                                          anchorCursorValue: "synthetic-revision", receivedAt: date)
        ].enumerated() {
            let plan = SleepSyncBatchFactory.manifestPlan(manifest, receiverSettingsGeneration: generation,
                historyDepth: .allAvailable, requestedHistoryStartDate: nil)
            func prepare(mailbox: Bool) async throws -> AnchoredSleepSyncPreparation {
                let prepared = try await AnchoredSleepSyncPreparer().prepare(
                    plan: plan, changes: changes, receiverSettingsGeneration: generation,
                    historyDepth: .allAvailable, generatedAt: date, mailbox: mailbox
                )
                return try XCTUnwrap(prepared)
            }
            let direct = try await prepare(mailbox: false)
            let mailbox = try await prepare(mailbox: true)
            XCTAssertTrue(direct.payload == mailbox.payload)
            try DeliveryProtocolV1.validatePayload(mailbox.payload)
            manifest = direct.transition.manifest
            XCTAssertEqual(manifest.baselineResetEpoch, 7)
            XCTAssertTrue(manifest.anchorCursorValue == changes.anchorCursorValue)
            XCTAssertEqual(direct.transition.batch.deletedRecords.count, index)
            if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
                let url = URL(fileURLWithPath: directory).appendingPathComponent("sleep-\(index).json")
                try direct.payload.write(to: url, options: .withoutOverwriting)
            }
        }
    }

    #if canImport(HealthKit)
    func testSleepPageConfirmationCountsRawRowsAndRequiresProgress() throws {
        let limit = HealthKitSleepReader.pageLimit(hasAnchor: true)
        XCTAssertEqual(limit, 500)
        XCTAssertFalse(HealthKitSleepReader.needsConfirmation(
            limit: HealthKitSleepReader.pageLimit(hasAnchor: false), added: 1001, deleted: 0
        ))
        for (added, deleted, full) in [(499, 0, false), (500, 0, true), (350, 150, true),
                                      (1, 0, false), (0, 500, true), (0, 0, false)] {
            let successor = HealthKitSleepReader.needsConfirmation(limit: limit, added: added, deleted: deleted)
            XCTAssertEqual(successor, full)
            let page = HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: "synthetic-page",
                receivedAt: Date(timeIntervalSince1970: 1_800_000_000), mayHaveMoreChanges: successor
            )
            if full {
                XCTAssertThrowsError(try HealthKitSleepReader.validatePage(page, after: "synthetic-page"))
            } else {
                XCTAssertNoThrow(try HealthKitSleepReader.validatePage(page, after: "synthetic-page"))
            }
        }
    }
    #endif

    func testReceiverSizedSleepBaselineAndTwoDeletionPages() async throws {
        let generation = "synthetic-generation"
        let start = Date(timeIntervalSince1970: 1_300_000_000)
        let now = start.addingTimeInterval(3_651 * 86_400)
        var manifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil,
            sourceKey: "apple_health.phone.00000000-0000-4000-8000-000000000001", baselineResetEpoch: 7
        )
        var children: [HealthKitSleepChildSample] = []
        for night in 0..<3_650 {
            for index in 0..<(night < 501 ? 1 : 13) {
                let time = start.addingTimeInterval(Double(night * 86_400 + index * 1_200))
                children.append(.init(uuid: UUID(), stage: "core", start: time, end: time.addingTimeInterval(1_200)))
            }
        }
        let deleted = children.prefix(501).map { HealthKitDeletedSleepSample(uuid: $0.uuid, deletedAt: now) }
        for (page, expected) in [3_650, 3_150, 3_149].enumerated() {
            let plan = SleepSyncBatchFactory.manifestPlan(manifest, receiverSettingsGeneration: generation,
                historyDepth: .allAvailable, requestedHistoryStartDate: nil)
            let changes = HealthKitAnchoredSleepChanges(
                addedSamples: page == 0 ? children : [],
                deletedSamples: page == 0 ? [] : Array(page == 1 ? deleted.prefix(500) : deleted.suffix(1)),
                anchorCursorValue: "synthetic-page-\(page)", receivedAt: now, mayHaveMoreChanges: page == 1
            )
            let prepared = try await AnchoredSleepSyncPreparer().prepare(
                plan: plan, changes: changes, receiverSettingsGeneration: generation,
                historyDepth: .allAvailable, generatedAt: now
            )
            let result = try XCTUnwrap(prepared)
            if page == 0 {
                XCTAssertGreaterThan(result.payload.count, 4_000_000)
                XCTAssertLessThanOrEqual(result.payload.count, 5_000_000)
            }
            manifest = result.transition.manifest
            XCTAssertEqual(manifest.publishedSessions.count, expected)
            XCTAssertTrue(manifest.anchorCursorValue == changes.anchorCursorValue)
            XCTAssertEqual(manifest.baselineResetEpoch, 7)
            if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
                let url = URL(fileURLWithPath: directory).appendingPathComponent("sleep-page-\(page).json")
                try result.payload.write(to: url, options: .withoutOverwriting)
            }
        }
    }

    func testCancellationDuringPreparationDoesNotReturnAPreparedTransition() async throws {
        let fixture = try makeEstablishedHistory()
        let barrier = SleepPreparationResponsivenessBarrier()
        let preparer = AnchoredSleepSyncPreparer(beforePreparation: {
            barrier.blockPreparation()
        })
        let operation = Task {
            try await preparer.prepare(
                plan: fixture.plan,
                changes: fixture.changes,
                receiverSettingsGeneration: "synthetic-generation",
                historyDepth: .allAvailable,
                generatedAt: fixture.changes.receivedAt
            )
        }
        barrier.startDriver(onHeartbeat: { operation.cancel() })

        do {
            _ = try await operation.value
            XCTFail("Cancellation must not return a transition for the caller to commit.")
        } catch is CancellationError {
            // The caller retains its previously committed manifest and delivery state.
        }

        await barrier.joinDriver()
        XCTAssertTrue(barrier.observation().entered)
        XCTAssertTrue(barrier.observation().heartbeatBeforeRelease)
    }

    func testForcedBaselinePreservesSessionIdentitiesAndResetCursor() async throws {
        let fixture = try makeEstablishedHistory()
        let plan = AnchoredSleepManifestPlan(
            previousManifest: fixture.manifest,
            anchorCursorValue: nil,
            historyStartDate: nil,
            forceRepublishAll: true
        )
        let result = try await AnchoredSleepSyncPreparer().prepare(
            plan: plan,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: fixture.manifest.activeChildSamples,
                deletedSamples: [],
                anchorCursorValue: "synthetic-baseline-anchor",
                receivedAt: fixture.changes.receivedAt
            ),
            receiverSettingsGeneration: "synthetic-generation",
            historyDepth: .allAvailable,
            generatedAt: fixture.changes.receivedAt
        )

        let preparation = try XCTUnwrap(result)
        XCTAssertEqual(preparation.transition.batch.sleepSessions, fixture.manifest.publishedSessions)
        XCTAssertTrue(preparation.transition.batch.deletedRecords.isEmpty)
        XCTAssertEqual(preparation.transition.batch.sync.cursors.map(\.cursorKind), [
            "anchored_sleep_sync", "anchored_sleep_baseline_reset",
        ])
        XCTAssertEqual(preparation.transition.batch.sync.cursors.map(\.cursorValue), [
            "synthetic-baseline-anchor", "v2:1",
        ])
        XCTAssertEqual(preparation.transition.manifest.nextRevisionSequence, fixture.manifest.nextRevisionSequence)
    }

    func testEmptyForcedBaselineKeepsFullReadPendingWithoutInferringDeletions() async throws {
        let fixture = try makeEstablishedHistory()
        let result = try await AnchoredSleepSyncPreparer().prepare(
            plan: AnchoredSleepManifestPlan(
                previousManifest: fixture.manifest,
                anchorCursorValue: nil,
                historyStartDate: nil,
                forceRepublishAll: true
            ),
            changes: fixture.changes,
            receiverSettingsGeneration: "synthetic-generation",
            historyDepth: .allAvailable,
            generatedAt: fixture.changes.receivedAt
        )

        let preparation = try XCTUnwrap(result)
        XCTAssertTrue(preparation.transition.manifest.baselineResetPending == true)
        XCTAssertTrue(preparation.transition.batch.sleepSessions.isEmpty)
        XCTAssertTrue(preparation.transition.batch.deletedRecords.isEmpty)
        XCTAssertEqual(preparation.transition.manifest.publishedSessions, fixture.manifest.publishedSessions)
    }

    private func makeEstablishedHistory() throws -> (
        manifest: SleepSyncManifest,
        plan: AnchoredSleepManifestPlan,
        changes: HealthKitAnchoredSleepChanges
    ) {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let children = try (0..<288).map { index in
            let day = index / 24
            let intervalStart = start.addingTimeInterval(Double(day * 86_400 + (index % 24) * 1_200))
            return HealthKitSleepChildSample(
                uuid: try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))),
                stage: index.isMultiple(of: 2) ? "core" : "deep",
                start: intervalStart,
                end: intervalStart.addingTimeInterval(1_200)
            )
        }
        let receivedAt = start.addingTimeInterval(13 * 86_400)
        let initial = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: nil,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: children,
                deletedSamples: [],
                anchorCursorValue: "synthetic-initial-anchor",
                receivedAt: receivedAt
            ),
            receiverSettingsGeneration: "synthetic-generation",
            historyDepth: .allAvailable,
            historyStartDate: nil,
            generatedAt: receivedAt
        ))
        XCTAssertEqual(initial.manifest.publishedSessions.count, 12)

        return (
            initial.manifest,
            SleepSyncBatchFactory.manifestPlan(
                initial.manifest,
                receiverSettingsGeneration: "synthetic-generation",
                historyDepth: .allAvailable,
                requestedHistoryStartDate: nil
            ),
            HealthKitAnchoredSleepChanges(
                addedSamples: [],
                deletedSamples: [],
                anchorCursorValue: "synthetic-next-anchor",
                receivedAt: receivedAt.addingTimeInterval(60)
            )
        )
    }
}

private final class SleepPreparationResponsivenessBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let heartbeat = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private var didEnter = false
    private var released = false
    private var heartbeatBeforeRelease = false
    private var heartbeatTask: Task<Void, Never>?

    func blockPreparation() {
        lock.withLock { didEnter = true }
        entered.signal()
        release.wait()
    }

    func startDriver(onHeartbeat: @escaping @MainActor @Sendable () -> Void = {}) {
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { driver.leave() }

            if entered.wait(timeout: .now() + 5) == .success {
                let task = Task { @MainActor [self] in
                    lock.withLock { heartbeatBeforeRelease = !released }
                    onHeartbeat()
                    heartbeat.signal()
                }
                lock.withLock { heartbeatTask = task }
                _ = heartbeat.wait(timeout: .now() + 2)
            }

            lock.withLock { released = true }
            release.signal()
        }
    }

    func joinDriver() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { heartbeatTask }
        await task?.value
    }

    func observation() -> (entered: Bool, heartbeatBeforeRelease: Bool) {
        lock.withLock { (didEnter, heartbeatBeforeRelease) }
    }
}
