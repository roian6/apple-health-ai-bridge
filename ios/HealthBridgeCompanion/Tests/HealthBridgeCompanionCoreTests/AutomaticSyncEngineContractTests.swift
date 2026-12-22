import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class AutomaticSyncEngineContractTests: XCTestCase {
    @MainActor
    func testGrantsWithSharedDiagnosticIDSettleAtSeparateBoundaries() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let diagnostic = UUID(), first = UUID(), second = UUID()
        let started = BoundedAsyncValueLatch<Void>(), release = BoundedAsyncValueLatch<Void>()
        let joined = BoundedAsyncValueLatch<Void>(), finish = BoundedAsyncValueLatch<Void>()
        var passes: [Set<UUID>] = []
        let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { _, _ in .blocked },
            performOpportunity: { opportunity, _ in
                XCTAssertEqual(opportunity.diagnosticRunID, diagnostic)
                passes.append(opportunity.processingRequestIDs)
                if passes.count == 1 {
                    started.resolve(())
                    _ = await release.wait(timeout: 8)
                } else {
                    _ = await finish.wait(timeout: 8)
                }
            })
        let firstDone = expectation(description: "First grant returned before successor finished")
        let secondDone = expectation(description: "Second grant returned")
        var returned: [UUID] = []
        func submit(_ id: UUID, done: XCTestExpectation) async {
            if id == second { joined.resolve(()) }
            do {
                try await engine.requestRun(reason: .directProcessing, diagnosticRunID: diagnostic, processingRequestID: id)
                returned.append(id)
            } catch { XCTFail("Unexpected grant cancellation") }
            done.fulfill()
        }
        Task { @MainActor in await submit(first, done: firstDone) }
        _ = await started.wait(timeout: 4)
        Task { @MainActor in await submit(second, done: secondDone) }
        _ = await joined.wait(timeout: 4)
        release.resolve(())
        await fulfillment(of: [firstDone], timeout: 2)
        XCTAssertEqual(returned, [first])
        finish.resolve(())
        await fulfillment(of: [secondDone], timeout: 2)
        XCTAssertEqual(returned, [first, second])
        XCTAssertEqual(passes, [[first], [second]])
        await engine.cancelAndWait()
    }

    @MainActor
    func testLegacyLanePreferenceMigratesWithoutReplacingDirtyGenerations() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BackgroundSyncSettingsStore(userDefaults: defaults)
        defaults.set("weight", forKey: "healthBridge.backgroundSync.nextScheduledWorkLaneID")
        let lanes = ["heart_rate", "weight"]
        try store.markPendingObserverTypeCodes(lanes)
        XCTAssertEqual(store.automaticSyncTypeCodesInContinuationOrder(lanes).first, "weight")
        try store.recordAttempt(AutomaticReadJob("weight"), in: lanes)
        XCTAssertEqual(store.automaticSyncTypeCodesInContinuationOrder(lanes), lanes)
        XCTAssertEqual(store.pendingObserverTypeCodeGenerations, ["heart_rate": 1, "weight": 1])
    }

    @MainActor
    func testCancelledGrantLeavesOnlyTrailingLaunch() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let entered = BoundedAsyncValueLatch<Void>()
        let release = BoundedAsyncValueLatch<Void>()
        let joined = BoundedAsyncValueLatch<Void>()
        var passes: [AutomaticSyncEngine.Opportunity] = []
        let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { _, _ in .blocked },
            performOpportunity: { opportunity, _ in
                passes.append(opportunity)
                if passes.count == 1 {
                    entered.resolve(())
                    _ = await release.wait(timeout: 3)
                }
            })
        let owner = Task { try await engine.requestRun(reason: .scheduledRefresh) }
        _ = await entered.wait(timeout: 2)
        let grant = Task { @MainActor in
            joined.resolve(())
            try? await engine.requestRun(reason: .directProcessing, processingRequestID: UUID())
        }
        _ = await joined.wait(timeout: 2)
        engine.requestRunWithoutWaiting(reason: .launchCatchUp, diagnosticRunID: UUID())
        grant.cancel()
        await grant.value
        release.resolve(())
        try await owner.value
        XCTAssertEqual(passes.map(\.reason), [.scheduledRefresh, .launchCatchUp])
        XCTAssertEqual(passes.last?.processingRequestIDs, [])
        XCTAssertEqual(passes.last?.requiresBackgroundDelivery, false)
    }

    @MainActor
    func testInvalidDeferredCountIsDiscardedWithoutLosingGenerations() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BackgroundSyncSettingsStore(userDefaults: defaults)
        try store.markPendingObserverTypeCodes(["steps"])
        let generations = try store.loadPendingObserverTypeCodeGenerations()
        let key = "healthBridge.backgroundSync.schedule"
        var hints = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        hints["deferredTurns"] = ["steps": Int.max]
        defaults.set(try JSONSerialization.data(withJSONObject: hints), forKey: key)
        XCTAssertEqual(store.automaticSyncTypeCodesInContinuationOrder(["steps"]), ["steps"])
        XCTAssertEqual(try store.loadPendingObserverTypeCodeGenerations(), generations)
    }

    @MainActor
    func testExpiredObserverRotatesOnlyAnAttemptedAccessibleRead() async throws {
        let lanes = ["heart_rate", "weight"]
        for lateResult in [AutomaticSyncTypeResult.noPayload, .protectedDataUnavailable, .blocked] {
            let fixture = try PendingGenerationFixture()
            defer { fixture.remove() }
            try fixture.store.markPendingObserverTypeCodes(lanes)
            let entered = BoundedAsyncValueLatch<Void>()
            let release = BoundedAsyncValueLatch<Void>()
            var attempts: [String] = []
            let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { type, _ in
                attempts.append(type)
                entered.resolve(())
                _ = await release.wait(timeout: 2)
                return lateResult
            }, localBoundary: { _, _ in XCTFail("An expired result reached local settlement") })
            let reason = AutomaticSyncReason.observer(typeCode: lanes[0])
            let work = Task { @MainActor in try await engine.requestRun(reason: reason) }
            guard await entered.wait(timeout: 2) != nil else { work.cancel(); return XCTFail("No lane selected") }
            engine.expireAssertion()
            release.resolve(())
            guard case .failure(let error) = await work.result, error is CancellationError else {
                return XCTFail("The expired pass must reject its late result")
            }

            let reopened = fixture.reopen()
            XCTAssertEqual(try reopened.loadPendingObserverTypeCodeGenerations(), ["heart_rate": 1, "weight": 1])
            let next = AutomaticSyncEngine(pendingStore: reopened, processType: { type, _ in
                attempts.append(type)
                return .blocked
            })
            try await next.requestRun(reason: reason)
            XCTAssertEqual(attempts, ["heart_rate", lateResult == .noPayload ? "weight" : "heart_rate"])
        }
    }

    @MainActor
    func testExpiredAssertionRejectsLateNoChangeUnlessGrantStillOwnsRead() async throws {
        for grant in [false, true] {
            let fixture = try PendingGenerationFixture()
            defer { fixture.remove() }
            try fixture.store.markPendingObserverTypeCodes(["weight"])
            let entered = BoundedAsyncValueLatch<Void>()
            let release = BoundedAsyncValueLatch<Void>()
            let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { _, _ in
                entered.resolve(())
                _ = await release.wait(timeout: 2)
                return .noPayload
            })
            let work = Task { @MainActor in
                try await engine.requestRun(reason: grant ? .scheduledRefresh : .observer(typeCode: "weight"),
                                            bootstrapBeforeRun: grant)
            }
            guard await entered.wait(timeout: 2) != nil else { work.cancel(); return XCTFail("No read") }
            engine.expireAssertion()
            release.resolve(())
            _ = await work.result
            XCTAssertEqual(try fixture.reopen().loadPendingObserverTypeCodeGenerations(), grant ? [:] : ["weight": 1])
        }
    }

    @MainActor
    func testProcessingIdentitiesBelongOnlyToTheirCoalescedOpportunity() async throws {
        for firstSucceeded in [false, true] {
            let fixture = try PendingGenerationFixture()
            defer { fixture.remove() }
            var callbacks: [Set<UUID>] = []
            var outcomes: [UUID: Bool] = [:]
            var first = true
            let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { _, _ in .blocked },
                performOpportunity: { opportunity, _ in
                    callbacks.append(opportunity.processingRequestIDs)
                    for id in opportunity.processingRequestIDs { outcomes[id] = first ? firstSucceeded : !firstSucceeded }
                    first = false
                })
            let ids = [UUID(), UUID()]
            engine.requestRunWithoutWaiting(reason: .observer(typeCode: "steps"), diagnosticRunID: UUID())
            engine.requestRunWithoutWaiting(reason: .scheduledRefresh, diagnosticRunID: UUID(), processingRequestID: ids[0])
            try await engine.requestRun(reason: .scheduledRefresh, processingRequestID: ids[1])
            XCTAssertEqual(callbacks, [[], Set(ids)])
            XCTAssertEqual(outcomes, [ids[0]: !firstSucceeded, ids[1]: !firstSucceeded])
        }
    }

    @MainActor
    func testManualReadBypassesDeadlineButSealedUnknownAndPartialCoverageStayDirty() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["steps"])
        var reads = 0
        let engine = AutomaticSyncEngine(pendingStore: fixture.store, processType: { _, pending in
            reads += 1
            let result = AutomaticSyncTypeResult.sealedObservation(
                pending, hasRecords: reads == 2, eligible: false
            )
            XCTAssertEqual(result.query, reads == 2 ? .completed : .ambiguous)
            XCTAssertEqual(result.upload, .sealed)
            XCTAssertEqual(result.coverage, .unresolved)
            return result
        })
        fixture.store.noteReadFailure(for: ["steps"])
        fixture.store.noteReadFailure(for: ["steps"])
        try await engine.requestRun(reason: .observer(typeCode: "steps"))
        XCTAssertEqual(reads, 0)
        try await engine.requestRun(reason: .manualSync)
        try await engine.requestRun(reason: .manualSync)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(try fixture.store.loadPendingObserverTypeCodeGenerations(), ["steps": 1])
    }

    @MainActor
    func testCancelAndWaitCancelsCurrentOwnerAndDropsTrailingOpportunity() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let ownerStarted = expectation(description: "automatic owner started")
        let ownerCancelled = expectation(description: "automatic owner cancelled")
        var reasons: [AutomaticSyncReason] = []
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { _, _ in .noPayload },
            performOpportunity: { opportunity, _ in
                reasons.append(opportunity.reason)
                ownerStarted.fulfill()
                do {
                    let neverFinishes = AsyncStream<Void> { _ in }
                    for await _ in neverFinishes {}
                    try Task.checkCancellation()
                } catch {
                    ownerCancelled.fulfill()
                    throw error
                }
            }
        )
        let owner = Task { @MainActor in
            try? await engine.requestRun(reason: .launchCatchUp)
        }
        let started = await XCTWaiter.fulfillment(of: [ownerStarted], timeout: 2)
        XCTAssertEqual(started, .completed)
        guard started == .completed else {
            owner.cancel()
            return
        }

        engine.requestRunWithoutWaiting(
            reason: .observer(typeCode: "heart_rate"),
            diagnosticRunID: UUID()
        )
        await engine.cancelAndWait()
        await owner.value

        let cancelled = await XCTWaiter.fulfillment(of: [ownerCancelled], timeout: 2)
        XCTAssertEqual(cancelled, .completed)
        XCTAssertEqual(reasons, [.launchCatchUp])
    }

    @MainActor
    func testCancellingFollowerReturnsWithoutCancellingOwnerOrTrailingOpportunity() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let ownerStarted = expectation(description: "owner started")
        let followerEntered = expectation(description: "follower entered")
        let followerCancelled = expectation(description: "follower returned cancellation")
        var releaseOwner: CheckedContinuation<Void, Never>?
        var reasons: [AutomaticSyncReason] = []
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { _, _ in .noPayload },
            performOpportunity: { opportunity, _ in
                reasons.append(opportunity.reason)
                guard opportunity.reason == .launchCatchUp else { return }
                await withCheckedContinuation { continuation in
                    releaseOwner = continuation
                    ownerStarted.fulfill()
                }
            }
        )
        let owner = Task { @MainActor in
            try? await engine.requestRun(reason: .launchCatchUp)
        }
        let started = await XCTWaiter.fulfillment(of: [ownerStarted], timeout: 2)
        XCTAssertEqual(started, .completed)
        guard started == .completed else {
            owner.cancel()
            return
        }

        let follower = Task { @MainActor in
            followerEntered.fulfill()
            do {
                try await engine.requestRun(reason: .scheduledRefresh)
            } catch is CancellationError {
                followerCancelled.fulfill()
            } catch {
                XCTFail("Unexpected follower error: \(error)")
            }
        }
        let entered = await XCTWaiter.fulfillment(of: [followerEntered], timeout: 2)
        XCTAssertEqual(entered, .completed)
        await Task.yield()
        follower.cancel()

        let returned = await XCTWaiter.fulfillment(of: [followerCancelled], timeout: 2)
        XCTAssertEqual(returned, .completed)
        XCTAssertEqual(reasons, [.launchCatchUp])

        releaseOwner?.resume()
        await owner.value
        await follower.value
        XCTAssertEqual(reasons, [.launchCatchUp, .scheduledRefresh])
    }

    @MainActor
    func testThirdOpportunityArrivingDuringTrailingPassRunsUnderSameOwner() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let currentEntered = BoundedAsyncValueLatch<Void>()
        let releaseCurrent = BoundedAsyncValueLatch<Void>()
        let trailingEntered = BoundedAsyncValueLatch<Void>()
        let releaseTrailing = BoundedAsyncValueLatch<Void>()
        let thirdRan = BoundedAsyncValueLatch<Void>()
        var reasons: [AutomaticSyncReason] = []
        var activeOpportunities = 0
        var maximumActiveOpportunities = 0
        var ownerLeaseStartCount = 0
        var ownerLeaseFinishCount = 0
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { _, _ in .noPayload },
            performOpportunity: { opportunity, _ in
                activeOpportunities += 1
                maximumActiveOpportunities = max(
                    maximumActiveOpportunities,
                    activeOpportunities
                )
                reasons.append(opportunity.reason)
                defer { activeOpportunities -= 1 }
                switch reasons.count {
                case 1:
                    currentEntered.resolve(())
                    _ = await releaseCurrent.wait(timeout: 1)
                case 2:
                    trailingEntered.resolve(())
                    _ = await releaseTrailing.wait(timeout: 1)
                case 3:
                    thirdRan.resolve(())
                default:
                    XCTFail("Each causal opportunity must execute exactly once.")
                }
            },
            startOwner: { _ in
                ownerLeaseStartCount += 1
                return { ownerLeaseFinishCount += 1 }
            }
        )
        let owner = Task { @MainActor in
            try await engine.requestRun(reason: .observer(typeCode: "heart_rate"))
        }
        guard await currentEntered.wait(timeout: 1) != nil else {
            owner.cancel()
            XCTFail("The current opportunity did not start.")
            return
        }

        engine.requestRunWithoutWaiting(
            reason: .observer(typeCode: "steps"),
            diagnosticRunID: UUID()
        )
        releaseCurrent.resolve(())
        guard await trailingEntered.wait(timeout: 1) != nil else {
            owner.cancel()
            XCTFail("The trailing opportunity did not start.")
            return
        }

        engine.requestRunWithoutWaiting(
            reason: .observer(typeCode: "weight"),
            diagnosticRunID: UUID()
        )
        releaseTrailing.resolve(())
        let thirdCompleted: Void? = await thirdRan.wait(timeout: 1)
        try await owner.value

        XCTAssertNotNil(thirdCompleted)
        XCTAssertEqual(
            reasons,
            [
                .observer(typeCode: "heart_rate"),
                .observer(typeCode: "steps"),
                .observer(typeCode: "weight"),
            ]
        )
        XCTAssertEqual(maximumActiveOpportunities, 1)
        XCTAssertEqual(activeOpportunities, 0)
        XCTAssertEqual(ownerLeaseStartCount, 1)
        XCTAssertEqual(ownerLeaseFinishCount, 1)
    }

    @MainActor
    func testRunUsesDeterministicSnapshotContinuesReadFailureAndPayload() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes([
            "weight", "heart_rate", "sleep_analysis", "energy",
        ])
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                switch typeCode {
                case "energy":
                    return .retryableReadFailure
                case "heart_rate":
                    return .noPayload
                case "sleep_analysis":
                    return .payloadEnqueued
                default:
                    return .noPayload
                }
            }
        )

        try await engine.requestRun()
        let processed = await observed.values

        XCTAssertEqual(
            processed,
            ["energy", "heart_rate", "sleep_analysis", "weight"]
        )
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["energy": 1, "sleep_analysis": 1]
        )
    }

    @MainActor
    func testObserverDrainsOlderUnrelatedPendingTypeBeforeRepeatedTrigger() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["workouts"])
        try fixture.store.markPendingObserverTypeCodes(["steps"])
        try fixture.store.markPendingObserverTypeCodes(["steps"])
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                return .noPayload
            }
        )

        try await engine.requestRun(reason: .observer(typeCode: "steps"))
        let processed = await observed.values

        XCTAssertEqual(processed, ["workouts", "steps"])
        XCTAssertTrue(try fixture.store.loadPendingObserverTypeCodeGenerations().isEmpty)
    }

    @MainActor
    func testObserverRotationSurvivesInterruptedReadAndRepeatedGeneration() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let store = fixture.store
        try store.markPendingObserverTypeCodes(["workouts"])
        try store.markPendingObserverTypeCodes(["weight"])
        var attempts: [String] = []
        let engine = AutomaticSyncEngine(pendingStore: store, processType: { type, _ in
            attempts.append(type)
            return .interruptedRead
        })
        for _ in 0..<3 {
            try store.markPendingObserverTypeCodes(["heart_rate"])
            try await engine.requestRun(reason: .observer(typeCode: "heart_rate"))
        }
        XCTAssertEqual(attempts, ["workouts", "weight", "heart_rate"])
        XCTAssertEqual(store.pendingObserverTypeCodeGenerations, ["workouts": 1, "weight": 1, "heart_rate": 3])
    }

    @MainActor
    func testRepeatedReadFailureBacksOffWithoutDroppingGenerations() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let store = fixture.store
        try store.markPendingObserverTypeCodes(["weight"])
        var attempts = 0
        let engine = AutomaticSyncEngine(pendingStore: store, processType: { _, _ in
            attempts += 1
            return .retryableReadFailure
        })
        for _ in 0..<6 { try await engine.requestRun(reason: .observer(typeCode: "steps")) }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(store.pendingObserverTypeCodeGenerations, ["weight": 1])
        XCTAssertEqual(store.readyGenerations(["weight": 1], now: Date().addingTimeInterval(301)), ["weight": 1])
        store.resumeDeferredReads()
        try await engine.requestRun(reason: .launchCatchUp)
        XCTAssertEqual(attempts, 3)
    }

    @MainActor
    func testIdleDiscoveryRespectsRecentChecksAndSkipsObserverBursts() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let store = fixture.store
        let now = Date()
        let eligible = ["weight", "steps", "workouts", "heart_rate", "basal_energy"]
        store.noteSuccessfulCheck(for: ["weight"], now: now.addingTimeInterval(-7200))
        store.noteSuccessfulCheck(for: ["workouts", "heart_rate"], now: now.addingTimeInterval(-3601))
        store.noteSuccessfulCheck(for: ["steps"], now: now)
        try store.markPendingObserverTypeCodes(["basal_energy"])
        var reads: [String] = []
        let engine = AutomaticSyncEngine(pendingStore: store, processType: { type, _ in
            reads.append(type)
            return .noPayload
        })
        let reopened = fixture.reopen()
        XCTAssertTrue(reopened.discovery(for: .observer(typeCode: "basal_energy"), eligible: eligible,
                                         pending: ["basal_energy"], now: now).isEmpty)
        let idle = reopened.discovery(for: .launchCatchUp, eligible: eligible, pending: ["basal_energy"], now: now)
        try reopened.reconcile(idle, now: now)
        try await engine.requestRun(reason: .launchCatchUp)
        XCTAssertEqual(reads, ["basal_energy", "heart_rate", "weight", "workouts"])
        XCTAssertTrue(reopened.discovery(for: .scheduledRefresh, eligible: eligible, pending: [], now: Date()).isEmpty)
        XCTAssertTrue(store.pendingObserverTypeCodes.isEmpty)
    }

    @MainActor
    func testScheduledOpportunitiesResumeAfterCompletedPrefixWhenCancelled() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let selectedTypeCodes = ["energy", "heart_rate", "steps"]
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                if typeCode == "energy" {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return .noPayload
            },
            performOpportunity: { _, processPendingTypes in
                let pending = try fixture.store.loadPendingObserverTypeCodeGenerations()
                try fixture.store.markPendingObserverTypeCodes(
                    selectedTypeCodes.filter { pending[$0] == nil }
                )
                _ = try await processPendingTypes()
            }
        )

        for _ in 0..<2 {
            do {
                try await engine.requestRun(reason: .scheduledRefresh)
                XCTFail("The synthetic finite opportunity must cancel after its first energy lane.")
            } catch is CancellationError {
                continue
            }
        }
        let processed = await observed.values

        XCTAssertEqual(
            Array(processed.prefix(3)),
            ["energy", "heart_rate", "steps"],
            "A later Steps generation must make progress on the next platform opportunity."
        )
    }

    @MainActor
    func testScheduledOpportunitiesReachSleepWhenEarlierTypeIsCancelledAndBlocked() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["basal_energy", "sleep_analysis"])
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                if typeCode == "basal_energy" {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .interruptedRead
                }
                return .noPayload
            }
        )

        for _ in 0..<2 {
            try await engine.requestRun(reason: .scheduledRefresh)
        }

        let processed = await observed.values
        XCTAssertEqual(processed, ["basal_energy", "sleep_analysis", "basal_energy"])
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["basal_energy": 1]
        )
    }

    @MainActor
    func testBlockedResultReturnsIncompleteAndRetainsEveryGeneration() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["heart_rate", "steps"])
        let observed = TypeCodeRecorder()
        var completedAllPending = true
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                return typeCode == "heart_rate" ? .blocked : .noPayload
            },
            performOpportunity: { _, processPendingTypes in
                completedAllPending = try await processPendingTypes()
            }
        )

        try await engine.requestRun(reason: .observerBatch(
            typeCodes: ["heart_rate", "steps"]
        ))
        let processed = await observed.values

        XCTAssertFalse(completedAllPending)
        XCTAssertEqual(processed, ["heart_rate"])
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": 1, "steps": 1]
        )
    }

    @MainActor
    func testEngineNeverProcessesTypeWithoutDurableGeneration() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                return .noPayload
            }
        )

        try await engine.requestRun(reason: .launchCatchUp)
        let processed = await observed.values

        XCTAssertEqual(processed, [])
    }

    @MainActor
    func testPayloadEnqueuedCoverageDoesNotReprocessGroupedSiblingInSameOpportunity() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["basal_energy", "distance_walking_running"])
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, generations in
                await observed.append(typeCode)
                XCTAssertEqual(typeCode, "basal_energy")
                return .payloadEnqueuedCovering([
                    "distance_walking_running": try XCTUnwrap(generations["distance_walking_running"]),
                ])
            }
        )

        try await engine.requestRun(reason: .launchCatchUp)
        let processed = await observed.values

        XCTAssertEqual(processed, ["basal_energy"])
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["basal_energy": 1, "distance_walking_running": 1]
        )
    }

    @MainActor
    func testNoPayloadCoverageCanPreserveHeldSiblingWhileClearingProcessedGeneration() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["basal_energy", "distance_walking_running"])
        let observed = TypeCodeRecorder()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, generations in
                await observed.append(typeCode)
                XCTAssertEqual(typeCode, "basal_energy")
                return .noPayloadCovering(
                    generations,
                    clearing: [
                        "distance_walking_running": try XCTUnwrap(
                            generations["distance_walking_running"]
                        ),
                    ]
                )
            }
        )

        try await engine.requestRun(reason: .launchCatchUp)
        let processed = await observed.values

        XCTAssertEqual(processed, ["basal_energy"])
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["basal_energy": 1]
        )
    }

    @MainActor
    func testSecondTriggerDoesNotDuplicateAlreadyStagedGenerations() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["heart_rate", "weight"])
        let outboxDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticSyncEngineContractTests.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outboxDirectory) }
        let outbox = try FileOutbox(directory: outboxDirectory)
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, generations in
                guard let generation = generations[typeCode] else { return .noPayload }
                let retirements = [typeCode: generation]
                if try !outbox.hasPendingGenerationRetirements(retirements) {
                    _ = try outbox.enqueueSequence(
                        [Data("\(typeCode)@\(generation)".utf8)],
                        receiverIdentity: "receiver-a",
                        pendingGenerationRetirements: retirements
                    )
                }
                return .payloadEnqueued
            }
        )

        try await engine.requestRun()
        try await engine.requestRun()

        XCTAssertEqual(
            try outbox.pendingItems().map { try Data(contentsOf: $0.fileURL) },
            [Data("heart_rate@1".utf8), Data("weight@1".utf8)]
        )
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": 1, "weight": 1]
        )
    }

    @MainActor
    func testNewGenerationStagesBehindEarlierGenerationWithoutDuplicateLoop() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        try fixture.store.markPendingObserverTypeCodes(["heart_rate"])
        let outboxDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticSyncEngineContractTests.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outboxDirectory) }
        let outbox = try FileOutbox(directory: outboxDirectory)
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, generations in
                guard let generation = generations[typeCode] else { return .noPayload }
                let retirements = [typeCode: generation]
                if try !outbox.hasPendingGenerationRetirements(retirements) {
                    _ = try outbox.enqueueSequence(
                        [Data("\(typeCode)@\(generation)".utf8)],
                        receiverIdentity: "receiver-a",
                        pendingGenerationRetirements: retirements
                    )
                }
                return .payloadEnqueued
            }
        )

        try await engine.requestRun()
        try fixture.store.markPendingObserverTypeCodes(["heart_rate"])
        try await engine.requestRun()
        try await engine.requestRun()

        XCTAssertEqual(
            try outbox.pendingItems().map { try Data(contentsOf: $0.fileURL) },
            [Data("heart_rate@1".utf8), Data("heart_rate@2".utf8)]
        )
        XCTAssertEqual(
            try fixture.store.loadPendingObserverTypeCodeGenerations(),
            ["heart_rate": 2]
        )
    }

    @MainActor
    func testObserverBurstAcknowledgesDurableAdmissionsAndUsesOneBoundedWorkOwner() async throws {
        let fixture = try PendingGenerationFixture()
        defer { fixture.remove() }
        let observed = TypeCodeRecorder()
        let entered = BoundedAsyncValueLatch<Void>()
        let release = BoundedAsyncValueLatch<Void>()
        let finished = BoundedAsyncValueLatch<Void>()
        let waitingTriggerStarted = BoundedAsyncValueLatch<Void>()
        let typeCodes = Array(
            HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes.prefix(14)
        )
        let blockedTypeCode = try XCTUnwrap(typeCodes.first)
        XCTAssertEqual(Set(typeCodes).count, 14)
        var activeOwners = 0
        var maximumActiveOwners = 0
        var activeOwnerLeases = 0
        var maximumActiveOwnerLeases = 0
        var ownerLeaseStartCount = 0
        var ownerLeaseFinishCount = 0
        var opportunityCount = 0
        var opportunityDeliveryPhaseCount = 0
        var opportunityFinalStatusCount = 0
        var opportunityReasons: [AutomaticSyncReason] = []
        var opportunityRunIDs: [UUID] = []
        var opportunityBootstrapFlags: [Bool] = []
        let firstObserverRunID = UUID()
        let trailingObserverRunID = UUID()
        let scheduledRunID = UUID()
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.store,
            processType: { typeCode, _ in
                await observed.append(typeCode)
                if typeCode == blockedTypeCode {
                    entered.resolve(())
                    _ = await release.wait(timeout: 1)
                }
                return .noPayload
            },
            performOpportunity: { opportunity, processPendingTypes in
                activeOwners += 1
                maximumActiveOwners = max(maximumActiveOwners, activeOwners)
                opportunityCount += 1
                opportunityReasons.append(opportunity.reason)
                opportunityRunIDs.append(opportunity.diagnosticRunID)
                opportunityBootstrapFlags.append(opportunity.bootstrapBeforeRun)
                defer {
                    opportunityFinalStatusCount += 1
                    activeOwners -= 1
                    if opportunityFinalStatusCount == 2 {
                        finished.resolve(())
                    }
                }
                _ = try await processPendingTypes()
                opportunityDeliveryPhaseCount += 1
            },
            startOwner: { _ in
                ownerLeaseStartCount += 1
                activeOwnerLeases += 1
                maximumActiveOwnerLeases = max(
                    maximumActiveOwnerLeases,
                    activeOwnerLeases
                )
                return {
                    ownerLeaseFinishCount += 1
                    activeOwnerLeases -= 1
                }
            }
        )
        let callbackCount = typeCodes.count
        var durableAdmissions = Array(repeating: false, count: callbackCount)
        var acknowledgements = Array(repeating: 0, count: callbackCount)
        let admit: @MainActor (Int, String) async -> Void = { index, typeCode in
            await AutomaticSyncObserverEventLifecycle.process(
                startedAt: Date(timeIntervalSince1970: 1_788_000_000),
                admissionHandler: {
                    do {
                        try fixture.store.markPendingObserverTypeCodes([typeCode])
                        durableAdmissions[index] = true
                        return .continueProcessing
                    } catch {
                        XCTFail("Durable observer admission failed: \(error)")
                        return .complete(nil)
                    }
                },
                eventHandler: {
                    engine.requestRunWithoutWaiting(
                        reason: .observer(typeCode: typeCode),
                        diagnosticRunID: index == 0 ? firstObserverRunID : (index == 1 ? trailingObserverRunID : UUID())
                    )
                    return nil
                },
                acknowledge: {
                    XCTAssertTrue(durableAdmissions[index])
                    acknowledgements[index] += 1
                },
                persistDiagnostic: { _, _ in
                    XCTFail("Observer callbacks must not own diagnostic finalization.")
                }
            )
        }

        await admit(0, blockedTypeCode)
        guard await entered.wait(timeout: 1) != nil else {
            release.resolve(())
            XCTFail("The first automatic opportunity did not start.")
            return
        }
        for index in 1..<callbackCount {
            await admit(index, typeCodes[index])
        }
        let waitingTrigger = Task { @MainActor in
            waitingTriggerStarted.resolve(())
            try? await engine.requestRun(
                reason: .scheduledRefresh,
                diagnosticRunID: scheduledRunID,
                bootstrapBeforeRun: true
            )
        }
        guard await waitingTriggerStarted.wait(timeout: 1) != nil else {
            release.resolve(())
            XCTFail("The scheduled trigger did not join the active opportunity.")
            return
        }
        await Task.yield()
        waitingTrigger.cancel()
        await waitingTrigger.value

        XCTAssertEqual(acknowledgements, Array(repeating: 1, count: callbackCount))
        release.resolve(())
        guard await finished.wait(timeout: 1) != nil else {
            XCTFail("The bounded automatic opportunities did not finish.")
            return
        }
        let processed = await observed.values

        XCTAssertEqual(processed, typeCodes)
        XCTAssertEqual(maximumActiveOwners, 1)
        XCTAssertEqual(activeOwners, 0)
        XCTAssertEqual(ownerLeaseStartCount, 1)
        XCTAssertEqual(ownerLeaseFinishCount, 1)
        XCTAssertEqual(maximumActiveOwnerLeases, 1)
        XCTAssertEqual(activeOwnerLeases, 0)
        XCTAssertEqual(opportunityCount, 2)
        XCTAssertEqual(opportunityDeliveryPhaseCount, 2)
        XCTAssertEqual(opportunityFinalStatusCount, 2)
        XCTAssertEqual(
            opportunityReasons,
            [
                .observer(typeCode: blockedTypeCode),
                .observerBatch(typeCodes: Array(typeCodes.dropFirst()).sorted()),
            ]
        )
        XCTAssertEqual(opportunityRunIDs, [firstObserverRunID, trailingObserverRunID])
        XCTAssertEqual(opportunityBootstrapFlags, [false, false])
        XCTAssertTrue(
            try fixture.store.loadPendingObserverTypeCodeGenerations().isEmpty
        )
    }
}

private actor TypeCodeRecorder {
    private var recorded: [String] = []

    var values: [String] { recorded }

    func append(_ typeCode: String) {
        recorded.append(typeCode)
    }
}

@MainActor
private final class PendingGenerationFixture {
    let store: BackgroundSyncSettingsStore
    private let root: URL
    private let defaults: UserDefaults
    private let suiteName: String

    init() throws {
        suiteName = "AutomaticSyncEngineContractTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName)
        store = BackgroundSyncSettingsStore(
            userDefaults: defaults,
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(
                fileURL: root.appendingPathComponent("pending.json")
            )
        )
    }

    func reopen() -> BackgroundSyncSettingsStore {
        BackgroundSyncSettingsStore(userDefaults: defaults, observerDirtinessStore:
            FileBackgroundObserverDirtinessStore(fileURL: root.appendingPathComponent("pending.json")))
    }

    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}
