import BackgroundTasks
import Combine
import CryptoKit
import Darwin
import Foundation
import HealthKit
import UIKit
import XCTest
@testable import HealthBridgeCompanion

// XCTest teardown runs once per method. A scenario must finish its own asynchronous
// cleanup before the next scenario can install a recorder or reopen private stores.
@MainActor
final class AppTestRow {
    private var cleanups: [@MainActor () async -> Void] = []

    func onCleanup(_ action: @escaping @MainActor () async -> Void) {
        cleanups.append(action)
    }

    func joinOnCleanup(_ runtime: HealthBridgeCompanionApplicationRuntime) {
        onCleanup {
            // stopAdmission drops the task handle. Keep it and the runtime's view model
            // alive until even a cancelled foreground owner has returned.
            let completion = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await completion?()
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
        }
    }

    static func run<Input>(_ inputs: [Input], exercise: @MainActor (Input, AppTestRow) async throws -> Void) async throws {
        for input in inputs.shuffled() {
            let row = AppTestRow()
            let recorder = PayloadFenceURLProtocol.networkRecorder
            row.onCleanup { PayloadFenceURLProtocol.networkRecorder = recorder }
            do {
                try await exercise(input, row)
            } catch {
                await row.finish()
                throw error
            }
            await row.finish()
        }
    }

    private func finish() async {
        while let action = cleanups.popLast() { await action() }
    }
}

private final class DiagnosticProtectionProbe: FileManager {
    private(set) var protectedPaths: [String] = []
    private(set) var protectedFileNumber: NSNumber?

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        try super.setAttributes(attributes, ofItemAtPath: path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
            protectedPaths.append(path)
            if path.hasSuffix(".tmp") {
                protectedFileNumber = try attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber
            }
        }
    }
}

@MainActor
final class AutomaticReaderEvidenceAppTests: XCTestCase {
    private enum Reader: CaseIterable {
        case steps, daily, workouts, sleep, quantity

        var type: String {
            switch self {
            case .steps, .daily: "steps"
            case .workouts: HealthBridgeHealthType.workouts.typeCode
            case .sleep: HealthBridgeHealthType.sleepAnalysis.typeCode
            case .quantity: "weight"
            }
        }
    }

    func testQueryEvidenceAtEveryReaderBoundary() async throws {
        for reader in Reader.allCases {
            for fails in [false, true] {
                try await checkReader(reader, fails: fails)
            }
        }
    }

    private func checkReader(_ reader: Reader, fails: Bool) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let background = BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
        try background.setEnabledDurably(true)
        fixture.defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        CompanionHealthPermissionRequestStore(userDefaults: fixture.defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        let run = UUID()
        let context = "\(reader) failure=\(fails)"
        if !fails {
            for kind in [AnchoredStepSyncPolicy.bootstrapStartCursorKind, AnchoredWorkoutSyncPolicy.bootstrapStartCursorKind] {
                try fixture.cursors.saveCursorValue(
                    "2000-01-01T00:00:00Z", receiverBindingID: XCTUnwrap(fixture.settings.receiverBindingID),
                    sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: kind
                )
            }
        }
        func checkFallback(_ start: Date?, now: Date) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let midnight = calendar.startOfDay(for: now)
            XCTAssertEqual(start, calendar.date(byAdding: .day, value: -1, to: midnight), context)
        }
        var entries: [Reader] = []
        func enter(_ current: Reader) throws {
            entries.append(current)
            let draft: AutomaticSyncDiagnosticDraft = try XCTUnwrap(fixture.outbox.automaticSyncDiagnosticDraft, context)
            XCTAssertEqual(draft.runID, run, context)
            let chain: AutomaticSyncCausalChain = try XCTUnwrap(draft.record.causalChain, context)
            XCTAssertTrue(chain.lanes.contains {
                $0.typeCode == current.type && $0.attempted && $0.timing?.stage == .querying
            }, "\(current) in \(context)")
            if current == reader && fails { throw CocoaError(.fileReadUnknown) }
        }
        fixture.beforeQuantityRead = { type, anchor, start, now in
            XCTAssertEqual(type, reader.type)
            XCTAssertNil(anchor)
            checkFallback(start, now: now)
            try enter(.quantity)
        }
        defer { fixture.beforeQuantityRead = nil }
        let vm = try await fixture.makeViewModel(
            backgroundSyncStore: background, eligibleTypeCodes: [reader.type],
            readDailyActivityAggregates: { types, _, end, calendar in
                XCTAssertEqual(types, ["steps"])
                try enter(.daily)
                let midnight = calendar.startOfDay(for: end)
                let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: midnight))
                return [.init(typeCode: "steps", dayStart: start, dayEnd: midnight, value: 6)]
            },
            readAnchoredStepChanges: { anchor, start, now in
                XCTAssertNil(anchor)
                checkFallback(start, now: now)
                try enter(.steps)
                return .init(stepSamples: [.init(uuid: UUID(), start: now.addingTimeInterval(-60), end: now, count: 1)],
                             deletedStepSamples: [], anchorCursorValue: fixture.anchor,
                             windowStart: start ?? now, windowEnd: now)
            },
            readAnchoredWorkoutChanges: { anchor, start, now in
                XCTAssertNil(anchor)
                checkFallback(start, now: now)
                try enter(.workouts)
                return .init(workouts: [], deletedWorkouts: [], anchorCursorValue: fixture.anchor,
                             windowStart: start ?? now, windowEnd: now)
            },
            readAnchoredSleepChanges: { _, _, now in
                try enter(.sleep)
                return .init(addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.anchor, receivedAt: now)
            },
            requestReadAuthorization: { _ in XCTFail("Automatic reads must not request authorization") }
        )
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        vm.directExecutionContext = { _, _ in .activeForeground }
        #endif
        try background.markPendingObserverTypeCodes([reader.type])
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(beginBackgroundOwner: { _ in {} }))
        await runtime.runAutomaticSync(reason: .launchCatchUp, diagnosticRunID: run)
        await runtime.cancelAndWait()
        XCTAssertTrue(entries.contains(reader), context)
        let store = AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json"))
        let record: AutomaticSyncDiagnosticRecord = try XCTUnwrap(store.history.first { $0.runID == run }, context)
        let lanes = try XCTUnwrap(record.causalChain, context).lanes.filter { $0.typeCode == reader.type && $0.attempted }
        let lane = try XCTUnwrap(reader == .daily ? lanes.last : lanes.first, context)
        let empty = reader == .sleep || reader == .workouts
        XCTAssertEqual(lane.query, fails ? .failed : (empty ? .noRecords : .records), context)
        XCTAssertNotNil(lane.queryTimeBucket, context)
        if reader == .steps && !fails { XCTAssertEqual(lane.newestSampleAge, .underFifteenMinutes) }
        if empty || reader == .daily || fails { XCTAssertEqual(lane.newestSampleAge, .unknown, context) }
        struct Schedule: Decodable { let lastCheck: [String: Date] }
        let bytes = try XCTUnwrap(fixture.defaults.data(forKey: "healthBridge.backgroundSync.schedule"), context)
        let checks = try JSONDecoder().decode(Schedule.self, from: bytes)
        // An executed raw query spends its turn even on failure. Daily shares the raw type.
        XCTAssertEqual(Set(checks.lastCheck.keys), [reader.type], context)
    }
}

@MainActor
final class HealthBridgeCompanionResetAdmissionTests: XCTestCase {
    func testManualQueuedRetryWithAutomaticSyncDisabledRetiresPlainAndSleepPayloads() async throws {
        for pendingSleep in [false, true].shuffled() {
            try await runOnlineManualQueuedRetry(pendingSleep: pendingSleep)
        }
    }

    func testDirectAcceptedSleepACKValidatesPayloadAndPreservesTailOrder() async throws {
        for change in DirectAcceptedSleepChange.allCases.shuffled() {
            try await exerciseDirectAcceptedSleepACK(change)
        }
    }

    private enum DirectAcceptedSleepChange: CaseIterable {
        case append, appendDuringNutritionPreparation, appendWithNutritionSibling, unchanged, replacePayload
    }

    private func exerciseDirectAcceptedSleepACK(_ change: DirectAcceptedSleepChange) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil,
            generatedAt: date
        ))
        let original = try HealthBridgeBatchEncoder().encode(transition.batch)
        let nutritionSibling = change == .appendWithNutritionSibling
        let siblingBatch: HealthBridgeBatchV1
        if nutritionSibling {
            siblingBatch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
                samples: [HealthKitQuantitySampleSummary(
                    uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000005977")),
                    typeCode: "dietary_protein", start: date, end: date.addingTimeInterval(60), value: 12
                )],
                selectedTypeCodes: ["dietary_protein"], windowStart: date, windowEnd: date.addingTimeInterval(60),
                generatedAt: date.addingTimeInterval(60)
            ))
            XCTAssertEqual(siblingBatch.samples.map(\.typeCode), ["dietary_protein"])
            XCTAssertTrue(NutritionCompatibility.containsNutrition(siblingBatch))
            XCTAssertTrue(NutritionCompatibility.permits(siblingBatch, support: .supported))
            fixture.recorder.setCapabilitySupport(true)
        } else {
            siblingBatch = ConnectionTestBatchFactory.make(now: date.addingTimeInterval(60))
        }
        let sibling = try HealthBridgeBatchEncoder().encode(siblingBatch)
        let independent = try HealthBridgeBatchEncoder().encode(
            ConnectionTestBatchFactory.make(now: date.addingTimeInterval(120))
        )
        XCTAssertEqual(Set([original, sibling, independent]).count, 3)
        let oldCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: try XCTUnwrap(fixture.initialManifest.sourceKey),
            cursorKind: SleepSyncBatchFactory.anchoredCursorKind, cursorValue: fixture.nextAnchor
        )
        let nextCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: oldCheckpoint.sourceKey,
            cursorKind: "synthetic-independent-checkpoint", cursorValue: "synthetic-independent-progress"
        )
        let oldItems = try fixture.outbox.enqueueSequence(
            [original, sibling], receiverIdentity: binding, cursorCheckpoint: oldCheckpoint
        )
        let head = try XCTUnwrap(oldItems.first)
        let pending = SleepSyncPendingTransition(
            payload: original, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: head.id
        )
        try fixture.sleep.savePendingTransition(pending)
        let cursorURL = fixture.root.appendingPathComponent("cursors.json")
        func reopenedCursor(_ checkpoint: FileOutboxCursorCheckpoint) throws -> String? {
            try FileSyncCursorStore(fileURL: cursorURL).cursorValue(
                receiverBindingID: binding, sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind
            )
        }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let recorder = fixture.recorder
        let appendDuringNutrition = change == .appendDuringNutritionPreparation
        let sleepURL = fixture.root.appendingPathComponent("sleep.json")
        let store = try FileSleepSyncManifestStore(fileURL: sleepURL, observeCodec: { operation in
            if !appendDuringNutrition, operation == .encodeManifest, recorder.acceptedPayloads == [original] {
                barrier.blockPreparation()
            }
        })
        let model = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            sleepManifestStore: store, scheduleDirectBackgroundUploads: { .init() },
            terminalBackgroundPayloadDrain: { true }, platformBackgroundPayloadDrain: { true },
            requestProjectionReadAuthorization: { _ in throw CocoaError(.featureUnsupported) }
        )
        await model.bootstrap()
        XCTAssertEqual(model.pendingOutboxCount, oldItems.count)
        XCTAssertTrue(recorder.payloads.isEmpty)

        var appendedItem: FileOutboxItem?
        let drivePreparation: @MainActor @Sendable () throws -> Void = {
            XCTAssertEqual(recorder.payloads, [original])
            XCTAssertEqual(recorder.acceptedPayloads, [original])
            XCTAssertEqual(try fixture.outbox.pendingItems(), oldItems)
            XCTAssertEqual(try fixture.sleep.loadPendingTransition(), pending)
            XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
            XCTAssertNil(try reopenedCursor(oldCheckpoint))
            XCTAssertNil(try reopenedCursor(nextCheckpoint))
            switch change {
            case .append, .appendDuringNutritionPreparation, .appendWithNutritionSibling:
                let appended = try XCTUnwrap(try fixture.outbox.enqueueSequence(
                    [independent], receiverIdentity: binding, cursorCheckpoint: nextCheckpoint
                ).first)
                appendedItem = appended
                XCTAssertEqual(try fixture.outbox.pendingItems().dropLast().map(\.id), oldItems.map(\.id))
                if nutritionSibling {
                    XCTAssertGreaterThan(recorder.capabilityRequestCount, 0)
                    XCTAssertEqual(model.nutritionNotice, NutritionSupport.supported.notice)
                    XCTAssertNil(fixture.outbox.preparedNutritionPayloads[appended.id])
                }
            case .unchanged:
                break
            case .replacePayload:
                try independent.write(to: head.fileURL, options: .atomic)
                XCTAssertEqual(try fixture.outbox.pendingItems(), oldItems, "The accepted ID did not change.")
                XCTAssertEqual(try Data(contentsOf: head.fileURL), independent)
            }
        }
        if appendDuringNutrition {
            let response = HeldFirstProtocolResponse()
            recorder.setHeldResponseHandler { [weak recorder] resume in
                guard recorder?.payloads == [original] else { return false }
                return response.holdFirst(resume)
            }
            fixture.outbox.observeNutritionCodec = {
                if recorder.acceptedPayloads == [original] { barrier.blockPreparation() }
            }
            let firstDrain = Task { @MainActor in
                await model.performManualSyncOpportunity(processPendingTypes: { false })
            }
            await fulfillment(of: [response.held], timeout: 5)
            XCTAssertTrue(recorder.acceptedPayloads.isEmpty)
            // Make the existing sibling take the real decode path on the next
            // preparation pass. No durable queue entry, byte, or authority changes.
            XCTAssertNotNil(fixture.outbox.preparedNutritionPayloads.removeValue(forKey: oldItems[1].id))
            // The codec cannot be entered until this response is released. Give it
            // its own wait budget instead of borrowing time from the HTTP hold.
            barrier.startDriver(action: drivePreparation)
            XCTAssertTrue(response.release())
            _ = await firstDrain.value
        } else {
            barrier.startDriver(action: drivePreparation)
            await model.performManualSyncOpportunity(processPendingTypes: { false })
        }
        try await barrier.joinDriver()
        let observation = barrier.observation()
        _ = try XCTUnwrap(observation.entered && observation.actionBeforeRelease ? true : nil,
            "Fixture must change or inspect durable inputs after HTTP 202 and before local Sleep ACK.")

        let reopenedOutbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let reopenedSleep = try FileSleepSyncManifestStore(fileURL: sleepURL)
        if change == .replacePayload {
            XCTAssertEqual(recorder.payloads, [original])
            XCTAssertEqual(recorder.acceptedPayloads, [original])
            XCTAssertNil(try reopenedCursor(oldCheckpoint))
            XCTAssertNil(try reopenedCursor(nextCheckpoint))
            XCTAssertNil(try reopenedOutbox.directFinalizationRecordReady(receiverIdentity: binding))
            XCTAssertEqual(try reopenedOutbox.pendingItems(), oldItems)
            XCTAssertEqual(try Data(contentsOf: head.fileURL), independent)
            XCTAssertEqual(try reopenedSleep.loadManifest(), fixture.initialManifest)
            XCTAssertEqual(try reopenedSleep.loadPendingTransition(), pending)
            return
        }
        XCTAssertEqual(recorder.payloads, [original, sibling], "The first drain must not retry the original bytes.")
        XCTAssertEqual(recorder.acceptedPayloads, [original, sibling])
        let oldAfterFirstDrain = try reopenedCursor(oldCheckpoint)
        let nextAfterFirstDrain = try reopenedCursor(nextCheckpoint)
        XCTAssertEqual(oldAfterFirstDrain, oldCheckpoint.cursorValue)
        XCTAssertNil(nextAfterFirstDrain)
        XCTAssertEqual(try reopenedSleep.loadManifest(), transition.manifest)
        XCTAssertNil(try reopenedSleep.loadPendingTransition())
        if change == .append || appendDuringNutrition || nutritionSibling {
            let appended = try XCTUnwrap(appendedItem)
            let remaining = try reopenedOutbox.pendingItems()
            XCTAssertEqual(remaining, [appended], "The first drain must leave only the independent item.")
            XCTAssertEqual(try remaining.first.map { try Data(contentsOf: $0.fileURL) }, independent)
            if nutritionSibling {
                XCTAssertNil(fixture.outbox.preparedNutritionPayloads[appended.id],
                    "The first drain must not decode the unrelated appended item.")
            }

            // A missing old checkpoint is a first-drain failure, not a reason to
            // skip observing the real retry. Only let it consume this fixture's bytes.
            let seededItems = oldItems + [appended]
            let seededPayloads = [original, sibling, independent]
            guard fixture.settings.receiverBindingID == binding,
                  fixture.settings.receiverSettingsGenerationToken == generation,
                  remaining.last == appended,
                  seededItems.suffix(remaining.count).elementsEqual(remaining),
                  try zip(remaining, seededPayloads.suffix(remaining.count)).allSatisfy({
                      try Data(contentsOf: $0.0.fileURL) == $0.1
                  }) else {
                XCTFail("Retry was not safe: the remaining FIFO was not an intact suffix of the synthetic fixture.")
                return
            }
            let firstPosts = recorder.payloads
            await model.performManualSyncOpportunity(processPendingTypes: { false })
            let posts = recorder.payloads
            let originalPosts = posts.filter { $0 == original }.count
            let siblingPosts = posts.filter { $0 == sibling }.count
            let independentPosts = posts.filter { $0 == independent }.count
            let oldAfterRetry = try reopenedCursor(oldCheckpoint)
            let nextAfterRetry = try reopenedCursor(nextCheckpoint)
            let marker = nutritionSibling ? "DIRECT_SLEEP_NUTRITION_CONTINUATION"
                : (appendDuringNutrition ? "DIRECT_SLEEP_EARLY_APPEND_RETRY" : "DIRECT_SLEEP_APPEND_RETRY")
            print("\(marker) originalPOSTs=\(originalPosts) independentPOSTs=\(independentPosts) "
                + "siblingPOSTs=\(siblingPosts) firstSiblingPOSTs=\(firstPosts.filter { $0 == sibling }.count) "
                + "firstOldCommitted=\(oldAfterFirstDrain == oldCheckpoint.cursorValue) "
                + "firstNextAbsent=\(nextAfterFirstDrain == nil) "
                + "retryOldCommitted=\(oldAfterRetry == oldCheckpoint.cursorValue) "
                + "retryNextCommitted=\(nextAfterRetry == nextCheckpoint.cursorValue)")
            XCTAssertEqual(originalPosts, 1, "Original POST count after foreground retry.")
            XCTAssertEqual(siblingPosts, 1, "Sibling POST count after foreground retry.")
            XCTAssertEqual(independentPosts, 1, "Independent POST count after foreground retry.")
            XCTAssertEqual(Array(posts.dropFirst(firstPosts.count)), [independent],
                "Only the independent payload should be POSTed on the second opportunity.")
            XCTAssertEqual(posts, [original, sibling, independent])
            XCTAssertEqual(recorder.acceptedPayloads, [original, sibling, independent])
            XCTAssertEqual(oldAfterRetry, oldCheckpoint.cursorValue)
            XCTAssertEqual(nextAfterRetry, nextCheckpoint.cursorValue)
        }
        XCTAssertTrue(try FileOutbox(directory: fixture.outbox.directoryURL).pendingItems().isEmpty)
        #endif
    }

    func testAcceptedPlainResponseSurvivesUnsavedURLDraft() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires isolated test host.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let instant = Date(timeIntervalSince1970: 1_700_000_000)
        // A connection-check payload declares every type (including Sleep).
        // Use a supported, genuinely plain batch to hit the post-2xx path.
        let bytes = try HealthBridgeBatchEncoder().encode(StepCountSyncBatchFactory.makeAnchoredStepBatch(
            changes: HealthKitAnchoredStepChanges(
                stepSamples: [], deletedStepSamples: [], anchorCursorValue: "draft-test-anchor",
                windowStart: instant, windowEnd: instant.addingTimeInterval(60)
            ),
            generatedAt: instant.addingTimeInterval(60)
        ))
        _ = try fixture.outbox.enqueue(bytes, receiverIdentity: binding)
        let model = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            scheduleDirectBackgroundUploads: { .init() }, requestProjectionReadAuthorization: { _ in
                throw CocoaError(.featureUnsupported)
            }
        )
        await model.bootstrap()
        let held = HeldFirstProtocolResponse()
        fixture.recorder.setHeldResponseHandler(forPayload: bytes) { resume in held.holdFirst(resume) }
        let drain = Task { await model.performManualSyncOpportunity(processPendingTypes: { false }) }
        await fulfillment(of: [held.held], timeout: 5)
        XCTAssertEqual(fixture.recorder.payloads, [bytes], "The held response must belong to the plain upload.")
        XCTAssertNil(model.lastAcceptedTransferObservation)
        let committedURL = fixture.settings.receiverURLString
        model.receiverURLString = "https://draft.invalid/v1/batches"
        XCTAssertTrue(held.release())
        _ = await drain.value
        XCTAssertEqual(fixture.settings.receiverURLString, committedURL)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(model.lastAcceptedTransferObservation?.bindingID, binding)
        XCTAssertEqual(model.lastAcceptedTransferObservation?.evidenceKind, .directResponse)
        let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
        XCTAssertNil(try reopened.directFinalizationRecordReady(receiverIdentity: binding))
        model.receiverURLString = committedURL
        await model.performManualSyncOpportunity(processPendingTypes: { false })
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [bytes])
        try await checkInlineQueueAfterEachAcceptance(model, fixture: fixture, bytes: bytes, binding: binding)
        #endif
    }

    private func checkInlineQueueAfterEachAcceptance(
        _ model: HealthBridgeCompanionViewModel, fixture: DirectSleepPreparationFixture, bytes: Data, binding: String
    ) async throws {
        let replies = (0..<5).map { _ in HeldFirstProtocolResponse() }
        _ = try fixture.outbox.enqueueSequence(Array(repeating: bytes, count: replies.count), receiverIdentity: binding)
        fixture.recorder.setHeldResponseHandler(forPayload: bytes) { resume in
            replies.contains { $0.holdFirst(resume) }
        }
        let drain = Task { await model.performManualSyncOpportunity(processPendingTypes: { false }) }
        for (index, reply) in replies.enumerated() {
            await fulfillment(of: [reply.held], timeout: 5)
            let remaining = replies.count - index
            XCTAssertEqual(model.pendingOutboxCount, remaining)
            XCTAssertEqual(model.syncPresentation.phase, .syncing)
            XCTAssertEqual(model.syncPresentation.detail, "Checking for changes and syncing available data.")
            XCTAssertTrue(reply.release())
        }
        _ = await drain.value
        XCTAssertEqual(model.pendingOutboxCount, 0)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testReceiverReplacementRequiresOldOwnerToUnlinkRetiredPlainACKBeforeNewCheckpoint() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let oldBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let oldGeneration = fixture.settings.receiverSettingsGenerationToken
        let oldConnection = try fixture.settings.currentConnectionRecordV2()
        let directory = fixture.outbox.directoryURL
        let journal = directory.appendingPathComponent(".enqueue-transaction")
        let fault = SleepJournalUnlinkInterruption(journalURL: journal, afterUnlink: false)
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let oldPayload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: date))
        let oldItem = try fixture.outbox.enqueue(oldPayload, receiverIdentity: oldBinding)
        let observations = makeResetTestTransferStore(root: fixture.root, defaults: fixture.defaults)
        let cursors = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
        let sourceKey = "synthetic-replacement-source"
        let cursorKind = "synthetic-replacement-kind"
        let oldCursor = "synthetic-old-cursor"
        try cursors.saveCursorValue(oldCursor, receiverBindingID: oldBinding, sourceKey: sourceKey, cursorKind: cursorKind)
        var replacementDrainCount = 0
        var imported: (binding: String, generation: String)?
        var requestedFreshReadAuthorization: [[String]] = []

        func cursor(for binding: String) throws -> String? {
            try cursors.cursorValue(receiverBindingID: binding, sourceKey: sourceKey, cursorKind: cursorKind)
        }

        func open(_ outbox: FileOutbox) async throws -> HealthBridgeCompanionViewModel {
            let model = try makeViewModel(
                root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
                pairingStateStore: ReceiverPairingStateStore(
                    pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                    cancellationStore: MemoryReceiverTokenStore(),
                    installationIDGenerator: { DirectSleepPreparationFixture.installationID }
                ),
                outbox: outbox, receiverClient: ReceiverClient(session: fixture.session),
                automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                    fileURL: fixture.root.appendingPathComponent("diagnostics.json")
                ),
                readAnchoredStepChanges: { _, _, _ in
                    XCTFail("This fixture must not execute a fresh Steps read.")
                    throw CocoaError(.featureUnsupported)
                },
                scheduleDirectBackgroundUploads: { .init() },
                terminalBackgroundPayloadDrain: {
                    replacementDrainCount += 1
                    XCTAssertEqual(fixture.settings.receiverBindingID, imported?.binding ?? oldBinding)
                    XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, imported?.generation ?? oldGeneration)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
                    XCTAssertEqual(try? cursor(for: oldBinding), imported == nil ? oldCursor : nil)
                    return true
                },
                platformBackgroundPayloadDrain: { true },
                requestProjectionReadAuthorization: { types in
                    // Sync Now offers fresh Steps only after a successful FIFO flush.
                    requestedFreshReadAuthorization.append(types)
                    XCTAssertEqual(fixture.recorder.acceptedPayloads.count, 2)
                    XCTAssertTrue(try outbox.pendingItems().isEmpty)
                    throw CocoaError(.featureUnsupported)
                }
            )
            await model.bootstrap()
            return model
        }

        let writer = try await open(FileOutbox(directory: directory, fileManager: fault))
        await writer.performManualSyncOpportunity(processPendingTypes: { false })
        XCTAssertEqual(fault.interruptions, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldItem.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(fixture.recorder.payloads, [oldPayload])
        XCTAssertTrue(requestedFreshReadAuthorization.isEmpty)
        let networkInvocationsAfterOldUpload = fixture.recorder.invocationCount
        let oldObservation = try XCTUnwrap(observations.load(bindingID: oldBinding, generation: oldGeneration))

        let outbox = try FileOutbox(directory: directory, fileManager: fault)
        let oldRecord = try XCTUnwrap(outbox.directFinalizationRecordReady(receiverIdentity: oldBinding))
        XCTAssertEqual(oldRecord.itemIDs, [oldItem.id])
        XCTAssertNil(oldRecord.cursorCheckpoint)
        XCTAssertTrue(oldRecord.pendingGenerationRetirements.isEmpty)
        XCTAssertNil(try outbox.directSleepCleanupIntent(for: oldRecord))
        XCTAssertTrue(try outbox.uncheckedDirectAcknowledgmentIDs(for: oldRecord).isEmpty)
        XCTAssertTrue(try outbox.hasDirectAcknowledgmentWithSleepChecked(
            itemID: oldItem.id, receiverIdentity: oldBinding
        ))
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())

        let reopened = try await open(outbox)
        XCTAssertEqual(fault.interruptions, 2, "Bootstrap retries the journal unlink under the old binding.")
        func replaceReceiver() async {
            reopened.receiverURLString = "http://127.0.0.1:8766/v1/batches"
            reopened.bearerToken = "synthetic-plain-ack-replacement"
            await reopened.saveReceiverSettings()
        }
        await replaceReceiver()
        XCTAssertTrue(reopened.statusIsError)
        XCTAssertEqual(fault.interruptions, 3, "The replacement attempted local cleanup while still under the old authority.")
        XCTAssertEqual(replacementDrainCount, 0)
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), oldConnection)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, oldGeneration)
        XCTAssertEqual(try cursor(for: oldBinding), oldCursor)
        XCTAssertEqual(try outbox.directFinalizationRecordReady(receiverIdentity: oldBinding), oldRecord)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(fixture.recorder.payloads, [oldPayload])
        XCTAssertEqual(fixture.recorder.invocationCount, networkInvocationsAfterOldUpload)
        guard fixture.settings.receiverBindingID == oldBinding else { return }

        fault.stopInterrupting()
        await replaceReceiver()
        let importedBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let importedGeneration = fixture.settings.receiverSettingsGenerationToken
        XCTAssertNotEqual(importedBinding, oldBinding)
        XCTAssertNotEqual(importedGeneration, oldGeneration)
        XCTAssertEqual(replacementDrainCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: oldBinding))
        XCTAssertNil(try cursor(for: importedBinding))
        XCTAssertEqual(observations.load(bindingID: oldBinding, generation: oldGeneration), oldObservation)
        XCTAssertNil(observations.load(bindingID: importedBinding, generation: importedGeneration))
        XCTAssertNil(reopened.lastAcceptedTransferObservation)
        XCTAssertEqual(fixture.recorder.payloads, [oldPayload], "Replacement must not resend accepted bytes.")
        XCTAssertEqual(fixture.recorder.invocationCount, networkInvocationsAfterOldUpload)
        XCTAssertTrue(requestedFreshReadAuthorization.isEmpty)
        guard importedBinding != oldBinding else { return }

        // The new owner must enroll before it can queue the next checkpoint.
        imported = (importedBinding, importedGeneration)
        fixture.recorder.pairingCompletion = Data("""
            {"schema_id":"health_bridge.receiver_pairing_completion.v1","schema_version":"1.0.0",
             "label":"Synthetic replacement","receiver_url":"http://127.0.0.1:8766/v1/batches"}
            """.utf8)
        let enrolled = try await open(outbox)
        enrolled.manualPairingServer = "http://127.0.0.1:8766"
        enrolled.manualPairingCode = "abcde fghjk mnpqr"
        XCTAssertTrue(enrolled.canRedeemManualPairing)
        await enrolled.redeemManualPairing()
        let newBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let newGeneration = fixture.settings.receiverSettingsGenerationToken
        XCTAssertNotEqual(newBinding, importedBinding)
        XCTAssertNotEqual(newGeneration, importedGeneration)
        XCTAssertEqual(replacementDrainCount, 2)
        XCTAssertEqual(fixture.recorder.invocationCount, networkInvocationsAfterOldUpload + 1)
        XCTAssertEqual(fixture.recorder.payloads, [oldPayload])

        let newPayload = try HealthBridgeBatchEncoder().encode(
            ConnectionTestBatchFactory.make(now: date.addingTimeInterval(60))
        )
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: newBinding, sourceKey: sourceKey, cursorKind: cursorKind, cursorValue: "synthetic-new-cursor"
        )
        let newItems = try outbox.enqueueSequence([newPayload], receiverIdentity: newBinding, cursorCheckpoint: checkpoint)
        let newItem = try XCTUnwrap(newItems.first)
        await enrolled.performManualSyncOpportunity(processPendingTypes: { false })

        XCTAssertEqual(try cursor(for: newBinding), checkpoint.cursorValue)
        XCTAssertNil(try cursor(for: oldBinding))
        XCTAssertNil(try outbox.pendingCursorCheckpoint())
        XCTAssertFalse(try outbox.hasDirectAcknowledgmentWithSleepChecked(itemID: newItem.id, receiverIdentity: newBinding))
        XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: oldBinding))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(fault.interruptions, 3)
        XCTAssertNil(observations.load(bindingID: oldBinding, generation: oldGeneration))
        XCTAssertEqual(observations.load(bindingID: newBinding, generation: newGeneration)?.evidenceKind, .directResponse)
        XCTAssertEqual(requestedFreshReadAuthorization, [["steps"]])
        XCTAssertEqual(fixture.recorder.payloads, [oldPayload, newPayload])
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [oldPayload, newPayload])
        #endif
    }

    func testReceiverReplacementWaitsForCheckedSleepCollectionFinalization() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let oldConnection = try fixture.settings.currentConnectionRecordV2()
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let sleepPayload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let siblingPayload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: date))
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: try XCTUnwrap(fixture.initialManifest.sourceKey),
            cursorKind: SleepSyncBatchFactory.anchoredCursorKind, cursorValue: fixture.nextAnchor
        )
        let items = try fixture.outbox.enqueueSequence(
            [sleepPayload, siblingPayload], receiverIdentity: binding, cursorCheckpoint: checkpoint,
            pendingGenerationRetirements: fixture.generations
        )
        try fixture.sleep.savePendingTransition(SleepSyncPendingTransition(
            payload: sleepPayload, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: items[0].id
        ))

        func openViewModel(outbox: FileOutbox) async throws -> HealthBridgeCompanionViewModel {
            let vm = try makeViewModel(
                root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
                pairingStateStore: ReceiverPairingStateStore(
                    pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                    cancellationStore: MemoryReceiverTokenStore(),
                    installationIDGenerator: { DirectSleepPreparationFixture.installationID }
                ),
                outbox: outbox, receiverClient: ReceiverClient(session: fixture.session),
                automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                    fileURL: fixture.root.appendingPathComponent("diagnostics.json")
                ),
                scheduleDirectBackgroundUploads: { .init() },
                terminalBackgroundPayloadDrain: { true }, platformBackgroundPayloadDrain: { true },
                requestProjectionReadAuthorization: { _ in
                    XCTFail("Queued retry must not collect new data")
                    throw CocoaError(.featureUnsupported)
                }
            )
            await vm.bootstrap()
            return vm
        }

        let replacementURL = "http://127.0.0.1:8766/v1/batches"
        let replacementToken = "synthetic-checkpoint-replacement"
        func replaceReceiver(_ vm: HealthBridgeCompanionViewModel) async {
            vm.receiverURLString = replacementURL
            vm.bearerToken = replacementToken
            await vm.saveReceiverSettings()
        }

        let initial = try await openViewModel(outbox: fixture.outbox)
        let cursorURL = fixture.root.appendingPathComponent("cursors.json")
        let cursors = try FileSyncCursorStore(fileURL: cursorURL)
        func cursor(for binding: String, in store: FileSyncCursorStore) throws -> String? {
            try store.cursorValue(
                receiverBindingID: binding, sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind
            )
        }
        // Keep the cursor file readable while refusing atomic replacement of that file alone.
        guard chflags(cursorURL.path, UInt32(UF_APPEND)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = chflags(cursorURL.path, 0) }
        XCTAssertThrowsError(try cursors.saveCursorValue(
            checkpoint.cursorValue, receiverBindingID: binding,
            sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind
        ))
        // Arm the sibling failure after the bodyless health check and the Sleep response status are decided.
        fixture.recorder.setBeforeResponse { [weak recorder = fixture.recorder] payload, _ in
            if payload == sleepPayload {
                recorder?.setFailedCursorKinds(["connection_test"])
            }
        }
        await initial.performManualSyncOpportunity(processPendingTypes: { false })

        XCTAssertEqual(fixture.recorder.acceptedPayloads, [sleepPayload])
        XCTAssertTrue(try fixture.outbox.hasDirectAcknowledgmentWithSleepChecked(
            itemID: items[0].id, receiverIdentity: binding
        ))
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [items[1].id])
        XCTAssertNil(try fixture.outbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertNil(try cursor(for: binding, in: cursors))
        let attemptsBeforeReplacement = fixture.recorder.payloads
        XCTAssertEqual(attemptsBeforeReplacement, [sleepPayload, siblingPayload])
        await replaceReceiver(initial)
        XCTAssertEqual(fixture.recorder.payloads, attemptsBeforeReplacement, "Replacement must not POST the pending sibling")
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), oldConnection)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)

        initial.receiverURLString = fixture.settings.receiverURLString
        initial.bearerToken = try fixture.settings.loadBearerToken()
        fixture.recorder.setFailedCursorKinds([])
        await initial.performManualSyncOpportunity(processPendingTypes: { false })
        XCTAssertTrue(initial.statusIsError)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [sleepPayload, siblingPayload])
        let posts = fixture.recorder.payloads
        XCTAssertEqual(posts, [sleepPayload, siblingPayload, siblingPayload])

        let outbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let reopenedCursors = try FileSyncCursorStore(fileURL: cursorURL)
        let sleep = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        let background = BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
        let observations = makeResetTestTransferStore(root: fixture.root, defaults: fixture.defaults)
        let observation = try XCTUnwrap(observations.load(bindingID: binding, generation: generation))
        let record = try XCTUnwrap(outbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertEqual(record.itemIDs, items.map(\.id))
        XCTAssertEqual(record.cursorCheckpoint, checkpoint)
        XCTAssertEqual(record.eligiblePendingGenerationRetirements, fixture.generations)
        let reopened = try await openViewModel(outbox: outbox)
        XCTAssertTrue(reopened.statusMessage.contains("Private upload storage needs recovery"))
        await replaceReceiver(reopened)

        XCTAssertTrue(reopened.statusMessage.contains("code=transition_requires_empty_outbox"))
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), oldConnection)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        let activeBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        XCTAssertEqual(activeBinding, binding, "Replacement must not create a new binding before finalization")
        XCTAssertNil(try cursor(for: binding, in: reopenedCursors))
        if activeBinding != binding {
            XCTAssertNil(try cursor(for: activeBinding, in: reopenedCursors))
            XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: activeBinding))
        }
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try outbox.directFinalizationRecordReady(receiverIdentity: binding), record)
        XCTAssertNil(try outbox.directSleepCleanupIntent(for: record))
        for item in items {
            XCTAssertTrue(try outbox.hasDirectAcknowledgmentWithSleepChecked(
                itemID: item.id, receiverIdentity: binding
            ))
        }
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), transition.manifest)
        XCTAssertEqual(try background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(observations.load(bindingID: binding, generation: generation), observation)
        XCTAssertEqual(fixture.recorder.payloads, posts)

        guard activeBinding == binding else { return }
        guard chflags(cursorURL.path, 0) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        await reopened.retryPrivateStorage()
        XCTAssertEqual(try cursor(for: binding, in: reopenedCursors), checkpoint.cursorValue)
        XCTAssertTrue(try background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertEqual(observations.load(bindingID: binding, generation: generation), observation)
        XCTAssertEqual(fixture.recorder.payloads, posts, "Authorized recovery must not repost accepted payloads")

        await replaceReceiver(reopened)
        let newBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        XCTAssertNotEqual(newBinding, binding)
        XCTAssertNotEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(fixture.settings.receiverURLString, replacementURL)
        XCTAssertEqual(try fixture.settings.loadBearerToken(), replacementToken)
        XCTAssertNil(try cursor(for: newBinding, in: reopenedCursors))
        XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: newBinding))
        XCTAssertNil(reopened.lastAcceptedTransferObservation)
        XCTAssertEqual(fixture.recorder.payloads, posts)
    }

    func testManualQueuedStepsWithAutomaticSyncEnabledDoesNotReenterTransferGate() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        var reachedManualAuthorization = false
        let runtime = try await makeIssue63InlineRuntime(
            fixture,
            requestProjectionReadAuthorization: { types in
                XCTAssertEqual(types, ["steps"])
                reachedManualAuthorization = true
                throw AutomaticStepsFaultFixture.ReadFailure.injected
            }
        )
        let generations = try fixture.admit(["steps"])
        fixture.recorder.setResponseStatusCode(500)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let queued = try XCTUnwrap(outbox.pendingItems().first)
        let payload = try Data(contentsOf: queued.fileURL)
        XCTAssertEqual(try outbox.pendingItems().count, 1)
        XCTAssertFalse(try outbox.hasPendingGenerationRetirements(generations))
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
        fixture.recorder.setResponseStatusCode(202)
        runtime.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        let finished = expectation(description: "Manual queued Steps retry completed")
        let action = Task { @MainActor in
            await runtime.viewModel.syncAllNow()
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 10)
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await action.value
        await runtime.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(fixture.recorder.acceptedPayloads.first, payload)
        try assertStepsFaultCompletion(fixture)
        XCTAssertTrue(reachedManualAuthorization)
        XCTAssertFalse(runtime.viewModel.syncPresentationIsActive)
    }

    private func runOnlineManualQueuedRetry(pendingSleep: Bool) async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
            receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
            historyDepth: .allAvailable, historyStartDate: nil
        ))
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let item = try fixture.outbox.enqueueIfAbsent(payload, receiverIdentity: binding).item
        if pendingSleep {
            try fixture.sleep.savePendingTransition(SleepSyncPendingTransition(
                payload: payload, manifest: transition.manifest,
                receiverBindingID: binding,
                connectionGeneration: fixture.settings.receiverSettingsGenerationToken,
                outboxItemID: item.id
            ))
        }
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        defer { PayloadFenceURLProtocol.networkRecorder = nil }
        var reachedCollection = false
        var authorizedTypes: [String] = []
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            sleepManifestStore: fixture.sleep,
            readAnchoredStepChanges: { _, _, _ in
                reachedCollection = true
                throw URLError(.cannotParseResponse)
            },
            scheduleDirectBackgroundUploads: { .init() },
            terminalBackgroundPayloadDrain: { true },
            platformBackgroundPayloadDrain: { true },
            requestProjectionReadAuthorization: { types in
                authorizedTypes = types
                XCTAssertEqual(fixture.recorder.acceptedPayloads, [payload])
                XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
                XCTAssertNil(try fixture.sleep.loadPendingTransition())
            }
        )
        await viewModel.bootstrap()
        XCTAssertFalse(viewModel.backgroundSyncEnabled)
        XCTAssertTrue(viewModel.canSendConnectionTest)
        XCTAssertEqual(viewModel.pendingOutboxCount, 1)
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false }, executeQuery: { _ in XCTFail("Synthetic readers only.") },
            stopQuery: { _ in }, enableDelivery: { _, completion in completion(false, nil) },
            disableDelivery: { _ in })
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator)
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel, automaticSyncPlatform: platform)

        await viewModel.syncAllNow()
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(fixture.recorder.acceptedPayloads, [payload])
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(try fixture.sleep.loadManifest(),
            pendingSleep ? transition.manifest : fixture.initialManifest)
        XCTAssertTrue(reachedCollection, "Manual retry must finish before the next synthetic reader runs.")
        XCTAssertEqual(authorizedTypes, ["steps"])
        XCTAssertFalse(viewModel.backgroundSyncEnabled)
        XCTAssertFalse(viewModel.syncPresentationIsActive)
    }

    func testOfflineManualPreflightPrecedesPendingSleepEffects() async throws {
        for enabled in [false, true].shuffled() {
            try await runOfflinePendingSleepPreflight(enabled: enabled)
        }
    }

    private func runOfflinePendingSleepPreflight(enabled: Bool) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        XCTFail("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        return
        #else
        // Given: real durable pending work, real stores, and only synthetic boundary IO.
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(enabled)
        let trace = OfflinePreflightTrace()
        OfflinePreflightURLProtocol.trace = trace
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflinePreflightURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            OfflinePreflightURLProtocol.trace = nil
        }
        let finished = expectation(description: "Whole manual action completed")
        var readCount = 0
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json")),
            sleepManifestStore: fixture.sleep,
            readAnchoredSleepChanges: { anchor, start, now in
                readCount += 1
                trace.record("reader.enter")
                XCTAssertEqual(anchor, fixture.previousAnchor)
                XCTAssertNil(start)
                trace.record("reader.return")
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [], deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor, receivedAt: now
                )
            },
            automaticSyncEligibleTypeCodesForTesting: ["sleep_analysis"],
            scheduleDirectBackgroundUploads: {
                let count = try fixture.outbox.pendingItems().count
                trace.record("schedule.queue=\(count)")
                return .init()
            },
            terminalBackgroundPayloadDrain: { true },
            platformBackgroundPayloadDrain: { true }
        )
        await viewModel.bootstrap()
        XCTAssertEqual(viewModel.automaticSyncRuntimeIsReady, enabled)
        XCTAssertTrue(viewModel.canSendConnectionTest)
        XCTAssertEqual(viewModel.automaticSyncSelectedEligibleTypeCodes(), ["sleep_analysis"])
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Synthetic reproduction must not execute HealthKit queries.") },
            stopQuery: { _ in }, enableDelivery: { _, completion in completion(false, nil) },
            disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
        trace.reset()

        // When: the actual Sync Now entry runs through the actual automatic engine.
        let action = Task { @MainActor in
            await viewModel.syncAllNow()
            trace.record("manual.finished")
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 15)
        action.cancel()
        await action.value
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()

        // Then: inspect actual durable effects, not a processPendingTypes callback.
        let items = try fixture.outbox.pendingItems()
        let pending = try fixture.sleep.loadPendingTransition()
        let events = trace.events
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertFalse(viewModel.syncPresentationIsActive)
        XCTAssertEqual(events.filter { $0 == "http.GET./health.failed" }.count, 1)
        XCTAssertFalse(events.contains { $0.hasPrefix("http.POST") })
        XCTAssertNil(pending)
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(
            events.filter { !$0.hasPrefix("schedule.queue=") },
            ["http.GET./health.failed", "manual.finished"]
        )
        XCTAssertTrue(
            events.filter { $0.hasPrefix("schedule.queue=") }.allSatisfy { $0 == "schedule.queue=0" }
        )
        XCTAssertEqual(readCount, 0, "Failed manual reachability must precede all collection in the action.")
        XCTAssertTrue(items.isEmpty, "Failed manual reachability must not leave newly enqueued work.")
        #endif
    }

    func testIssue96ResetAndReplacementFenceSleepBeforeACK() async throws {
        for boundary in [Issue96CodecCase.firstJournal, .trackedJournal] {
            for invalidation in [Issue96CodecInvalidation.replace, .reset] {
                try await runIssue96SuspensionFence(boundary, invalidation: invalidation)
            }
        }
        try await runIssue96SuspensionFence(.pendingReplay, invalidation: .replace)
    }

    func testIssue96CancellationAndReplacementPreserveEarnedSleepACK() async throws {
        for invalidation in [Issue96CodecInvalidation.cancel, .replace] {
            try await runIssue96SuspensionFence(.completion, invalidation: invalidation)
        }
    }

    func testIssue96MissingPayloadWithoutACKRetriesBeforeProgress() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture(
            nightCount: 3, childrenPerNight: 16,
            historyOrigin: Date(timeIntervalSince1970: 1_300_000_000)
        )
        defer { fixture.cleanUp() }
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(addedSamples: [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
            receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
            historyDepth: .allAvailable, historyStartDate: nil
        ))
        let pending = SleepSyncPendingTransition(
            payload: try HealthBridgeBatchEncoder().encode(transition.batch), manifest: transition.manifest,
            receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
            connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        )
        try fixture.sleep.savePendingTransition(pending)
        let binding = pending.receiverBindingID
        let item = try fixture.outbox.enqueue(pending.payload, receiverIdentity: binding)
        let tracked = pending.assigningOutboxItemID(item.id)
        try fixture.sleep.savePendingTransition(tracked)
        let cursorStore = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
        XCTAssertFalse(try OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: cursorStore)
            .recordDirectReceiverAcceptance(itemID: item.id, receiverBindingID: binding))

        let reopenedOutbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let reopenedStore = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        XCTAssertTrue(try reopenedOutbox.pendingItems().isEmpty)
        XCTAssertNil(try reopenedOutbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertNil(try reopenedOutbox.directSleepCleanupRecord(receiverBindingID: binding, itemID: item.id))
        XCTAssertFalse(try reopenedOutbox.hasUncheckedDirectAcknowledgment(itemID: item.id, receiverBindingID: binding))
        XCTAssertEqual(try reopenedStore.loadPendingTransition(), tracked)
        XCTAssertEqual(try reopenedStore.loadManifest(), fixture.initialManifest)
        let audit = Issue96CodecAudit(
            root: fixture.root, committed: fixture.initialManifest, recorder: fixture.recorder)
        fixture.recorder.setBeforeResponse { payload, _ in try audit.beforeACK(payload) }
        var enqueueAttempts = 0
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: reopenedStore, outbox: reopenedOutbox,
            beforeBootstrap: { model in model.observeSleepEnqueueAttemptForTesting = { enqueueAttempts += 1 } }
        )
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertEqual(enqueueAttempts, 0)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        let foreground = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await foreground?()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
        XCTAssertEqual(enqueueAttempts, 1)
        XCTAssertEqual(try reopenedStore.loadManifest(), pending.manifest)
        XCTAssertNil(try reopenedStore.loadPendingTransition())
        XCTAssertTrue(try reopenedOutbox.pendingItems().isEmpty)
        let observation = audit.observation()
        XCTAssertEqual(observation.failures, 0)
        XCTAssertEqual(observation.preACKChecks, 1)
        let retried = try XCTUnwrap(observation.pendingBeforeACK)
        XCTAssertEqual(retried.id, pending.id)
        XCTAssertNotEqual(retried.outboxItemID, item.id)
        #endif
    }

    func testIssue96SleepCodecsAllowMainActorAndCompleteUnblocked() async throws {
        for scenario in [Issue96CodecCase.firstJournal, .trackedJournal, .coldManifest, .pendingReplay, .completion] {
            try await runIssue96CodecCase(scenario, blocking: true)
        }
        for scenario in [Issue96CodecCase.firstJournal, .coldManifest, .pendingReplay, .completion] {
            try await runIssue96CodecCase(scenario, blocking: false)
        }
        // Accept one HealthKit page. The reported page anchor is durable,
        // but a full page cannot prove that the observer has been drained.
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: fixture.sleep, readAnchoredSleepChanges: { anchor, _, now in
                XCTAssertTrue(anchor == fixture.previousAnchor)
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor,
                    receivedAt: now, mayHaveMoreChanges: true
                )
            }
        )
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        await runtime.automaticSyncRuntime.cancelAndWait()
        XCTAssertTrue(try fixture.sleep.loadManifest()?.anchorCursorValue == fixture.nextAnchor)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testIssue96SleepCodecDeliveryFailureRetainsPending() async throws {
        try await runIssue96CodecCase(.firstJournal, blocking: false, receiverStatus: 500)
        // An oversized baseline is rejected before the first journal write.
        let fixture = try DirectSleepPreparationFixture(
            nightCount: 3_650, childrenPerNight: 16,
            historyOrigin: Date(timeIntervalSince1970: 1_300_000_000), cursorless: true
        )
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        _ = await runtime.viewModel.syncRecentSleepSessions(executionMode: .automatic)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertTrue(runtime.viewModel.statusMessage.contains("size limit"))
        XCTAssertTrue(try fixture.sleep.loadManifest() == fixture.initialManifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testIssue96AutomaticSleepPreparationKeepsMainActorResponsive() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let audit = Issue96CodecAudit(
            root: fixture.root, committed: fixture.initialManifest, recorder: fixture.recorder)
        fixture.recorder.setBeforeResponse { payload, _ in try audit.beforeACK(payload) }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let runtime = try await makeIssue96Runtime(fixture, barrier: barrier)
        barrier.startDriver()

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        try await barrier.joinDriver()
        await runtime.automaticSyncRuntime.cancelAndWait()

        let observation = barrier.observation()
        XCTAssertTrue(observation.entered, "Automatic sync must reach the real sleep preparation boundary.")
        XCTAssertTrue(observation.actionBeforeRelease, "MainActor must run while sleep preparation is blocked.")
        XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
        let committed = try XCTUnwrap(fixture.sleep.loadManifest())
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(committed.anchorCursorValue, fixture.nextAnchor)
        XCTAssertEqual(committed.publishedSessions, fixture.initialManifest.publishedSessions)
        XCTAssertEqual(committed.nextRevisionSequence, fixture.initialManifest.nextRevisionSequence)
        XCTAssertEqual(fixture.recorder.acceptedPayloads.count, 1)
        let payload = try XCTUnwrap(fixture.recorder.acceptedPayloads.first)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
        XCTAssertTrue(batch.sleepSessions.isEmpty, "An unchanged history must not republish sleep records.")
        XCTAssertTrue(batch.deletedRecords.isEmpty)
        XCTAssertEqual(batch.sync.cursors.map(\.cursorValue), [fixture.nextAnchor])
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [payload])
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(audit.observation().failures, 0)
        XCTAssertEqual(audit.observation().preACKChecks, 1)
    }

    func testIssue96CancellationDuringSleepPreparationCannotJournalOrAdvanceAnchor() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let runtime = try await makeIssue96Runtime(fixture, barrier: barrier)
        let operation = Task { @MainActor in
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        }
        barrier.startDriver { operation.cancel() }

        await operation.value
        try await barrier.joinDriver()
        await runtime.automaticSyncRuntime.cancelAndWait()

        let observation = barrier.observation()
        XCTAssertTrue(observation.entered)
        XCTAssertTrue(observation.actionBeforeRelease, "Cancellation must occur while preparation is blocked.")
        try assertIssue96PreparationWasAbandoned(fixture, runtime: runtime)
    }

    func testIssue96AutomaticSleepSnapshotInvalidationRetainsObserverGeneration() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let runtime = try await makeIssue96Runtime(fixture, barrier: barrier)
        barrier.startDriver {
            let revision = try fixture.sleep.revisionForSync()
            try fixture.sleep.saveManifest(fixture.initialManifest)
            XCTAssertNotEqual(try fixture.sleep.revisionForSync(), revision)
        }

        await runtime.automaticSyncRuntime.runAutomaticSync(
            reason: .observerBatch(typeCodes: ["sleep_analysis"])
        )
        try await barrier.joinDriver()
        await runtime.automaticSyncRuntime.cancelAndWait()

        XCTAssertTrue(barrier.observation().actionBeforeRelease)
        XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(recordedSleepFailure(runtime.viewModel)?.category, .cancellation)
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
    }

    func testPendingPayloadReadAllowsMainActorAndRejectsChangedFIFO() async throws {
        for invalidateFIFO in [false, true].shuffled() {
            try await runIssue96PendingPayloadRead(invalidateFIFO: invalidateFIFO)
        }
    }

    func testIssue96AutomaticSleepFIFORetirementBlocksLane() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let runtime = try await makeIssue96Runtime(fixture, barrier: barrier)
        let item = try fixture.outbox.enqueue(
            Data("{\"schema_id\":\"synthetic.independent-upload\"}".utf8),
            receiverIdentity: try XCTUnwrap(fixture.settings.receiverBindingID)
        )
        barrier.startDriver { try fixture.outbox.markUploaded(item) }

        let result = await runtime.viewModel.processAutomaticSyncType(
            "sleep_analysis", pendingGenerations: fixture.generations
        )
        try await barrier.joinDriver()
        await runtime.automaticSyncRuntime.cancelAndWait()

        XCTAssertTrue(barrier.observation().actionBeforeRelease)
        XCTAssertEqual(result, .interruptedRead)
        XCTAssertEqual(recordedSleepFailure(runtime.viewModel)?.category, .cancellation)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
    }

    func testIssue96ConnectionChangeDuringSleepPreparationCannotJournalOrAdvanceAnchor() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let runtime = try await makeIssue96Runtime(fixture, barrier: barrier)
        let previousGeneration = fixture.settings.receiverSettingsGenerationToken
        barrier.startDriver {
            try fixture.settings.save(
                receiverURLString: "http://127.0.0.1:8766/v1/batches",
                bearerToken: "synthetic-issue96-replacement-credential",
                rotateBindingID: true
            )
        }

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        try await barrier.joinDriver()
        await runtime.automaticSyncRuntime.cancelAndWait()

        let observation = barrier.observation()
        XCTAssertTrue(observation.entered)
        XCTAssertTrue(observation.actionBeforeRelease, "Connection replacement must happen before preparation completes.")
        XCTAssertNotEqual(fixture.settings.receiverSettingsGenerationToken, previousGeneration)
        try assertIssue96PreparationWasAbandoned(fixture, runtime: runtime)
    }

    func testIssue63PopulatedDailyControlsDeliverSixAndZero() async throws {
        for value in [6.0, 0.0] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            fixture.completedStepsValue = value
            let runtime = try await makeIssue63InlineRuntime(fixture)
            _ = try fixture.admit(["steps"])

            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

            XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
            XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").map(\.value), [value])
            XCTAssertEqual(fixture.dailyRequests, [["steps"]])
            XCTAssertTrue(try fixture.pending().isEmpty)
            XCTAssertTrue(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty)
            await runtime.automaticSyncRuntime.cancelAndWait()
        }
    }

    func testIssue63EmptyStatisticsKeepsDailyObligationAcrossRelaunch() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.emptyStepsDailyRead = true
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeIssue63InlineRuntime(fixture)
        let original = try fixture.admit(["steps"])

        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertEqual(fixture.dailyRequests, [["steps"]])
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)
        XCTAssertEqual(try fixture.pending(), original, "Empty statistics are unknown, not completed daily coverage.")
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        runtime = try await makeIssue63InlineRuntime(fixture)
        XCTAssertEqual(try fixture.pending(), original, "The unfulfilled daily obligation must survive reopening private stores.")
        let accepted = fixture.recorder.acceptedPayloads.count
        let independent = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: Date()))
        let originalRawCount = fixture.rawAnchors.count
        let reasons: [AutomaticSyncReason] = [.observer(typeCode: "weight"), .scheduledRefresh, .launchCatchUp]
        for reopen in [false, true] {
            if reopen {
                await runtime?.automaticSyncRuntime.cancelAndWait()
                runtime = try await makeIssue63InlineRuntime(fixture)
                XCTAssertEqual(try fixture.pending(), original)
            }
            for reason in reasons {
                // Independent FIFO progress must neither supply coverage nor replace the Steps generation.
                let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
                let item = try queue.enqueue(independent, receiverIdentity: fixture.receiverBindingID)
                _ = try queue.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: fixture.receiverBindingID)
                XCTAssertTrue(try queue.pendingItems().isEmpty)
                await runtime?.automaticSyncRuntime.runAutomaticSync(reason: reason)
                XCTAssertEqual(try fixture.pending(), original)
                XCTAssertEqual(fixture.dailyRequests.count, 1)
                XCTAssertEqual(fixture.recorder.acceptedPayloads.count, accepted)
            }
        }
        XCTAssertEqual(fixture.dailyRequests.count, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads.count, accepted)
        XCTAssertGreaterThan(fixture.rawAnchors.count, originalRawCount, "Daily backoff cannot block raw reconciliation")
        XCTAssertEqual(runtime?.viewModel.automaticSyncSettingsStore.lastRun?.outcome, .waitingForCoverage)
        XCTAssertEqual(try fixture.pending(), original)
        let changed = try fixture.admit(["steps"])
        XCTAssertNotEqual(changed, original)
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        XCTAssertEqual(fixture.dailyRequests.count, 2)
        XCTAssertEqual(try fixture.pending(), changed)
        runtime?.automaticSyncRuntime.protectedDataWillBecomeUnavailable()
        runtime?.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        await runtime?.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(fixture.dailyRequests.count, 3)
        XCTAssertEqual(try fixture.pending(), changed)
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty, "Never synthesize zero from an empty read.")
        await runtime?.automaticSyncRuntime.cancelAndWait()
    }

    func testRetainedResetRereadAndDeletionKeepStrictObservationOrder() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue63InlineRuntime(fixture)
        func readSteps() async throws -> HealthBridgeBatchV1 {
            let start = fixture.recorder.acceptedPayloads.count
            _ = try fixture.admit(["steps"])
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
            let bytes = try XCTUnwrap(fixture.recorder.acceptedPayloads.dropFirst(start).first)
            return try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
        }

        let first = try await readSteps()
        let sample = try XCTUnwrap(first.samples.first)
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        await runtime.viewModel.clearPendingOutbox()
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertNil(try fixture.stepCursor())
        let reread = try await readSteps()
        XCTAssertEqual(reread.samples.first?.clientRecordID, sample.clientRecordID)
        fixture.deleteRawSample = true
        let deletion = try await readSteps()
        XCTAssertTrue(deletion.samples.isEmpty)
        XCTAssertEqual(deletion.deletedRecords.map(\.clientRecordID), [sample.clientRecordID])
        let orders = try [first, reread, deletion].map(issue63Observation)
        XCTAssertEqual(Set(orders.map(\.namespace)).count, 1)
        XCTAssertLessThan(orders[0].sequence, orders[1].sequence)
        XCTAssertLessThan(orders[1].sequence, orders[2].sequence)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testRetainedResetWithUnreadableOrderBlocksUntilRestored() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue63InlineRuntime(fixture)
        _ = try fixture.admit(["steps"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        let orderFile = fixture.root.appendingPathComponent(".outbox.observation-order/checkpoint")
        let saved = try Data(contentsOf: orderFile)
        try Data("invalid".utf8).write(to: orderFile, options: .atomic)
        await runtime.viewModel.clearPendingOutbox()
        XCTAssertTrue(runtime.viewModel.statusIsError)
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        XCTAssertTrue(queue.destructiveRecoveryIsRequested)
        XCTAssertThrowsError(try queue.reserveDailyProjectionObservation())
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)

        try saved.write(to: orderFile, options: .atomic)
        await runtime.viewModel.retryPrivateStorage()
        XCTAssertFalse(queue.destructiveRecoveryIsRequested, runtime.viewModel.statusMessage)
        XCTAssertNil(try fixture.stepCursor())
        let next = try queue.reserveDailyProjectionObservation()
        let first = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: XCTUnwrap(fixture.recorder.acceptedPayloads.first))
        let previous = try issue63Observation(in: first)
        XCTAssertEqual(next.namespace, previous.namespace)
        XCTAssertGreaterThan(next.sequence, previous.sequence)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testAmbiguousReplacementCannotReuseObservationOrderEvenAfterDisconnect() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue63InlineRuntime(fixture)
        let model = runtime.viewModel
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let first = try queue.reserveDailyProjectionObservation()
        model.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        model.bearerToken = "synthetic-replacement"
        await model.saveReceiverSettings()
        XCTAssertTrue(model.statusIsError)
        let second = try queue.reserveDailyProjectionObservation()
        XCTAssertEqual(first.namespace, second.namespace)
        XCTAssertGreaterThan(second.sequence, first.sequence)
        let sleepURL = fixture.root.appendingPathComponent("sleep.json")
        let header = sleepURL.appendingPathExtension("header")
        let staged = header.appendingPathExtension("pending-write")
        let sleep = try FileSleepSyncManifestStore(fileURL: sleepURL)
        let installation = try fixture.installationStore.loadToken()
        let committed = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: model.automaticSyncConnectionGeneration, historyDepth: .allAvailable,
            historyStartDate: nil, sourceKey: "apple_health.phone." + installation.lowercased(), baselineResetEpoch: 17)
        try sleep.saveManifest(committed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: header.path))
        try Data(contentsOf: header).write(to: staged)
        _ = await model.disconnectReceiver()
        XCTAssertFalse(model.statusIsError, model.statusMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: header.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        // Recover a crash after credential removal but before header cleanup.
        let pending = SleepSyncPendingTransition(payload: Data("synthetic".utf8), manifest: committed,
            receiverBindingID: fixture.receiverBindingID, connectionGeneration: committed.receiverSettingsGeneration)
        try sleep.savePendingTransition(pending)
        try sleep.saveManifest(committed)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        let unpaired = try makeViewModel(root: fixture.root, defaults: defaults,
            settingsStore: fixture.makeSettingsStore(defaults: defaults),
            pairingStateStore: ReceiverPairingStateStore(pendingStore: fixture.pairingPendingStore,
                installationIDStore: fixture.installationStore, cancellationStore: fixture.pairingCancellationStore),
            outbox: try FileOutbox(directory: queue.directoryURL))
        await unpaired.bootstrap()
        XCTAssertFalse(FileManager.default.fileExists(atPath: header.path))
        XCTAssertEqual(try sleep.loadPendingTransition(), pending)
        XCTAssertEqual(try sleep.loadManifest(), committed)
        XCTAssertThrowsError(try queue.reserveDailyProjectionObservation())
        let manifest = try JSONDecoder().decode(Issue63OutboxOrderSnapshot.self,
            from: Data(contentsOf: queue.directoryURL.appendingPathComponent(".fifo-sequence")))
        XCTAssertNil(manifest.observationNamespace)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testIssue63ObservationReservedBeforeReadAndStableAcrossRetryAndRestart() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.completedStepsValue = 6
        fixture.captureObservationOrder = true
        fixture.recorder.setFailedStepsSampleKinds(["daily_aggregate"])
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeIssue63InlineRuntime(fixture)
        _ = try fixture.admit(["steps"])

        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(fixture.dailyRequests, [["steps"]])
        let pending = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems()
        let queued = try XCTUnwrap(pending.first, "Populated daily payload must reach the durable outbox before the injected HTTP failure.")
        let queuedBytes = try Data(contentsOf: queued.fileURL)
        let queuedBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: queuedBytes)
        XCTAssertEqual(queuedBatch.samples.map(\.value), [6])
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.recorder.setFailedStepsSampleKinds([])
        runtime = try await makeIssue63InlineRuntime(fixture)
        runtime?.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertGreaterThanOrEqual(fixture.recorder.payloads.filter { $0 == queuedBytes }.count, 2, "Retry sends the identical persisted bytes.")
        XCTAssertTrue(fixture.recorder.acceptedPayloads.contains(queuedBytes))
        XCTAssertTrue(try fixture.pending().isEmpty)
        XCTAssertEqual(fixture.ordersBeforeRead.count, 2, "ACK retry must reuse the queued observation without another HealthKit read.")
        _ = try fixture.admit(["steps"])
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        XCTAssertEqual(fixture.ordersBeforeRead.count, 4, "Both raw and statistics readers must be reached on both owners.")
        await runtime?.automaticSyncRuntime.cancelAndWait()

        let firstRawBytes = try XCTUnwrap(fixture.recorder.acceptedPayloads.first)
        let firstRaw = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: firstRawBytes)
        let rawOrder = try issue63Observation(in: firstRaw)
        let dailyOrder = try issue63Observation(in: queuedBatch)
        let latestBytes = try XCTUnwrap(fixture.recorder.acceptedPayloads.last)
        let latest = try issue63Observation(in: JSONDecoder().decode(HealthBridgeBatchV1.self, from: latestBytes))
        XCTAssertEqual(rawOrder.namespace, dailyOrder.namespace)
        XCTAssertEqual(latest.namespace, dailyOrder.namespace, "Restart retains the durable owner namespace.")
        XCTAssertLessThan(rawOrder.sequence, dailyOrder.sequence)
        XCTAssertGreaterThan(latest.sequence, dailyOrder.sequence)
        for (index, order) in [(0, rawOrder), (1, dailyOrder), (3, latest)] {
            guard fixture.ordersBeforeRead.indices.contains(index) else {
                XCTFail("Missing before-read observation at index \(index).")
                continue
            }
            let beforeRead = try XCTUnwrap(fixture.ordersBeforeRead[index])
            XCTAssertEqual(beforeRead.observationNamespace, order.namespace)
            XCTAssertGreaterThan(beforeRead.nextSequence, order.sequence, "Order must already be reserved on disk before the injected reader is entered.")
        }
        XCTAssertFalse(rawOrder.rawIntervals.isEmpty)
        XCTAssertNotNil(dailyOrder.statisticsWindow)
    }

    func testIssue63HistoricalRawChangeExpandsStatisticsBeyondRollingOverlap() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.sampleStart = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -30, to: Date()))
        fixture.completedStepsValue = 6
        let runtime = try await makeIssue63InlineRuntime(fixture)
        let cursors = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
        try cursors.saveCursorValue(
            HealthBridgeUTCFormatter.string(from: Date().addingTimeInterval(-60)),
            receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        )
        _ = try fixture.admit(["steps"])

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        let acceptedRaw = try XCTUnwrap(fixture.acceptedSamples(kind: "raw_quantity").first)
        XCTAssertEqual(acceptedRaw.value, 17)
        XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").map(\.value), [6])
        let reachedStart = try XCTUnwrap(fixture.dailyWindowStarts.first)
        let affectedDay = Calendar.current.startOfDay(for: fixture.sampleStart)
        XCTAssertLessThanOrEqual(reachedStart, affectedDay, "An accepted historical raw change must not be stranded outside the three-day statistics overlap.")
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    private func issue63Observation(in batch: HealthBridgeBatchV1) throws -> Issue63ObservationWire {
        let cursor = try XCTUnwrap(batch.sync.cursors.first {
            $0.cursorKind == "daily_projection_observation:steps"
        }, "Successful raw/daily delivery lacks causal observation order and scope.")
        return try JSONDecoder().decode(Issue63ObservationWire.self, from: Data(cursor.cursorValue.utf8))
    }

    private func makeIssue63InlineRuntime(
        _ fixture: AutomaticStepsFaultFixture,
        requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)? = nil
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw Issue63FixtureError.isolatedHostRequired
        #else
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        fixture.sessions.append(session)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: defaults,
            settingsStore: fixture.makeSettingsStore(defaults: defaults),
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: fixture.pairingPendingStore,
                installationIDStore: fixture.installationStore,
                cancellationStore: fixture.pairingCancellationStore,
                installationIDGenerator: { "synthetic-issue63-installation" }
            ),
            outbox: try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")),
            receiverClient: ReceiverClient(session: session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json")),
            readAnchoredStepChanges: { try fixture.readRaw(anchor: $0, start: $1, receivedAt: $2) },
            automaticSyncEligibleTypeCodesForTesting: ["steps"],
            readDailyActivityAggregates: { try fixture.readDaily(types: $0, start: $1, end: $2, calendar: $3) },
            scheduleDirectBackgroundUploads: { fixture.declineBackgroundScheduling() },
            terminalBackgroundPayloadDrain: { true },
            platformBackgroundPayloadDrain: { true },
            requestProjectionReadAuthorization: requestProjectionReadAuthorization
        )
        viewModel.directExecutionContext = { _, _ in .activeForeground }
        await viewModel.bootstrap()
        XCTAssertFalse(viewModel.statusIsError, viewModel.statusMessage)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Issue63 tests must use the injected raw/daily readers.") },
            stopQuery: { _ in }, enableDelivery: { _, completion in completion(false, nil) },
            disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
        #endif
    }

    func testAutomaticReadOutcomesKeepDiagnosticsAndPendingDebt() async throws {
        let rows: [(types: [String], failRawRead: Bool)] = [
            (["steps"], true), (["basal_energy", "steps"], true), (["basal_energy", "steps"], false)
        ]
        try await AppTestRow.run(rows) { input, row in
            try await self.exerciseIssue83AutomaticReadOutcome(row, eligibleTypeCodes: input.types, failRawRead: input.failRawRead)
        }
    }

    func testAutomaticRetainedDirectCursorRequiresAcceptedUploadBeforeNextRead() async throws {
        try await AppTestRow.run([false, true]) { reject, row in
            try await self.exerciseRetainedDirectCursor(row, rejectUpload: reject)
        }
    }

    func testDirectProcessingRearmsRetainedUploadAfterFailureAndExpiration() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try AutomaticStepsFaultFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.cleanUp()
        }
        let runtime = try await makeStepsFaultRuntime(
            fixture, inlineControl: true, eligibleTypeCodes: [], automaticSyncPlatform: .init(
                scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
                beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
            ), platformBackgroundPayloadDrain: { true }
        )
        await runtime.bootstrap()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let payload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let item = try queue.enqueue(payload, receiverIdentity: fixture.receiverBindingID)
        // The displayed count can lag durable work when a launch or callback expires.
        XCTAssertEqual(runtime.viewModel.pendingOutboxCount, 0)
        var submissions: [Int] = []
        let earliest = Date().addingTimeInterval(HealthBridgeBackgroundSync.defaultMinimumInterval)
        BackgroundRefreshScheduler.submitProcessingForTesting = { request in
            XCTAssertTrue(request.requiresNetworkConnectivity)
            XCTAssertGreaterThanOrEqual(request.earliestBeginDate ?? .distantPast, earliest)
            submissions.append(fixture.recorder.payloads.count)
        }

        fixture.recorder.setResponseStatusCode(500)
        let succeeded = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertFalse(succeeded)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertEqual(try queue.pendingItems(), [item])
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, [1])
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: runtime.viewModel)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, [1], "A duplicate request must not push back the retry")
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(diagnostics.latestRecord?.wakeSource.rawValue, "bg_direct_processing")
        XCTAssertEqual(runtime.viewModel.automaticSyncSettingsStore.lastWakeEvent?.source, "bg_direct_processing")
        XCTAssertEqual(runtime.viewModel.automaticSyncWakeLine, "Direct background processing wake recorded.")
        XCTAssertEqual(AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh).record.wakeSource, .backgroundAppRefresh)

        runtime.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        let started = expectation(description: "Retry reached the receiver")
        fixture.recorder.setHeldResponseHandler { _ in
            started.fulfill()
            return true
        }
        let expiring = Task { await runtime.automaticSyncRuntime.handleDirectProcessing() }
        await fulfillment(of: [started], timeout: 10)
        expiring.cancel()
        let completed = await expiring.value
        XCTAssertFalse(completed)
        XCTAssertEqual(try queue.pendingItems(), [item])
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, [1, 2])
        XCTAssertEqual(fixture.recorder.payloads, [payload, payload])

        // The system may expire a grant before its main-actor work starts.
        let expired = Task { await runtime.automaticSyncRuntime.handleDirectProcessing() }
        expired.cancel()
        let ran = await expired.value
        XCTAssertFalse(ran)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, [1, 2, 2])

        fixture.recorder.setHeldResponseHandler { _ in false }
        fixture.recorder.setResponseStatusCode(202)
        let drained = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertTrue(drained)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, [1, 2, 2], "No replacement after acceptance")
        #endif
    }

    func testAutomaticCorruptDirectFIFOBlocksDeliveryAndUnclassifiedReads() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the isolated App test host.")
        #else
        try await AppTestRow.run([0, 1]) { corruptIndex, row in
            let fixture = try AutomaticStepsFaultFixture()
            row.onCleanup { fixture.cleanUp() }
            let types = ["steps", "heart_rate"]
            let runtime = try await makeStepsFaultRuntime(
                fixture, inlineControl: true, eligibleTypeCodes: types, platformBackgroundPayloadDrain: { true }
            )
            row.joinOnCleanup(runtime)
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            let pending = try fixture.admit(types)
            let previousConfirmation = runtime.viewModel.lastAcceptedTransferObservation
            let schedulesBeforeAttempt = fixture.declinedBackgroundSchedules
            let probe = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: Date()))
            let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
            let retained = try outbox.enqueueSequence(
                [probe, probe], receiverIdentity: fixture.receiverBindingID
            )
            guard retained.count == 2 else { return XCTFail("Expected two FIFO items.") }
            let corrupt = Data("invalid queued JSON".utf8)
            try corrupt.write(to: retained[corruptIndex].fileURL, options: .atomic)
            let runID = UUID()

            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh, diagnosticRunID: runID)
            await runtime.viewModel.waitForBootstrapAndForegroundWork()

            let diagnostic = try XCTUnwrap(AutomaticSyncDiagnosticStore(
                fileURL: fixture.root.appendingPathComponent("diagnostics.json")
            ).latestRecord)
            XCTAssertEqual(diagnostic.runID, runID)
            XCTAssertEqual(diagnostic.failure?.stage, .store)
            XCTAssertEqual(try outbox.pendingItems(), retained)
            XCTAssertEqual(try retained.map { try Data(contentsOf: $0.fileURL) },
                           corruptIndex == 0 ? [corrupt, probe] : [probe, corrupt])
            XCTAssertEqual(fixture.recorder.invocationCount, 0)
            XCTAssertEqual(runtime.viewModel.lastAcceptedTransferObservation, previousConfirmation)
            XCTAssertEqual(fixture.declinedBackgroundSchedules, schedulesBeforeAttempt)
            XCTAssertTrue(fixture.readEvents.isEmpty)
            XCTAssertTrue(fixture.quantityReadAnchors.isEmpty)
            XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
            XCTAssertEqual(try fixture.pending(), pending)
        }
        #endif
    }

    private func exerciseRetainedDirectCursor(_ row: AppTestRow, rejectUpload: Bool) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the isolated App test host.")
        #else
        let fixture = try AutomaticStepsFaultFixture()
        row.onCleanup { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, inlineControl: true, eligibleTypeCodes: ["basal_energy"],
            platformBackgroundPayloadDrain: { true }
        )
        row.joinOnCleanup(runtime)
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        let cursorKind = GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy")
        try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
            .saveCursorValue(
                fixture.previousAnchor, receiverBindingID: fixture.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: cursorKind
            )
        let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
            samples: [HealthKitQuantitySampleSummary(
                uuid: UUID(), typeCode: "basal_energy", start: fixture.sampleStart,
                end: fixture.sampleStart.addingTimeInterval(60), value: 7
            )],
            selectedTypeCodes: ["basal_energy"], windowStart: fixture.sampleStart,
            windowEnd: fixture.sampleStart.addingTimeInterval(120),
            generatedAt: fixture.sampleStart.addingTimeInterval(120)
        ))
        let payload = try HealthBridgeBatchEncoder().encode(batch)
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let retainedItems = try outbox.enqueueSequence(
            [payload], receiverIdentity: fixture.receiverBindingID,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: fixture.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: cursorKind,
                cursorValue: fixture.currentAnchor
            )
        )
        let pending = try fixture.admit(["basal_energy"])
        let schedulesBeforeAttempt = fixture.declinedBackgroundSchedules
        if rejectUpload { fixture.recorder.setResponseStatusCode(500) }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        if rejectUpload {
            XCTAssertTrue(fixture.quantityReadAnchors.isEmpty)
            let reopened = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
            XCTAssertEqual(try reopened.cursorValue(
                receiverBindingID: fixture.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: cursorKind
            ), fixture.previousAnchor)
            XCTAssertEqual(try outbox.pendingItems(), retainedItems)
            XCTAssertEqual(try fixture.pending(), pending)
            XCTAssertEqual(fixture.recorder.invocationCount, 1)
            XCTAssertEqual(fixture.declinedBackgroundSchedules, schedulesBeforeAttempt)
        } else {
            XCTAssertEqual(fixture.quantityReadAnchors, [fixture.currentAnchor])
        }
        #endif
    }

    private func exerciseIssue83AutomaticReadOutcome(
        _ row: AppTestRow, eligibleTypeCodes: [String], failRawRead: Bool
    ) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try AutomaticStepsFaultFixture(sampleStart: Date(timeIntervalSince1970: 1_700_000_000))
        row.onCleanup { fixture.cleanUp() }
        fixture.failRawRead = failRawRead
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { true },
            executeQuery: { _ in }, stopQuery: { _ in },
            enableDelivery: { _, _ in }, disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in
                fixture.ownersStarted += 1
                return { fixture.ownersFinished += 1 }
            },
            healthDataAvailable: { true }, backgroundDeliveryCoordinator: coordinator
        )
        let runtime = try await makeStepsFaultRuntime(
            fixture, inlineControl: true, eligibleTypeCodes: eligibleTypeCodes,
            automaticSyncPlatform: platform,
            platformBackgroundPayloadDrain: { fixture.platformDrains += 1; return true }
        )
        // Join the owners before releasing the fixture and restoring the recorder.
        row.onCleanup {
            let foregroundCompletion = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await foregroundCompletion?()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
            XCTAssertEqual(coordinator.activeObserverCount, 0)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
        }
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        let settings = BackgroundSyncSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        )
        XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(runtime.viewModel.automaticSyncSelectedEligibleTypeCodes(), eligibleTypeCodes)
        XCTAssertGreaterThan(fixture.platformDrains, 0, "Bootstrap must use the injected platform drain.")
        XCTAssertTrue(fixture.readEvents.isEmpty)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertNil(settings.lastRun)
        XCTAssertTrue(try fixture.pending().isEmpty)
        let original = try fixture.admit(eligibleTypeCodes)
        // Resume at Steps using the production fairness API, before the later daily lane.
        try settings.recordAttempt(AutomaticReadJob(eligibleTypeCodes[0]), in: eligibleTypeCodes)
        let expectedOrder = ["steps"] + eligibleTypeCodes.filter { $0 != "steps" }
        XCTAssertEqual(settings.automaticSyncTypeCodesInContinuationOrder(eligibleTypeCodes), expectedOrder)
        fixture.inspectBeforeACK(eligible: eligibleTypeCodes, admitted: original, acceptedBefore: 0, opportunity: 1)
        let runID = UUID()

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh, diagnosticRunID: runID)
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(fixture.ownersStarted, 1)
        XCTAssertEqual(fixture.ownersFinished, 1)
        XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor])
        // Basal Energy can finish the first pass while Steps waits for its raw ACK.
        let successfulDailyTypes = eligibleTypeCodes.filter { $0 != "steps" }
            + eligibleTypeCodes.filter { $0 == "steps" && !failRawRead }
        XCTAssertEqual(fixture.dailyRequests, successfulDailyTypes.map { [$0] })
        XCTAssertEqual(fixture.readEvents,
            ["steps.raw", failRawRead ? "steps.raw.failed" : "steps.raw.succeeded"]
                + successfulDailyTypes.flatMap { ["\($0).daily", "\($0).daily.succeeded"] })
        let raw = try fixture.acceptedSamples(kind: "raw_quantity")
        XCTAssertEqual(raw.map(\.typeCode), failRawRead ? [] : ["steps"])
        XCTAssertEqual(raw.map(\.value), failRawRead ? [] : [17])
        let daily = try fixture.acceptedSamples(kind: "daily_aggregate")
        XCTAssertEqual(daily.map(\.typeCode), successfulDailyTypes)
        XCTAssertEqual(daily.map(\.value), successfulDailyTypes.map { $0 == "steps" ? 4_321.0 : 345.0 })
        let acceptedTypes = try fixture.recorder.acceptedPayloads.flatMap {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0).samples.map(\.typeCode)
        }
        XCTAssertEqual(acceptedTypes, (failRawRead ? [] : ["steps"]) + successfulDailyTypes,
            "Anchored raw Steps must be accepted before the reentry projection.")
        let expectedUploads = successfulDailyTypes.count + (failRawRead ? 0 : 1)
        XCTAssertEqual(fixture.recorder.invocationCount, expectedUploads)
        XCTAssertEqual(fixture.recorder.acceptedPayloads.count, expectedUploads)
        XCTAssertEqual(fixture.recorder.responseInspectionCount, expectedUploads)
        XCTAssertEqual(fixture.recorder.payloads, fixture.recorder.acceptedPayloads)
        XCTAssertEqual(try fixture.stepCursor(), failRawRead ? fixture.previousAnchor : fixture.currentAnchor)
        let remaining = failRawRead ? original.filter { $0.key == "steps" } : [:]
        XCTAssertEqual(try fixture.pending(), remaining)
        XCTAssertTrue(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty)

        let diagnostic = try XCTUnwrap(AutomaticSyncDiagnosticStore(
            fileURL: fixture.root.appendingPathComponent("diagnostics.json")
        ).latestRecord)
        XCTAssertEqual(diagnostic.runID, runID)
        XCTAssertEqual(diagnostic.triggerReason, .scheduledRefresh)
        XCTAssertEqual(diagnostic.admissionResult, .accepted)
        XCTAssertEqual(diagnostic.remainingPendingLaneCount, remaining.count)
        let chain = try XCTUnwrap(diagnostic.causalChain)
        XCTAssertEqual(chain.lanes.compactMap(\.typeCode).sorted(), eligibleTypeCodes)
        XCTAssertTrue(chain.lanes.allSatisfy(\.attempted))
        let steps = try XCTUnwrap(chain.lanes.first { $0.typeCode == "steps" })
        XCTAssertEqual(steps.query, failRawRead ? .failed : .records)
        XCTAssertEqual(steps.delivery, failRawRead ? .notRun : .accepted)
        for type in successfulDailyTypes {
            let lane = try XCTUnwrap(chain.lanes.first { $0.typeCode == type })
            XCTAssertEqual(lane.query, .records)
            XCTAssertEqual(lane.delivery, .accepted)
            XCTAssertTrue(lane.pendingItems.isEmpty)
        }
        let lastRun = try XCTUnwrap(settings.lastRun)
        XCTAssertNotNil(lastRun.finishedAt)
        if failRawRead {
            XCTAssertFalse(lastRun.succeeded, "An attempted read failed and its original generation still needs retry.")
            XCTAssertEqual(lastRun.userVisibleSummary, "Last background sync was interrupted.")
            XCTAssertNotEqual(diagnostic.runOutcome, .completed, "A later successful lane cannot make collection all-success.")
        } else {
            XCTAssertTrue(lastRun.succeeded)
            XCTAssertEqual(lastRun.outcome, .completed)
            XCTAssertEqual(diagnostic.runOutcome, .completed)
        }
        #endif
    }

    func testBackgroundEngineUnlockRetriesBlockedBootstrapWithEmptyJournal() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let retried = expectation(description: "Unlock retried bootstrap")
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: [],
            automaticSyncPlatform: AutomaticSyncRuntime.Platform(
                scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
                setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
                healthDataAvailable: { false }
            ),
            platformBackgroundPayloadDrain: {
                fixture.platformDrains += 1
                if fixture.platformDrains == 2 { retried.fulfill() }
                return fixture.platformDrains > 1
            }
        )
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertTrue(try fixture.pending().isEmpty)
        runtime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        await fulfillment(of: [retried], timeout: 2)
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertTrue(try fixture.pending().isEmpty)
        let drains = fixture.platformDrains
        runtime.noteSceneLeftActive()
        runtime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(fixture.platformDrains, drains)
    }

    func testBackgroundEngineUnlockAndForegroundCoalesceAfterLockedRead() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        try await checkProtectedGrantAndInaccessibleReadPreserveTurn()
        #endif
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: ["steps"], platformBackgroundPayloadDrain: { true }
        )
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json"))
        let generation = try fixture.admit(["steps"])
        fixture.databaseLocked = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        XCTAssertEqual(try fixture.pending(), generation)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertEqual(diagnostics.counter(for: .lockedRead)?.count, 1)
        XCTAssertNil(diagnostics.counter(for: .read))
        fixture.databaseLocked = false
        let delegate = HealthBridgeBackgroundURLSessionAppDelegate(applicationRuntime: runtime)
        delegate.applicationProtectedDataDidBecomeAvailable(.shared)
        runtime.runForegroundCatchUpIfNeeded()
        delegate.applicationProtectedDataDidBecomeAvailable(.shared)
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor, fixture.previousAnchor])
        XCTAssertEqual(diagnostics.counter(for: .trigger)?.count, 2)
        XCTAssertEqual(diagnostics.counter(for: .read)?.count, 2)
        try assertStepsFaultCompletion(fixture)
    }

    func testBackgroundEngineUnlockDuringLockedReadRetriesOnceAfterLateError() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: ["steps"], platformBackgroundPayloadDrain: { true }
        )
        let entered = expectation(description: "HealthKit read suspended before lock error")
        let (release, signal) = AsyncStream<Void>.makeStream()
        var attempts = 0
        fixture.beforeRawRead = { [weak fixture] in
            attempts += 1
            fixture?.databaseLocked = attempts == 1
            if attempts == 1 {
                entered.fulfill()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        let pending = try fixture.admit(["steps"])
        // The late error will enter cooldown unless the unlock retry clears it.
        runtime.viewModel.automaticSyncSettingsStore.noteReadFailure(for: ["steps"])
        runtime.runForegroundCatchUpIfNeeded()
        await fulfillment(of: [entered], timeout: 2)
        runtime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        runtime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        runtime.runForegroundCatchUpIfNeeded()
        XCTAssertEqual(try fixture.pending(), pending)
        signal.finish()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(attempts, 2)
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(diagnostics.counter(for: .lockedRead)?.count, 1)
        XCTAssertEqual(diagnostics.counter(for: .trigger)?.count, 2)
        try assertStepsFaultCompletion(fixture)
    }

    private final class SidecarFiles: FileManager, @unchecked Sendable {
        private let lock = NSLock()
        private var protectedFiles = Set<UInt64>()

        override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
            try super.setAttributes(attributes, ofItemAtPath: path)
            if path.hasSuffix("/sleep.json") || path.hasSuffix("/sleep.json.pending"),
               let protection = attributes[.protectionKey] as? FileProtectionType {
                XCTAssertEqual(protection, .complete, "Reopening must not downgrade Sleep protection")
            }
            guard path.hasSuffix(".pending-write"), attributes[.protectionKey] as? FileProtectionType == .complete else { return }
            let staged = try attributesOfItem(atPath: path)
            XCTAssertEqual((staged[.size] as? NSNumber)?.intValue, 0)
            XCTAssertEqual((staged[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual(try URL(fileURLWithPath: path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            let number = try XCTUnwrap(staged[.systemFileNumber] as? NSNumber)
            lock.withLock { _ = protectedFiles.insert(number.uint64Value) }
        }

        func assertProtected(_ url: URL) throws {
            let attributes = try attributesOfItem(atPath: url.path)
            // Simulator does not report a protection class. Verify the inode
            // protected before the first write survived the atomic rename.
            let number = try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
            XCTAssertTrue(lock.withLock { protectedFiles.contains(number.uint64Value) })
            #if !targetEnvironment(simulator)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
            #endif
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
    }

    private func checkScopedEvidence() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        CoreLaneUploadProofStore(userDefaults: defaults).resetAll()
        let lanes = ["steps", "workout", "sleep_analysis", "inhaler_usage", "nike_fuel", "distance_swimming"]
        let sleepURL = base.root.appendingPathComponent("sleep.json")
        let files = SidecarFiles()
        let store = try FileSleepSyncManifestStore(fileURL: sleepURL, fileManager: files, observeCodec: { operation in
            if operation == .decodeManifest { XCTFail("Tier selection must not load committed history") }
        })
        fixture.sleepStore = FaultingSleepManifestStore(base: store, point: .pendingSave)
        let application = try await makeIssue63StreamRuntime(fixture, eligible: lanes, foreground: false)
        let model = application.viewModel
        let installation = try base.installationStore.loadToken()
        func saveSleep(_ generation: String, children: [HealthKitSleepChildSample]) throws {
            try store.saveManifest(.init(receiverSettingsGeneration: generation, historyDepth: .allAvailable,
                historyStartDate: nil, sourceKey: "apple_health.phone." + installation.lowercased(), baselineResetEpoch: 1,
                identityNamespace: UUID(), nextRevisionSequence: 1, anchorCursorValue: base.previousAnchor,
                activeChildSamples: children, publishedSessions: []))
        }
        try saveSleep(model.automaticSyncConnectionGeneration, children: [])
        QuantityObservationStore(userDefaults: defaults).markObserved(typeCodes: lanes)
        let cursors = try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json"))
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        try cursors.savePackedAnchors([
            .init(receiverIdentity: "other", sourceKey: source,
                  cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "nike_fuel"),
                  cursorValue: base.previousAnchor, hasRawRecords: true),
            .init(receiverIdentity: base.receiverBindingID, sourceKey: source,
                  cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "inhaler_usage"),
                  cursorValue: base.previousAnchor)
        ])
        let initial = try await model.provenActivity(lanes)
        XCTAssertTrue(initial.isEmpty)
        let child = HealthKitSleepChildSample(uuid: UUID(), stage: "core", start: base.sampleStart,
                                             end: base.sampleStart.addingTimeInterval(60))
        try saveSleep("other", children: [child])
        let stale = try await model.provenActivity(lanes)
        XCTAssertTrue(stale.isEmpty)
        try saveSleep(model.automaticSyncConnectionGeneration, children: [child])
        let active = try await model.provenActivity(lanes)
        XCTAssertEqual(active, ["sleep_analysis"])
        try files.assertProtected(sleepURL)
        try files.assertProtected(sleepURL.appendingPathExtension("header"))
        let reservation = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: model.automaticSyncConnectionGeneration,
            historyDepth: .allAvailable, historyStartDate: nil)
        let pending = SleepSyncPendingTransition(payload: Data("synthetic".utf8), manifest: reservation,
            receiverBindingID: base.receiverBindingID, connectionGeneration: reservation.receiverSettingsGeneration)
        try store.savePendingTransition(pending)
        try files.assertProtected(sleepURL.appendingPathExtension("pending"))
        _ = try FileSleepSyncManifestStore(fileURL: sleepURL, fileManager: files)
        try files.assertProtected(sleepURL)
        try store.clearPendingTransition(id: pending.id)
        let directory = base.root.appendingPathComponent("legacy")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = #"{"version":3,"nextSequence":2,"entries":[],"projectionIntervals":{"synthetic":{"start":1,"end":2}}}"#
        try Data(legacy.utf8).write(to: directory.appendingPathComponent(".fifo-sequence"))
        _ = try FileOutbox(directory: directory, fileManager: files)
        let migrated = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try files.assertProtected(XCTUnwrap(migrated.first { $0.lastPathComponent.hasPrefix(".projection-intervals-") }))
        fixture.deleteQuantities = true
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        fixture.schedule = { .init(resumed: Set(try queue.pendingItems().map(\.id))) }
        _ = try base.admit(["distance_swimming"])
        await application.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "distance_swimming"))
        XCTAssertEqual(fixture.readOrder, ["distance_swimming"])
        try acceptDirectFiles(base, in: queue)
        let corrected = try await model.provenActivity(lanes)
        XCTAssertEqual(corrected, ["sleep_analysis"])
        XCTAssertEqual(try queue.repairState(binding: base.receiverBindingID,
            connection: model.automaticSyncConnectionGeneration).rawAcknowledged["distance_swimming"], 1)
    }

    private func checkColdBurstPromotion() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let lanes = ["blood_glucose", "inhaler_usage", "nike_fuel"]
        fixture.inactiveTypes = Set(lanes)
        let application = try await makeIssue63StreamRuntime(fixture, eligible: lanes, foreground: false)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        fixture.schedule = { .init(resumed: Set(try queue.pendingItems().map(\.id))) }
        func burst() async throws {
            fixture.readOrder.removeAll()
            _ = try fixture.base.admit(lanes)
            await application.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: lanes))
        }
        try await burst()
        XCTAssertEqual(fixture.readOrder, lanes)
        XCTAssertTrue(fixture.inactiveReads.isEmpty)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        fixture.inactiveTypes.remove("blood_glucose")
        try await burst()
        XCTAssertEqual(fixture.readOrder, lanes)
        let first = try XCTUnwrap(queue.pendingItems().first)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: first.fileURL))
        XCTAssertEqual(batch.samples.map(\.typeCode), ["blood_glucose"])
        let cursors = try FileSyncCursorStore(fileURL: fixture.base.root.appendingPathComponent("cursors.json"))
        func proof(_ type: String) throws -> String? {
            try cursors.cursorValue(receiverBindingID: fixture.base.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: "acknowledged_raw." + GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type))
        }
        XCTAssertNil(try proof("blood_glucose"))
        let settings = application.viewModel.automaticSyncSettingsStore
        try settings.recordAttempt(AutomaticReadJob("blood_glucose"), in: lanes)
        try acceptDirectFiles(fixture.base, in: queue)
        XCTAssertNotNil(try proof("blood_glucose"))
        XCTAssertNil(try proof("inhaler_usage"))
        XCTAssertNil(try proof("nike_fuel"))
        try await burst()
        XCTAssertEqual(fixture.readOrder.first, "blood_glucose")
        XCTAssertTrue(fixture.inactiveReads.isEmpty)
    }

    func testBackgroundEngineColdBurstPromotesOnACKAndOnlyDiscoversIdleTypesOnLaunch() async throws {
        try await checkScopedEvidence()
        try await checkColdBurstPromotion()
        try await exerciseProbeBackpressure()
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, inlineControl: true, eligibleTypeCodes: ["steps", "weight"], platformBackgroundPayloadDrain: { true }
        )
        let store = runtime.viewModel.automaticSyncSettingsStore
        store.noteSuccessfulCheck(for: ["weight"], now: Date().addingTimeInterval(-4000))
        for _ in 0..<2 {
            _ = try fixture.admit(["steps"])
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
            XCTAssertTrue(try fixture.pending().isEmpty)
        }
        XCTAssertTrue(fixture.quantityReadAnchors.isEmpty)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(fixture.quantityReadAnchors.count, 1)
        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor, fixture.currentAnchor])
        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").count, 1)
    }

    private func exerciseProbeBackpressure() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: ["steps", "weight"], platformBackgroundPayloadDrain: { true }
        )
        let store = runtime.viewModel.automaticSyncSettingsStore
        try store.reconcile(["weight"])
        try store.markPendingObserverTypeCodes(["steps"])
        XCTAssertEqual(try fixture.pending().keys.sorted(), ["steps", "weight"])
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let independent = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: Date()))
        _ = try outbox.enqueueSequence(Array(repeating: independent, count: 8), receiverIdentity: fixture.receiverBindingID)
        fixture.acceptBackgroundHandoff = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        XCTAssertTrue(fixture.rawAnchors.isEmpty)
        XCTAssertTrue(fixture.quantityReadAnchors.isEmpty)
        XCTAssertNotNil(try fixture.pending()["weight"])
        XCTAssertNotNil(try fixture.pending()["steps"])
        XCTAssertEqual(try outbox.pendingItems().count, 8)
        fixture.acceptBackgroundHandoff = false
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(fixture.quantityReadAnchors.count, 1)
        XCTAssertTrue(try fixture.pending().isEmpty)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testBackgroundEngineHandsOffFIFOHeadBeforeSecondLaneAndWaitsForACK() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: ["steps", "weight"], platformBackgroundPayloadDrain: { true }
        )
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        _ = try fixture.admit(["steps", "weight"])
        fixture.beforeBackgroundSchedule = {
            if fixture.startedIDs.isEmpty { XCTAssertTrue(fixture.quantityReadAnchors.isEmpty) }
            XCTAssertEqual(try? fixture.stepCursor(), fixture.previousAnchor)
        }
        defer { fixture.beforeBackgroundSchedule = nil }
        fixture.acceptBackgroundHandoff = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "weight"))
        XCTAssertEqual(fixture.quantityReadAnchors.count, 1)
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
        let reopened = try FileOutbox(directory: outbox.directoryURL)
        let head = try XCTUnwrap(reopened.pendingItems().first)
        XCTAssertEqual(fixture.startedIDs.first, head.id)
        XCTAssertEqual(fixture.startedIDs.count, Set(fixture.startedIDs).count)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertEqual(try fixture.pending()["steps"], 1)

        // A later owner drains the original bytes before reading beyond the checkpoint.
        let payload = try Data(contentsOf: head.fileURL)
        fixture.acceptBackgroundHandoff = false
        fixture.beforeBackgroundSchedule = nil
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(fixture.recorder.acceptedPayloads.first, payload)
        try assertStepsFaultCompletion(fixture)
    }

    func testBackgroundEngineAnchoredStepsHandoffQueuesDailyAndRetiresOnlyAfterBothACKs() async throws {
        for (newerObserver, paged) in [(false, false), (true, false), (false, true)] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            fixture.oversizedRawSteps = paged
            let runtime = try await makeStepsFaultRuntime(
                fixture, eligibleTypeCodes: ["steps"], platformBackgroundPayloadDrain: { true }
            )
            let pending = try fixture.admit(["steps"])
            fixture.acceptBackgroundHandoff = true
            var handoffs = 0
            fixture.beforeBackgroundSchedule = { [weak fixture] in
                handoffs += 1
                XCTAssertEqual(fixture?.dailyRequests, handoffs == 1 ? [] : [["steps"]])
            }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))

            // Reopen the journal as a URLSession callback would, without another HealthKit wake.
            let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
            let items = try outbox.pendingItems()
            let batches = try items.map {
                try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL))
            }
            XCTAssertEqual(handoffs, 1)
            XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor])
            XCTAssertTrue(fixture.dailyRequests.isEmpty)
            XCTAssertEqual(batches.flatMap(\.samples).compactMap { $0.metadata["sample_kind"] },
                           Array(repeating: "raw_quantity", count: paged ? 2 : 1))
            XCTAssertFalse(try outbox.hasPendingGenerationRetirements(pending))
            XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
            XCTAssertTrue(fixture.recorder.payloads.isEmpty)

            let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: outbox, cursorStore: try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json")),
                proofStore: CoreLaneUploadProofStore(userDefaults: defaults),
                pendingGenerationStore: BackgroundSyncSettingsStore(userDefaults: defaults)
            )
            if paged {
                XCTAssertEqual(items.count, 2)
                XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(
                    itemID: XCTUnwrap(items.first).id, receiverBindingID: fixture.receiverBindingID
                ))
                XCTAssertTrue(try fixture.stepCursor() == fixture.previousAnchor)
                XCTAssertEqual(try fixture.pending(), pending)
            }
            let raw = try XCTUnwrap(outbox.pendingItems().first)
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
                itemID: raw.id, receiverBindingID: fixture.receiverBindingID
            ))
            XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
            XCTAssertEqual(try fixture.pending(), pending)
            XCTAssertTrue(try outbox.pendingItems().isEmpty)
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(fixture.dailyRequests, [["steps"]])
            XCTAssertGreaterThanOrEqual(handoffs, 2)
            XCTAssertEqual(try outbox.pendingItems().count, 1)
            XCTAssertTrue(try outbox.hasPendingGenerationRetirements(pending))
            let daily = try XCTUnwrap(outbox.pendingItems().first)
            let expected = newerObserver ? try fixture.admit(["steps"]) : [:]
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
                itemID: daily.id, receiverBindingID: fixture.receiverBindingID
            ))
            XCTAssertEqual(try fixture.pending(), expected)
            XCTAssertTrue(try outbox.pendingItems().isEmpty)
        }
    }

    func testBackgroundEngineExpirationLeavesPublishedHeadAndLaterGenerationDurable() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        var expire: AutomaticSyncEngine.CancelOwner?
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { cancel in
                expire = cancel
                return {}
            },
            healthDataAvailable: { false }
        )
        let runtime = try await makeStepsFaultRuntime(
            fixture, eligibleTypeCodes: ["steps", "weight"], automaticSyncPlatform: platform,
            platformBackgroundPayloadDrain: { true }
        )
        let pending = try fixture.admit(["steps", "weight"])
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        var published: String?
        fixture.beforeBackgroundSchedule = { published = try? outbox.pendingItems().first?.id }
        fixture.acceptBackgroundHandoff = true
        fixture.beforeQuantityRead = {
            XCTAssertNotNil(published)
            expire?()
            throw CancellationError()
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(diagnostics.counter(for: .expiration)?.count, 1)
        XCTAssertEqual(try fixture.pending(), pending)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertEqual(try outbox.pendingItems().first?.id, try XCTUnwrap(published))
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
        XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
    }

    func testBackgroundEngineCompletionFollowsReplacementBarrierAndRequiresDurability() async {
        for persisted in [false, true] {
            let barriers = BackgroundURLSessionOutboxUploader.CollectionBarriers()
            let first = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            let next = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            barriers.active[1] = first
            let entered = expectation(description: "Completion reached the first collector")
            let premature = expectation(description: "Completion escaped the second collector")
            premature.isInverted = true
            let released = MainActorBox(false)
            var finalizations = 0
            let waiter = Task { @MainActor in
                entered.fulfill()
                let outcome = await barriers.finalize(taskID: 1, completionMetadataPersisted: persisted) {
                    finalizations += 1
                    return .retired
                }
                if !released.value { premature.fulfill() }
                return outcome
            }
            await fulfillment(of: [entered], timeout: 1)
            first.release()
            barriers.active[1] = next
            await fulfillment(of: [premature], timeout: 0.1)
            XCTAssertTrue(barriers.active[1] === next)
            XCTAssertEqual(finalizations, 0)
            released.value = true
            next.release()
            let outcome = await waiter.value
            XCTAssertEqual(outcome, persisted ? .retired : nil)
            XCTAssertEqual(finalizations, persisted ? 1 : 0)
            XCTAssertNil(barriers.active[1])
        }
    }

    func testThreeIndependentUploadsReportFailureBeforeCollectionRelease() async throws {
        try await exerciseThreeLeases(finishWake: false)
        try await checkBackgroundSettlement(.journalFailure)
        try await checkBackgroundSettlement(.rejected)
        try await checkBackgroundSettlement(.rejectedWithError)
    }

    func testFinishedWakeIgnoresTwoLiveLeasesAndStaleEnumeration() async throws {
        try await exerciseThreeLeases(finishWake: true)
        try await checkBackgroundSettlement(.lateFinish)
    }

    func testRecoveredRemovalRefillsOneSlotWhileTwoRemainLeased() async throws {
        for finishFirst in [false, true] {
            try await exerciseThreeLeases(finishWake: finishFirst, refill: true)
            try await exerciseThreeLeases(finishWake: finishFirst, refill: true, rejectDisconnect: true)
        }
        try await checkBackgroundSettlement(.refill)
        try await checkBackgroundSettlement(.deferredRefill)
        try await checkBackgroundSettlement(.cancelDeferredRefill)
        try await checkBackgroundSettlement(.closeAdmission)
        try await checkBackgroundSettlement(.cancelRefill)
    }

    private enum BackgroundSettlement {
        case refill, deferredRefill, cancelDeferredRefill, journalFailure
        case rejected, rejectedWithError, lateFinish, closeAdmission, cancelRefill
    }

    private func checkBackgroundSettlement(_ scenario: BackgroundSettlement) async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(fixture, platformBackgroundPayloadDrain: { true })
        let model = runtime.viewModel
        let settings = fixture.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName)))
        let generation = settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let owners = try FileBackgroundUploadTaskOwnershipStore(fileURL: fixture.root.appendingPathComponent("tasks"))
        if scenario == .journalFailure { owners.completionWriteProbe = { _ in throw CocoaError(.fileWriteUnknown) } }
        var deadlines: [BackgroundURLSessionOutboxUploader.CollectionBarrier] = []
        let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: settings, taskOwnershipStore: owners) { delay in
            XCTAssertEqual(delay, .seconds(3))
            let deadline = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            deadlines.append(deadline)
            // Ignore cancellation to model an expiry already queued on the main actor.
            await deadline.wait()
        }
        defer { deadlines.forEach { $0.release() } }
        uploader.testConfiguration = .ephemeral
        uploader.testConfiguration?.protocolClasses = [PayloadFenceURLProtocol.self]
        uploader.setAutomaticContinuationAdmissionOpen(true)
        model.observeBackgroundUploads(uploader)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let now = Date()
        let suspendRefill = scenario == .closeAdmission || scenario == .cancelRefill
        let rejected = scenario == .rejected || scenario == .rejectedWithError
        // Only the first upload can start before the barrier is released.
        for _ in 0..<(suspendRefill || rejected ? 1 : 2) {
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(typeCode: "steps", samples: [.init(uuid: UUID(), typeCode: "steps", start: now, end: now, value: 1)],
                               deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
            ).first)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            _ = try queue.enqueueSequence([HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, direct: ledger)
        }
        let responses = ResponseBarrier()
        defer { responses.release() }
        let started = expectation(description: "First upload started")
        fixture.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            started.fulfill()
            return true
        }
        let scheduled = try await uploader.schedulePendingUploads(
            outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
            bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding,
            collectionBarrier: barrier
        )
        XCTAssertEqual(scheduled.resumed.count, 1)
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(model.syncPresentation.title, "Sending queued uploads")
        if rejected { fixture.recorder.setResponseStatusCode(400) }
        if suspendRefill {
            // Hold the refill's capability response independently of the upload.
            fixture.recorder.setCapabilitySupport(true)
            uploader.testCapabilitySession = try XCTUnwrap(fixture.sessions.first)
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
                samples: [.init(uuid: UUID(), typeCode: "dietary_protein", start: now, end: now, value: 1)],
                selectedTypeCodes: ["dietary_protein"], windowStart: now, windowEnd: now
            ))
            _ = try queue.enqueue(HealthBridgeBatchEncoder().encode(batch), receiverIdentity: binding)
        }
        let refresh = uploader.flightChanged
        var titles: [String] = []
        uploader.flightChanged = { generation in
            refresh?(generation)
            titles.append(model.syncPresentation.title)
        }
        defer { uploader.flightChanged = nil }
        func waitForActivity(_ condition: @escaping @MainActor @Sendable () -> Bool) async {
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { condition() }
            }, object: nil)
            await fulfillment(of: [changed], timeout: 10)
        }

        let capabilityHeld = suspendRefill ? expectation(description: "Capability response parked") : nil
        fixture.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            capabilityHeld?.fulfill()
            return true
        }
        responses.resumeOne()
        await waitForActivity { model.backgroundInFlightCount == 0 }
        XCTAssertEqual(model.syncPresentation.title, "Updating upload queue")
        XCTAssertFalse(titles.contains("Waiting to send"))
        XCTAssertFalse(model.syncPresentationIsActive)
        XCTAssertFalse(uploader.uploadActivity(binding: binding, generation: "other").settling)
        if scenario == .rejectedWithError { model.noteDirectHold(.credentials) }
        let expectedHold: FileOutbox.DirectHold = scenario == .rejectedWithError ? .credentials : .rejected
        func checkRejection() {
            XCTAssertEqual(model.backgroundInFlightCount, 0)
            XCTAssertEqual(model.syncPresentation.phase, .needsAttention)
            XCTAssertEqual(model.syncPresentation.tone, .error)
            XCTAssertEqual(model.activityStatusDetail, expectedHold.correctiveAction)
            XCTAssertEqual(model.displayStatusMessage, expectedHold.correctiveAction)
        }
        let waitForEvents = rejected || [.deferredRefill, .cancelDeferredRefill, .lateFinish].contains(scenario)
        if waitForEvents {
            uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {}
        }
        barrier.release()
        if waitForEvents {
            await waitForActivity { !deadlines.isEmpty }
            if rejected {
                XCTAssertEqual(try queue.directHold(queue.pendingItems(), generation: generation), .rejected)
                checkRejection()
            } else {
                XCTAssertEqual(model.syncPresentation.title, "Updating upload queue")
            }
            if scenario == .lateFinish {
                let firstExpiry = try XCTUnwrap(uploader.refillExpiry)
                // Register a second wake before the first wake's refill can run.
                uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
                uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {}
                await waitForActivity { deadlines.count == 2 }
                let secondExpiry = try XCTUnwrap(uploader.refillExpiry)
                let first = try XCTUnwrap(deadlines.first)
                let second = try XCTUnwrap(deadlines.dropFirst().first)
                XCTAssertTrue(firstExpiry.isCancelled)
                first.release()
                await firstExpiry.value
                XCTAssertEqual(model.syncPresentation.title, "Updating upload queue")
                XCTAssertTrue(uploader.uploadActivity(binding: binding, generation: generation).settling)
                second.release()
                await secondExpiry.value
                XCTAssertEqual(model.syncPresentation.title, "Waiting to send")
                XCTAssertTrue(uploader.refillAfterEvents)
                XCTAssertFalse(uploader.uploadActivity(binding: binding, generation: generation).settling)
            }
            if scenario == .cancelDeferredRefill { uploader.setAutomaticContinuationAdmissionOpen(false) }
            uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        }
        if let capabilityHeld {
            await fulfillment(of: [capabilityHeld], timeout: 10)
            XCTAssertEqual(fixture.recorder.capabilityRequestCount, 1)
            fixture.recorder.setHeldResponseHandler { responses.hold($0) }
            XCTAssertEqual(model.syncPresentation.title, "Updating upload queue")
            if scenario == .closeAdmission {
                uploader.setAutomaticContinuationAdmissionOpen(false)
                XCTAssertEqual(model.syncPresentation.title, "Waiting to send")
                uploader.setAutomaticContinuationAdmissionOpen(true)
            } else {
                let cancellation = await uploader.cancelPendingUploads()
                XCTAssertTrue(cancellation.fullyFinalized)
            }
            XCTAssertFalse(uploader.uploadActivity(binding: binding, generation: generation).settling)
            XCTAssertEqual(model.syncPresentation.title, "Waiting to send")
            XCTAssertTrue(responses.resumeOne())
        }
        if suspendRefill || [.refill, .deferredRefill, .lateFinish].contains(scenario) {
            await waitForActivity { model.backgroundInFlightCount == 1 }
            XCTAssertEqual(model.syncPresentation.title, "Sending queued uploads")
            responses.release()
        }
        await waitForActivity {
            model.backgroundInFlightCount == 0 && !uploader.uploadActivity(binding: binding, generation: generation).settling
        }
        if rejected {
            XCTAssertTrue(try owners.records().isEmpty)
            XCTAssertEqual(model.pendingOutboxCount, 1)
            checkRejection()
        } else if scenario == .journalFailure || scenario == .cancelDeferredRefill {
            XCTAssertEqual(try owners.records().count, scenario == .journalFailure ? 1 : 0)
            XCTAssertEqual(model.pendingOutboxCount, scenario == .journalFailure ? 2 : 1)
            XCTAssertEqual(model.syncPresentation.title, "Waiting to send")
        } else {
            if !suspendRefill, scenario != .lateFinish {
                XCTAssertFalse(titles.contains("Waiting to send"), "\(titles)")
            }
            XCTAssertEqual(model.syncPresentation.phase, .ready)
            XCTAssertTrue(try queue.pendingItems().isEmpty)
        }
        #endif
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    @MainActor
    private final class LiveUploads {
        let base: AutomaticStepsFaultFixture
        let queue: FileOutbox
        let settings: ReceiverSettingsStore
        let owners: FileBackgroundUploadTaskOwnershipStore
        let uploader: BackgroundURLSessionOutboxUploader
        let generation: String
        let binding: String

        init(_ base: AutomaticStepsFaultFixture, ownerFiles: FileManager = .default,
             waitForExpiry: (@MainActor @Sendable (Duration) async throws -> Void)? = nil) throws {
            self.base = base
            settings = base.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: base.suiteName)))
            generation = settings.receiverSettingsGenerationToken
            binding = base.receiverBindingID
            queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
            owners = try FileBackgroundUploadTaskOwnershipStore(fileURL: base.root.appendingPathComponent("tasks"), fileManager: ownerFiles)
            if let waitForExpiry {
                uploader = BackgroundURLSessionOutboxUploader(
                    receiverSettingsStore: settings, taskOwnershipStore: owners, waitForRefillExpiry: waitForExpiry
                )
            } else {
                uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: settings, taskOwnershipStore: owners)
            }
            uploader.testConfiguration = .ephemeral
            uploader.testConfiguration?.protocolClasses = [PayloadFenceURLProtocol.self]
            PayloadFenceURLProtocol.networkRecorder = base.recorder
        }

        func enqueue(_ type: String) throws -> FileOutboxItem {
            let now = Date()
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(typeCode: type, samples: [.init(uuid: UUID(), typeCode: type, start: now, end: now, value: 1)],
                               deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
            ).first)
            let ledger = try NutritionCompatibility.isNutrition(type) ? nil
                : DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            return try XCTUnwrap(queue.enqueueSequence(
                [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, direct: ledger
            ).first)
        }

        func coldTask(_ item: FileOutboxItem, owned: Bool = true, url: URL? = nil) throws -> URLSessionUploadTask {
            let plan = try XCTUnwrap(BackgroundOutboxUploadPlanner.plan(
                pendingItems: [item], receiverURL: url ?? XCTUnwrap(URL(string: settings.receiverURLString)),
                bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding,
                alreadyScheduledItemIDs: []
            ).first)
            let task = uploader.restoredTaskForTesting(plan)
            if owned {
                try owners.begin(.init(taskID: task.taskIdentifier, itemID: item.id, receiverGeneration: generation,
                                       receiverBindingID: binding, expectation: ReceiverBatchExpectation(payload: Data(contentsOf: item.fileURL))))
            }
            return task
        }

        func recover() async {
            _ = try? await uploader.schedulePendingUploads(
                outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
                bearerToken: settings.loadBearerToken(), receiverGeneration: generation,
                receiverBindingID: binding, isUploadAllowed: { false }
            )
        }

        func schedule(_ barrier: BackgroundURLSessionOutboxUploader.CollectionBarrier) async throws -> DirectUploadPublication {
            try await uploader.schedulePendingUploads(
                outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
                bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding,
                collectionBarrier: barrier
            )
        }
    }

    private func waitForJournal(_ live: LiveUploads, settled: Bool) async {
        let ready = expectation(description: settled ? "Callback settled" : "Response journaled")
        let prior = live.uploader.flightChanged
        let observe = {
            let activity = live.uploader.uploadActivity(binding: live.binding, generation: live.generation)
            if settled ? !activity.settling && activity.inFlight == 0
                : (try? live.owners.records().first?.completion) != nil {
                live.uploader.flightChanged = prior
                ready.fulfill()
            }
        }
        live.uploader.flightChanged = { generation in prior?(generation); observe() }
        observe()
        await fulfillment(of: [ready], timeout: 8)
        live.uploader.flightChanged = prior
    }

    private func journalLegacyAcceptance(
        _ item: FileOutboxItem, owners: FileBackgroundUploadTaskOwnershipStore, binding: String, generation: String
    ) throws {
        let bytes = Data(#"{"statusCode":202,"hadTransportError":false,"countsMatched":true}"#.utf8)
        // A fresh session can allocate the first task identifier again.
        try owners.begin(.init(
            taskID: 1, itemID: item.id, receiverGeneration: generation, receiverBindingID: binding,
            completion: JSONDecoder().decode(BackgroundUploadTaskCompletion.self, from: bytes)
        ))
    }

    func testRoundFivePayloadlessLegacySleepReceiptBlocksRecreationAcrossSyncs() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let generation = fixture.settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: .init(addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil
        ))
        let bytes = try HealthBridgeBatchEncoder().encode(transition.batch)
        let item = try fixture.outbox.enqueue(bytes, receiverIdentity: binding)
        let pending = SleepSyncPendingTransition(payload: bytes, manifest: transition.manifest,
            receiverBindingID: binding, connectionGeneration: generation, outboxItemID: item.id)
        let sleep = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep-sync-manifest-v1.json"))
        try sleep.saveManifest(fixture.initialManifest)
        try sleep.savePendingTransition(pending)
        let path = fixture.root.appendingPathComponent("tasks")
        try journalLegacyAcceptance(item, owners: FileBackgroundUploadTaskOwnershipStore(fileURL: path),
                                    binding: binding, generation: generation)
        try FileManager.default.removeItem(at: item.fileURL)
        let queue = try FileOutbox(directory: fixture.outbox.directoryURL)
        let owners = try FileBackgroundUploadTaskOwnershipStore(fileURL: path)
        let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: fixture.settings, taskOwnershipStore: owners)
        uploader.testConfiguration = .ephemeral
        uploader.testConfiguration?.protocolClasses = [PayloadFenceURLProtocol.self]
        _ = try? await uploader.schedulePendingUploads(
            outbox: queue, receiverURL: XCTUnwrap(URL(string: fixture.settings.receiverURLString)),
            bearerToken: fixture.settings.loadBearerToken(), receiverGeneration: generation,
            receiverBindingID: binding, isUploadAllowed: { false }
        )
        XCTAssertEqual(try owners.records().map(\.itemID), [item.id])
        var attempts = 0
        let runtime = try await makeIssue96CodecRuntime(fixture, store: sleep, outbox: queue, beforeBootstrap: { vm in
            vm.observeBackgroundUploads(uploader)
            vm.observeSleepEnqueueAttemptForTesting = { attempts += 1 }
        })
        for _ in 0..<2 {
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertEqual(try owners.records().map(\.itemID), [item.id])
            XCTAssertEqual(attempts, 0)
            XCTAssertTrue(fixture.recorder.payloads.isEmpty)
            XCTAssertTrue(try queue.pendingItems().isEmpty)
            XCTAssertEqual(try sleep.loadPendingTransition(), pending)
            XCTAssertEqual(try sleep.loadManifest(), fixture.initialManifest)
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
            XCTAssertNil(runtime.viewModel.lastAcceptedTransferObservation)
        }
    }

    func testRoundFiveColdLegacyHoldAllowsOnlyIndependentDirectUploads() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let held = try live.enqueue("heart_rate")
        let dependent = try live.enqueue("heart_rate")
        let independent = try live.enqueue("weight")
        let expected = try Data(contentsOf: independent.fileURL)
        try journalLegacyAcceptance(held, owners: live.owners, binding: live.binding, generation: live.generation)
        let cold = try LiveUploads(base)
        await cold.recover()
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, cold: true)
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(cold.uploader)
        vm.directApplicationState = { (false, 0) }
        await vm.bootstrap()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(vm.automaticSyncRuntimeIsReady, vm.statusMessage)
        XCTAssertEqual(vm.backgroundInFlightCount, 0)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        let result = try await cold.schedule(barrier)
        barrier.release()
        await waitForJournal(cold, settled: true)
        XCTAssertEqual(result.resumed, [independent.id])
        XCTAssertEqual(base.recorder.payloads, [expected])
        XCTAssertEqual(try cold.queue.pendingItems(), [held, dependent])
        let manual = try cold.enqueue("respiratory_rate")
        let manualBytes = try Data(contentsOf: manual.fileURL)
        vm.directApplicationState = { (true, 30) }
        var entered = false
        _ = await vm.performManualSyncOpportunity { entered = true; return true }
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(entered)
        XCTAssertEqual(base.recorder.payloads, [expected, manualBytes])
        XCTAssertEqual(try cold.queue.pendingItems(), [held, dependent])
        XCTAssertEqual(try cold.owners.records().map(\.itemID), [held.id])
        XCTAssertFalse(vm.hasQueuedDirectUploads)
        XCTAssertTrue(vm.acceptedFinalizationRecoveryMessage?.contains("Reset Private Sync State") == true)
        guard case .rejected(let message, _, true) = await vm.disconnectReceiver() else {
            return XCTFail("The held receipt must block disconnect")
        }
        XCTAssertTrue(message.contains("Recovery"))
        XCTAssertFalse(message.contains("tap Sync Now"))
    }

    func testManualObserverPreservesHeldTypeAndDrainsLaterWeight() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let live = try LiveUploads(base)
        let held = try live.enqueue("heart_rate")
        try journalLegacyAcceptance(held, owners: live.owners, binding: live.binding, generation: live.generation)
        await live.recover()
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        vm.directApplicationState = { (true, 30) }
        XCTAssertTrue(vm.automaticSyncRuntimeIsReady)
        let pending = try base.admit(["heart_rate"])
        await runtime.automaticSyncRuntime.runManualSync()
        XCTAssertTrue(fixture.readOrder.isEmpty)
        XCTAssertEqual(try live.queue.pendingItems(), [held])
        let weight = try live.enqueue("weight")
        let bytes = try Data(contentsOf: weight.fileURL)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        await runtime.automaticSyncRuntime.runManualSync()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(fixture.readOrder.isEmpty)
        XCTAssertEqual(try base.pending(), pending)
        XCTAssertEqual(base.recorder.payloads, [bytes])
        XCTAssertEqual(try live.queue.pendingItems(), [held])
        XCTAssertEqual(try live.owners.records().map(\.itemID), [held.id])
    }

    func testManualHoldSurvivesPostDrainStatusFailure() async throws {
        try await checkPostDrainHold(failLedger: false)
        try await checkPostDrainHold(failLedger: true)
    }

    private func checkPostDrainHold(failLedger: Bool) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["steps"], foreground: false)
        let live = try LiveUploads(base)
        let held = try live.enqueue("steps")
        try journalLegacyAcceptance(held, owners: live.owners, binding: live.binding, generation: live.generation)
        await live.recover()
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        vm.directApplicationState = { (true, 30) }
        if failLedger {
            vm.requestBackgroundSyncEnabled(false)
            await vm.waitForAutomaticSyncDisableCleanup()
        }
        XCTAssertEqual(vm.backgroundSyncEnabled, !failLedger)
        let pending = try failLedger ? base.pending() : base.admit(["steps"])
        var authorized: [String] = []
        fixture.authorize = { [weak vm] types in
            authorized.append(contentsOf: types)
            if types != ["steps"] { vm?.noteSceneLeftActive() }
        }
        let ledger = base.root.appendingPathComponent("tasks")
        let saved = try Data(contentsOf: ledger)
        var injected = false
        let observation = vm.$activityLogMessages.sink { _ in
            guard !injected, vm.statusMessage.hasPrefix("Nothing was sent.") else { return }
            injected = true
            if failLedger {
                // Make just this synchronous status read undecodable.
                do {
                    try Data().write(to: ledger)
                    live.uploader.flightChanged?(live.uploader.refillGeneration)
                    try saved.write(to: ledger)
                } catch { XCTFail("Could not inject the ledger fault") }
                return
            }
            // A status refresh reads the generation first, then the binding.
            base.tokenStore.failSecondLoad = true
            live.uploader.flightChanged?(live.uploader.refillGeneration)
            XCTAssertFalse(base.tokenStore.failSecondLoad)
            XCTAssertFalse(base.tokenStore.failNextLoad)
        }
        defer { observation.cancel() }
        await runtime.automaticSyncRuntime.runManualSync()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(injected, vm.statusMessage)
        XCTAssertTrue(authorized.isEmpty)
        XCTAssertTrue(base.rawReadStarts.isEmpty)
        XCTAssertTrue(base.dailyRequests.isEmpty)
        XCTAssertEqual(try base.pending(), pending)
        XCTAssertEqual(try base.stepCursor(), base.previousAnchor)
        XCTAssertEqual(try live.queue.pendingItems(), [held])
        XCTAssertEqual(try live.owners.records().map(\.itemID), [held.id])
        XCTAssertTrue(base.recorder.payloads.isEmpty)
    }

    func testHeldNutritionReceiptAllowsIndependentManualRetry() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        fixture.preparedOutbox = live.queue
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false)
        let nutrition = try live.enqueue("dietary_protein")
        try journalLegacyAcceptance(nutrition, owners: live.owners, binding: live.binding, generation: live.generation)
        let heart = try live.enqueue("heart_rate")
        let bytes = try Data(contentsOf: heart.fileURL)
        base.recorder.setCapabilitySupport(false)
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        vm.directApplicationState = { (true, 30) }
        XCTAssertEqual(vm.directProcessingWork, .pending)
        try await live.queue.prepareNutritionCompatibility()
        XCTAssertEqual(vm.directProcessingWork, .pending)
        vm.requestBackgroundSyncEnabled(false)
        await vm.waitForAutomaticSyncDisableCleanup()
        XCTAssertFalse(vm.backgroundSyncEnabled)
        for _ in 0..<2 {
            await runtime.automaticSyncRuntime.runManualSync()
            XCTAssertEqual(base.recorder.payloads, [bytes])
            XCTAssertEqual(try live.queue.pendingItems(), [nutrition])
            XCTAssertEqual(try live.owners.records().map(\.itemID), [nutrition.id])
        }
        XCTAssertGreaterThan(base.recorder.capabilityRequestCount, 0)
    }

    func testDisconnectCompletesWakeWithoutDeferredRefill() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
        let deferred = expectation(description: "First acceptance waits for finish events")
        let expiry = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { expiry.release() }
        let live = try LiveUploads(base) { _ in
            deferred.fulfill()
            await expiry.wait()
        }
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        _ = try live.enqueue("heart_rate")
        _ = try live.enqueue("weight")
        let responses = ResponseBarrier()
        defer { responses.release() }
        let started = expectation(description: "Both requests started")
        started.expectedFulfillmentCount = 2
        base.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            started.fulfill()
            return true
        }
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let scheduled = try await live.schedule(barrier)
        XCTAssertEqual(scheduled.resumed.count, 2)
        await fulfillment(of: [started], timeout: 8)
        let finished = expectation(description: "iOS receives one completion")
        finished.assertForOverFulfill = true
        live.uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {
            finished.fulfill()
        }
        barrier.release()
        XCTAssertTrue(responses.resumeOne())
        await fulfillment(of: [deferred], timeout: 8)
        XCTAssertTrue(live.uploader.refillAfterEvents)
        base.tokenStore.locked = true
        responses.release()
        await waitForJournal(live, settled: true)
        XCTAssertEqual(try live.owners.records().first?.completion?.isAcceptedResponse, true)
        live.uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        base.tokenStore.locked = false
        let other = try live.enqueue("respiratory_rate")
        guard case .rejected(_, 1, true) = await vm.disconnectReceiver() else {
            return XCTFail("The independent file must block disconnect")
        }
        await fulfillment(of: [finished], timeout: 8)
        await waitForJournal(live, settled: true)
        XCTAssertFalse(live.uploader.refillAfterEvents)
        XCTAssertNil(live.uploader.refillExpiry)
        XCTAssertTrue(live.uploader.automaticContinuationAdmissionIsOpen)
        XCTAssertTrue(try live.owners.records().isEmpty)
        XCTAssertEqual(try live.queue.pendingItems(), [other])
        XCTAssertEqual(base.recorder.payloads.count, 2)
    }

    func testDelayedOwnerConfirmationCannotRefillAfterDisconnect() async throws {
        for replay in [false, true] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
            let files = OwnerRemovalFault()
            let live = try LiveUploads(base, ownerFiles: files)
            let vm = runtime.viewModel
            vm.observeBackgroundUploads(live.uploader)
            live.uploader.setAutomaticContinuationAdmissionOpen(true)
            let item = try live.enqueue("heart_rate")
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            defer { barrier.release() }
            let result = try await live.schedule(barrier)
            XCTAssertEqual(result.resumed, [item.id])
            await waitForJournal(live, settled: false)
            let finished = expectation(description: "Delayed removal completes the wake exactly once")
            finished.assertForOverFulfill = true
            live.uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {
                finished.fulfill()
            }
            live.uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
            if replay {
                base.tokenStore.locked = true
                barrier.release()
                await waitForJournal(live, settled: true)
                base.tokenStore.locked = false
            }
            files.deferUnlink = true
            let blocked = expectation(description: "Removal awaits a later ledger read")
            let prior = live.uploader.flightChanged
            live.uploader.flightChanged = { generation in
                prior?(generation)
                if files.unlinkDeferred {
                    live.uploader.flightChanged = prior
                    blocked.fulfill()
                }
            }
            if replay { await live.uploader.recoverPersistedTaskCompletions() } else { barrier.release() }
            await fulfillment(of: [blocked], timeout: 8)
            XCTAssertTrue(try live.queue.pendingItems().isEmpty)
            let other = try live.enqueue("weight")
            guard case .rejected(_, 1, true) = await vm.disconnectReceiver() else {
                return XCTFail("The pending removal must reject disconnect")
            }
            XCTAssertTrue(files.deferUnlink)
            files.deferUnlink = false
            XCTAssertTrue(try live.owners.records().isEmpty)
            await fulfillment(of: [finished], timeout: 8)
            await waitForJournal(live, settled: true)
            XCTAssertTrue(live.uploader.automaticContinuationAdmissionIsOpen)
            XCTAssertEqual(try live.queue.pendingItems(), [other])
            XCTAssertEqual(base.recorder.payloads.count, 1)
        }
    }

    func testRoundFiveDisconnectReadFailureCannotRefillOnRejectionRefresh() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
        let files = OwnerRemovalFault()
        let live = try LiveUploads(base, ownerFiles: files)
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        let item = try live.enqueue("heart_rate")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        let result = try await live.schedule(barrier)
        XCTAssertEqual(result.resumed, [item.id])
        await waitForJournal(live, settled: false)
        files.deferUnlink = true
        let blocked = expectation(description: "A retired but owner removal remains pending")
        let prior = live.uploader.flightChanged
        live.uploader.flightChanged = { generation in
            prior?(generation)
            if files.unlinkDeferred {
                live.uploader.flightChanged = prior
                blocked.fulfill()
            }
        }
        barrier.release()
        await fulfillment(of: [blocked], timeout: 8)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        let other = try live.enqueue("weight")
        files.releaseAfterNextFailure = true
        guard case .rejected(_, 1, true) = await vm.disconnectReceiver() else {
            return XCTFail("Unreadable receipts must reject disconnect")
        }
        XCTAssertFalse(files.deferUnlink)
        XCTAssertTrue(try live.owners.records().isEmpty)
        await waitForJournal(live, settled: true)
        XCTAssertEqual(try live.queue.pendingItems(), [other])
        XCTAssertEqual(base.recorder.payloads.count, 1)
        XCTAssertTrue(live.uploader.automaticContinuationAdmissionIsOpen)
    }

    func testRoundFourLegacyAcceptedReceiptSurvivesColdRecoveryAndSecondWake() async throws {
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: live.binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: "synthetic_checkpoint", cursorValue: base.currentAnchor
        )
        let payload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let item = try XCTUnwrap(live.queue.enqueueSequence(
            [payload], receiverIdentity: live.binding, cursorCheckpoint: checkpoint
        ).first)
        // Version one recorded a validated count match but no request proof.
        let record: [String: Any] = [
            "taskID": 42, "itemID": item.id, "receiverGeneration": live.generation, "receiverBindingID": live.binding,
            "completion": ["statusCode": 202, "hadTransportError": false, "countsMatched": true],
        ]
        try JSONSerialization.data(withJSONObject: ["version": 1, "records": [record]])
            .write(to: base.root.appendingPathComponent("tasks"))
        let owners = try live.owners.records()
        XCTAssertTrue(try XCTUnwrap(owners.first?.completion).isAcceptedResponse)
        for _ in 0..<2 {
            let cold = try LiveUploads(base)
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            let result = try await cold.schedule(barrier)
            barrier.release()
            XCTAssertTrue(result.resumed.isEmpty)
            await waitForJournal(cold, settled: true)
            XCTAssertEqual(try cold.owners.records(), owners)
            XCTAssertEqual(try cold.queue.pendingItems(), [item])
            XCTAssertEqual(try cold.queue.pendingCursorCheckpoints(), [checkpoint])
            XCTAssertTrue(base.recorder.payloads.isEmpty)
        }
        let cursors = try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("sync-cursors.json"))
        XCTAssertNil(try cursors.cursorValue(receiverBindingID: live.binding, sourceKey: checkpoint.sourceKey,
                                            cursorKind: checkpoint.cursorKind))
    }

    func testRoundFourDisconnectSettlementNeverRefillsIndependentFile() async throws {
        try await AppTestRow.run([false, true]) { deferred, row in
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            row.onCleanup { base.cleanUp() }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
            row.joinOnCleanup(runtime)
            let files = OwnerRemovalFault()
            let live = try LiveUploads(base, ownerFiles: files)
            runtime.viewModel.observeBackgroundUploads(live.uploader)
            let item = try live.enqueue("heart_rate")
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            let result = try await live.schedule(barrier)
            XCTAssertEqual(result.resumed, [item.id])
            base.tokenStore.locked = true
            barrier.release()
            await waitForJournal(live, settled: true)
            base.tokenStore.locked = false
            XCTAssertTrue(try XCTUnwrap(live.owners.records().first?.completion).isAcceptedResponse)
            let other = try live.enqueue("weight")
            live.uploader.setAutomaticContinuationAdmissionOpen(true)
            files.deferUnlink = deferred
            let outcome = await runtime.viewModel.disconnectReceiver()
            guard case .rejected(_, 1, true) = outcome else { return XCTFail("Independent upload must block disconnect") }
            XCTAssertEqual(files.unlinkDeferred, deferred)
            files.deferUnlink = false
            _ = try live.owners.records() // Confirm a delayed removal after the request gate has reopened.
            await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            await waitForJournal(live, settled: true)
            XCTAssertTrue(try live.owners.records().isEmpty)
            XCTAssertEqual(try live.queue.pendingItems(), [other])
            XCTAssertNotNil(try live.settings.directUploadSnapshot())
            XCTAssertEqual(base.recorder.payloads.count, 1)
        }
    }

    func testRoundFourManualExitAtFirstDailyStatisticsCallbackStopsFurtherQueries() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        fixture.authorize = { _ in }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false)
        let vm = runtime.viewModel
        vm.directApplicationState = { (true, 30) }
        var queried: [String] = []
        fixture.dailyStatistics = { [weak vm] type in
            queried.append(type)
            if queried.count == 1 { vm?.noteSceneLeftActive() }
        }
        await runtime.automaticSyncRuntime.runManualSync()
        XCTAssertEqual(queried.count, 1, vm.statusMessage)
        XCTAssertTrue(try fixture.base.acceptedSamples(kind: "daily_aggregate").isEmpty)
    }

    func testRoundFourManualExitDuringPendingSleepLoadPreventsAuthorization() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let store = FaultingSleepManifestStore(
            base: try FileSleepSyncManifestStore(fileURL: fixture.base.root.appendingPathComponent("sleep.json")),
            point: .manifestSave
        )
        fixture.sleepStore = store
        fixture.dailyStatistics = { _ in }
        var authorized: [String] = []
        fixture.authorize = { authorized.append(contentsOf: $0) }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false)
        let vm = runtime.viewModel
        vm.directApplicationState = { (true, 30) }
        var exited = false
        fixture.beforeWorkout = { [weak vm, weak store] in
            store?.onPendingLoad = {
                exited = true
                vm?.noteSceneLeftActive()
            }
        }
        fixture.beforeSleep = { XCTFail("Sleep query after scene exit") }
        await runtime.automaticSyncRuntime.runManualSync()
        XCTAssertTrue(exited, vm.statusMessage)
        XCTAssertFalse(authorized.contains(HealthBridgeHealthType.sleepAnalysis.typeCode))
    }

    func testRoundThreeEarlyWrongEndpointNeverRetiresLiveOrReplayedUpload() async throws {
        for replay in [false, true] {
            let base = try AutomaticStepsFaultFixture()
            defer { base.cleanUp() }
            let live = try LiveUploads(base)
            let data = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
            let checkpoint = FileOutboxCursorCheckpoint(
                receiverIdentity: live.binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: "synthetic_checkpoint", cursorValue: base.currentAnchor
            )
            let item = try XCTUnwrap(live.queue.enqueueSequence(
                [data], receiverIdentity: live.binding, cursorCheckpoint: checkpoint
            ).first)
            let task = try live.coldTask(item, url: URL(string: "http://127.0.0.1:8766/v1/batches"))
            base.tokenStore.locked = replay
            task.resume()
            await waitForJournal(live, settled: true)
            XCTAssertEqual(base.recorder.acceptedPayloads, [data])
            if replay {
                XCTAssertNotNil(try live.owners.records().first?.completion)
                base.tokenStore.locked = false
                let cold = try LiveUploads(base)
                await cold.recover()
            }
            XCTAssertTrue(try live.owners.records().isEmpty)
            XCTAssertEqual(try live.queue.pendingItems(), [item])
            XCTAssertEqual(try live.queue.pendingCursorCheckpoints(), [checkpoint])
            let cursors = try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("sync-cursors.json"))
            XCTAssertNil(try cursors.cursorValue(receiverBindingID: live.binding, sourceKey: checkpoint.sourceKey,
                                                cursorKind: checkpoint.cursorKind))
        }
    }

    func testRoundThreeSchedulingNeverPublishesToStaleMirror() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        try await checkDirectPickupRejectsRevokedOwner()
        #endif
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
        let vm = runtime.viewModel
        let live = try LiveUploads(base)
        vm.observeBackgroundUploads(live.uploader)
        let item = try live.enqueue("heart_rate")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        defaults.set("http://127.0.0.1:8766/v1/batches", forKey: "receiverURLString")
        var attempted = false
        vm.beforeDirectSchedulingSnapshot = {
            attempted = true
            base.tokenStore.failNextLoad = true
        }
        defer { vm.beforeDirectSchedulingSnapshot = nil }
        vm.schedulePendingBackgroundOutboxUploadsIfAllowed()
        await vm.waitForBootstrapAndForegroundWork()
        await waitForJournal(live, settled: true)
        XCTAssertTrue(attempted)
        XCTAssertFalse(base.tokenStore.failNextLoad)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
        XCTAssertEqual(try live.queue.pendingItems(), [item])
        XCTAssertTrue(try live.owners.records().isEmpty)
    }

    func testRoundThreeConfirmedResetTakesLiveAndColdReceiptWithoutProgress() async throws {
        for cold in [false, true] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let live = try LiveUploads(base)
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            defer { barrier.release() }
            let reopened = try LiveUploads(base)
            let uploader = cold ? reopened : live
            fixture.resetDrain = {
                XCTAssertTrue(live.queue.terminalResetRequestIsActive)
                if cold {
                    await reopened.recover()
                } else {
                    barrier.release()
                    await self.waitForJournal(live, settled: true)
                }
                guard (try? uploader.owners.records().isEmpty) == true else { return false }
                let result = await uploader.uploader.cancelPendingUploads()
                return result.fullyFinalized
            }
            defer { fixture.resetDrain = nil }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, cold: cold)
            let vm = runtime.viewModel
            vm.observeBackgroundUploads(uploader.uploader)
            let item = try live.enqueue("heart_rate")
            let result = try await live.schedule(barrier)
            XCTAssertEqual(result.resumed, [item.id])
            await waitForJournal(live, settled: false)
            XCTAssertTrue(try XCTUnwrap(live.owners.records().first?.completion).isAcceptedResponse)
            if cold {
                base.tokenStore.locked = true
                barrier.release()
                await waitForJournal(live, settled: true)
                base.tokenStore.locked = false
                try FileOutbox.beginTerminalResetRequest(directory: live.queue.directoryURL)
                await vm.bootstrap()
                await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
            } else {
                await vm.clearPendingOutbox()
            }
            XCTAssertTrue(try uploader.owners.records().isEmpty)
            XCTAssertFalse(live.queue.destructiveRecoveryIsRequested)
            XCTAssertTrue(try live.queue.pendingItems().isEmpty)
            XCTAssertNil(vm.lastAcceptedTransferObservation)
            XCTAssertEqual(base.recorder.payloads.count, 1)
            XCTAssertFalse(vm.statusIsError, vm.statusMessage)
        }
    }

    func testRoundThreeDisconnectSettlesVerifiedReceiptBeforeEmptyQueueCheck() async throws {
        try await exerciseVerifiedReceiptDisconnect(stallReplacement: false)
    }

    func testDisconnectRetiresVerifiedReceiptBeforeDiagnosticReplacementFinishes() async throws {
        try await exerciseVerifiedReceiptDisconnect(stallReplacement: true)
    }

    private func exerciseVerifiedReceiptDisconnect(stallReplacement: Bool) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        defaults.set(stallReplacement, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        let files = DiagnosticFiles()
        let store = AutomaticSyncDiagnosticStore(
            fileURL: base.root.appendingPathComponent("diagnostics.json"), fileManager: files, preferences: defaults
        )
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, diagnostics: store)
        let live = try LiveUploads(base)
        runtime.viewModel.observeBackgroundUploads(live.uploader)
        let item = try live.enqueue("heart_rate")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        let result = try await live.schedule(barrier)
        XCTAssertEqual(result.resumed, [item.id])
        base.tokenStore.locked = true
        barrier.release()
        await waitForJournal(live, settled: true)
        base.tokenStore.locked = false
        XCTAssertTrue(try XCTUnwrap(live.owners.records().first?.completion).isAcceptedResponse)
        defer { files.release.signal() }
        if stallReplacement {
            store.noteEvent(.trigger)
            files.stallReplacement = true
            store.measure(.grant, types: ["heart_rate"], now: Date())
            await fulfillment(of: [files.entered], timeout: 5)
        }
        let outcome = await runtime.viewModel.disconnectReceiver()
        if case .rejected = outcome { XCTFail("A verified receipt can retire before disconnect") }
        XCTAssertTrue(try live.owners.records().isEmpty)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        XCTAssertNil(try live.settings.directUploadSnapshot())
        XCTAssertEqual(base.recorder.payloads.count, 1)
        if stallReplacement {
            files.release.signal()
            _ = await store.loadPresentation(timings: true)
            XCTAssertNil(store.measurement(.grant, type: "heart_rate"))
            store.noteEvent(.trigger)
            XCTAssertEqual(store.counter(for: .trigger)?.count, 2)
        }
    }

    func testRoundThreeRejectedFivePieceSequenceAllowsUnrelatedLimitedRead() async throws {
        for count in [5, 8] { try await checkRejectedSequence(pieceCount: count) }
    }

    private func checkRejectedSequence(pieceCount: Int) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let types = ["heart_rate", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let live = try LiveUploads(base)
        fixture.quantityCount = (pieceCount - 1) * GenericQuantitySyncBatchFactory.defaultMaxSamplesPerBatch + 1
        let pending = try base.admit(types)
        var remaining = 20.0
        runtime.viewModel.directApplicationState = { (false, remaining) }
        fixture.beforePublication = { remaining = 0 }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        fixture.beforePublication = nil
        remaining = 20
        let pieces = try live.queue.pendingItems()
        XCTAssertEqual(pieces.count, pieceCount)
        let first = try XCTUnwrap(pieces.first)
        try live.queue.recordDirectFailure(itemID: first.id, generation: live.generation, status: 422)
        fixture.quantityCount = 1
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        let items = try live.queue.pendingItems()
        XCTAssertEqual(fixture.readOrder, types)
        XCTAssertEqual(items.count, pieceCount + 1)
        XCTAssertEqual(Array(items.prefix(pieceCount)), pieces)
        XCTAssertEqual(try base.pending(), pending)
        let window = try live.queue.directUploadWindow(items, generation: live.generation, owned: [], limit: 3)
        XCTAssertEqual(window, Array(items.suffix(1)))
    }

    func testRoundThreeSceneExitDuringManualPreflightDefersNutritionAndHandsOffQueue() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let type = "dietary_protein"
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
        let vm = runtime.viewModel
        let live = try LiveUploads(base)
        let pending = try base.admit([type])
        let item = try live.enqueue("heart_rate")
        var scheduled = Set<String>()
        fixture.schedule = {
            scheduled.formUnion(try live.queue.pendingItems().map(\.id))
            return .init(resumed: scheduled)
        }
        vm.directApplicationState = { (true, 30) }
        base.recorder.setCapabilitySupport(true)
        let held = HeldFirstProtocolResponse()
        defer { held.release() }
        base.recorder.setHeldResponseHandler { held.holdFirst($0) }
        let manual = Task { await runtime.automaticSyncRuntime.runManualSync() }
        await fulfillment(of: [held.held], timeout: 5)
        vm.directApplicationState = { (false, 0) }
        vm.noteSceneLeftActive()
        held.release()
        await manual.value
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertEqual(base.recorder.capabilityRequestCount, 0)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
        XCTAssertTrue(fixture.readOrder.isEmpty)
        XCTAssertTrue(base.rawAnchors.isEmpty)
        XCTAssertEqual(try base.pending(), pending)
        XCTAssertEqual(scheduled, [item.id])
        XCTAssertEqual(try live.queue.pendingItems(), [item])
    }

    func testRoundTwoFailedSleepBoundaryNeverRepublishesQuantity() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let files = PackedSealFault()
        let types = ["heart_rate", "sleep_analysis"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false, files: files)
        runtime.viewModel.directApplicationState = { (true, 30) }
        let live = try LiveUploads(base)
        fixture.beforeSleep = { XCTFail("Uncertain seal must end the pass") }
        let pending = try base.admit(types)
        files.failAfterPublication = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertNil(files.failAfterPublication)
        XCTAssertEqual(base.recorder.payloads.count, 0)
        XCTAssertEqual(try base.pending(), pending)
        let items = try live.queue.pendingItems()
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        let bytes = try Data(contentsOf: item.fileURL)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let resumed = try await live.schedule(barrier)
        XCTAssertEqual(resumed.resumed, [item.id])
        let drained = expectation(description: "Recovered file retired")
        live.uploader.flightChanged = { _ in
            if (try? live.owners.records().isEmpty) == true {
                live.uploader.flightChanged = nil
                drained.fulfill()
            }
        }
        barrier.release()
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(base.recorder.payloads, [bytes])
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
    }

    func testLockAtPostRetirementNotificationCannotStrandTheSystemCompletion() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        let item = try live.enqueue("heart_rate")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let publication = try await live.schedule(barrier)
        XCTAssertEqual(publication.resumed, [item.id])
        let finished = expectation(description: "One system callback after authoritative retirement")
        finished.assertForOverFulfill = true
        live.uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {
            finished.fulfill()
        }
        var locked = 0
        live.uploader.beforeAcceptedWorkNotification = {
            locked += 1
            base.tokenStore.locked = true
        }
        live.uploader.acceptedWorkChanged = { _ in XCTFail("Locked authority must suppress scheduling") }
        await waitForJournal(live, settled: false)
        live.uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        barrier.release()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(locked, 1)
        XCTAssertTrue(try live.owners.records().isEmpty)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        base.tokenStore.locked = false
        await live.uploader.recoverPersistedTaskCompletions()
        XCTAssertEqual(base.recorder.payloads.count, 1)
        #endif
    }

    func testRoundTwoLockedCallbackAndReplayPreserveReceipt() async throws {
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let item = try live.enqueue("heart_rate")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let result = try await live.schedule(barrier)
        XCTAssertEqual(result.resumed, [item.id])
        let settled = expectation(description: "Locked callback settled")
        live.uploader.flightChanged = { _ in
            if !live.uploader.uploadActivity(binding: live.binding, generation: live.generation).settling {
                live.uploader.flightChanged = nil
                settled.fulfill()
            }
        }
        base.tokenStore.locked = true
        barrier.release()
        await fulfillment(of: [settled], timeout: 5)
        await live.uploader.recoverPersistedTaskCompletions()
        XCTAssertEqual(try live.owners.records().first?.completion?.isAcceptedResponse, true)
        XCTAssertEqual(try live.queue.pendingItems(), [item])
        base.tokenStore.locked = false
        await live.uploader.recoverPersistedTaskCompletions()
        XCTAssertTrue(try live.owners.records().isEmpty)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        XCTAssertEqual(base.recorder.payloads.count, 1)
    }

    func testRoundTwoRejectsRunningWrongEndpointIndividually() async throws {
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let a = try live.enqueue("heart_rate")
        let b = try live.enqueue("weight")
        let responses = ResponseBarrier()
        base.recorder.setHeldResponseHandler { responses.hold($0) }
        let good = try live.coldTask(a)
        let bad = try live.coldTask(b, url: URL(string: "http://127.0.0.1:8766/v1/batches"))
        good.resume()
        bad.resume()
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release(); responses.release() }
        let retained = try await live.uploader.retainCollectingUploads(
            outbox: live.queue, receiverGeneration: live.generation, receiverBindingID: live.binding, barrier: barrier
        )
        XCTAssertEqual(retained, [a.id])
        XCTAssertEqual(good.state, .running)
        XCTAssertTrue(bad.state == .canceling || bad.state == .completed)
        let drained = expectation(description: "Sibling retired")
        live.uploader.flightChanged = { _ in
            if (try? live.owners.records().isEmpty) == true {
                live.uploader.flightChanged = nil
                drained.fulfill()
            }
        }
        responses.release()
        barrier.release()
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(try live.queue.pendingItems(), [b])

        let detached = try live.coldTask(b)
        try live.settings.clearReceiverSettings()
        let survivors = try await live.uploader.retainCollectingUploads(
            outbox: live.queue, receiverGeneration: nil, receiverBindingID: nil, barrier: barrier
        )
        XCTAssertEqual(survivors, [])
        XCTAssertTrue(detached.state == .canceling || detached.state == .completed)
        XCTAssertTrue(try live.owners.records().isEmpty)
        XCTAssertEqual(try live.queue.pendingItems(), [b])
    }

    func testRoundTwoCompletionBetweenSnapshotsRetriesManualAndBootstrap() async throws {
        for cold in [false, true] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true, cold: cold)
            let vm = runtime.viewModel
            let live = try LiveUploads(base)
            vm.observeBackgroundUploads(live.uploader)
            let a = try live.enqueue("heart_rate")
            let held = HeldFirstProtocolResponse()
            defer { held.release() }
            base.recorder.setHeldResponseHandler { held.holdFirst($0) }
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            let result = try await live.schedule(barrier)
            barrier.release()
            XCTAssertEqual(result.resumed, [a.id])
            await fulfillment(of: [held.held], timeout: 5)
            var crossed = false
            live.uploader.betweenLeaseSnapshots = {
                live.uploader.betweenLeaseSnapshots = nil
                crossed = true
                let settled = self.expectation(description: "Completion crossed enumeration")
                let prior = live.uploader.flightChanged
                live.uploader.flightChanged = { generation in
                    prior?(generation)
                    if (try? live.owners.records().isEmpty) == true {
                        live.uploader.flightChanged = prior
                        settled.fulfill()
                    }
                }
                held.release()
                await self.fulfillment(of: [settled], timeout: 5)
            }
            if cold {
                await vm.bootstrap()
                await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
                XCTAssertTrue(vm.automaticSyncRuntimeIsReady, vm.statusMessage)
            } else {
                var resumed = 0
                _ = await vm.performManualSyncOpportunity { resumed += 1; return true }
                XCTAssertEqual(resumed, 1)
            }
            XCTAssertTrue(crossed)
            XCTAssertEqual(base.recorder.payloads.count, 1)
            XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        }
    }

    func testRoundTwoRejectedPredecessorsAllowIndependentLimitedRead() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let types = ["heart_rate", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let live = try LiveUploads(base)
        let held = try ["heart_rate", "respiratory_rate", "resting_heart_rate", "body_mass_index"].map { try live.enqueue($0) }
        for item in held {
            try live.queue.recordDirectFailure(itemID: item.id, generation: live.generation, status: 422)
        }
        let pending = try base.admit(types)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(fixture.readOrder, ["weight"])
        let items = try live.queue.pendingItems()
        XCTAssertEqual(Array(items.prefix(4)), held)
        XCTAssertEqual(items.count, 5)
        XCTAssertEqual(try base.pending(), pending)
        let window = try live.queue.directUploadWindow(items, generation: live.generation, owned: [], limit: 3)
        XCTAssertEqual(window, Array(items.suffix(1)))
    }

    func testRoundTwoAgedNutritionWithRetainedFileAndContinuousChanges() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        fixture.deleteQuantities = true
        base.recorder.setCapabilitySupport(true)
        let busy = ["heart_rate", "respiratory_rate", "resting_heart_rate", "weight"]
        let types = busy + ["dietary_protein"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let live = try LiveUploads(base)
        let retained = try live.enqueue("body_mass_index")
        _ = try base.admit(types)
        var sealedNutrition = false
        for _ in 0..<3 {
            try runtime.viewModel.automaticSyncSettingsStore.markPendingObserverTypeCodes(busy)
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            let items = try live.queue.pendingItems()
            XCTAssertLessThanOrEqual(items.count, 8)
            XCTAssertEqual(items.first, retained)
            for item in items.dropFirst() {
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL))
                if NutritionCompatibility.containsNutrition(batch) { sealedNutrition = true }
                try acceptDirectFiles(base, in: live.queue, only: item.id)
            }
        }
        XCTAssertEqual(fixture.readOrder.filter { $0 == "dietary_protein" }.count, 1)
        XCTAssertTrue(sealedNutrition)
        XCTAssertEqual(base.recorder.capabilityRequestCount, 1)
    }

    func testRoundTwoExpiredUnchangedRawDefersDailyStatistics() async throws {
        for type in ["steps", "energy"] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
            let cursor = try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json"))
            try cursor.savePackedAnchors([.init(
                receiverIdentity: base.receiverBindingID, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: type == "steps" ? StepCountSyncBatchFactory.anchoredCursorKind
                    : GenericQuantitySyncBatchFactory.anchoredCursorKind(for: type),
                cursorValue: type == "steps" ? base.currentAnchor : try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 99)),
                hasRawRecords: true
            )])
            var remaining = 30.0
            runtime.viewModel.directApplicationState = { (false, remaining) }
            fixture.beforeQuantity = { _ in remaining = 0 }
            base.beforeRawRead = { remaining = 0 }
            let pending = try base.admit([type])
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(remaining, 0)
            XCTAssertTrue(base.dailyRequests.isEmpty, type)
            XCTAssertEqual(try base.pending(), pending)
            remaining = 30
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(remaining, 30, "A resumed repair must not repeat an unchanged raw read.")
            XCTAssertEqual(base.dailyRequests, [[type]])
        }
    }

    func testRoundTwoSceneExitDuringInlinePreparationDefersDiscovery() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        fixture.preparedOutbox = live.queue
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false)
        let vm = runtime.viewModel
        vm.directApplicationState = { (true, 30) }
        let item = try live.enqueue("dietary_protein")
        let barrier = DirectSleepPreparationBarrier()
        live.queue.observeNutritionCodec = { barrier.blockPreparation() }
        barrier.startDriver {
            vm.directApplicationState = { (false, 0) }
            vm.noteSceneLeftActive()
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        try await barrier.joinDriver()
        XCTAssertTrue(barrier.observation().actionBeforeRelease)
        XCTAssertEqual(base.recorder.capabilityRequestCount, 0)
        XCTAssertEqual(try live.queue.pendingItems(), [item])
    }

    func testRoundTwoRawHeartRateNeverEarnsDailyTurn() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let type = "heart_rate"
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
        let live = try LiveUploads(base)
        _ = try XCTUnwrap(base.admit([type])[type])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(try live.queue.pendingItems().count, 1)
        try acceptDirectFiles(base, in: live.queue)
        XCTAssertNil(try live.queue.repairState(binding: live.binding, connection: live.generation).rawAcknowledged[type])
    }

    func testRoundTwoLimitedProcessingRefillsFourthFileAfterCallback() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let types = ["heart_rate", "respiratory_rate", "weight"]
        let sleep = FaultingSleepManifestStore(
            base: try FileSleepSyncManifestStore(fileURL: base.root.appendingPathComponent("sleep.json")), point: .pendingSave
        )
        fixture.sleepStore = sleep
        let application = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false, realUploads: true)
        let vm = application.viewModel
        let live = try LiveUploads(base)
        vm.observeBackgroundUploads(live.uploader)
        var admission = [Bool]()
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            cancelRefresh: {}, setUploadAdmission: {
                admission.append($0)
                live.uploader.setAutomaticContinuationAdmissionOpen($0)
            }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
        ))
        vm.installAutomaticSyncRuntime(runtime)
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        defer { live.uploader.setAutomaticContinuationAdmissionOpen(false) }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        BackgroundRefreshScheduler.simulateColdLaunch()
        var refreshes = 0
        var processing = 0
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in refreshes += 1 }
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in processing += 1 }
        defer {
            sleep.pauseManifest = nil
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
        }
        var observed = false
        sleep.pauseManifest = {
            guard !observed else { return }
            observed = true
            XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
            _ = await runtime.observe("heart_rate", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
                                      completion: BackgroundObserverAcknowledgement {})
            await BackgroundRefreshScheduler.finishSubmissions()
            XCTAssertEqual(refreshes + processing, 0)
        }
        #endif
        _ = try live.enqueue("body_mass_index")
        _ = try base.admit(types)
        let first = expectation(description: "Three transfers started")
        first.expectedFulfillmentCount = 3
        let fourth = expectation(description: "Callback refilled the last slot")
        let responses = ResponseBarrier()
        defer { responses.release() }
        base.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            first.fulfill()
            return true
        }
        let succeeded = await runtime.handleDirectProcessing()
        XCTAssertTrue(succeeded)
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(refreshes, 0)
        XCTAssertEqual(processing, 1)
        XCTAssertTrue(observed)
        XCTAssertFalse(admission.contains(false))
        #endif
        await fulfillment(of: [first], timeout: 5)
        XCTAssertEqual(try live.queue.pendingItems().count, 4)
        XCTAssertEqual(try live.owners.records().count, 3)
        XCTAssertEqual(base.recorder.payloads.count, 3)
        base.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            fourth.fulfill()
            return true
        }
        XCTAssertTrue(responses.resumeOne())
        await fulfillment(of: [fourth], timeout: 5)
        let drained = expectation(description: "Four unique transfers retired")
        live.uploader.flightChanged = { _ in
            if (try? live.owners.records().isEmpty) == true {
                live.uploader.flightChanged = nil
                drained.fulfill()
            }
        }
        responses.release()
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
        XCTAssertEqual(base.recorder.payloads.count, 4)
        XCTAssertEqual(Set(base.recorder.acceptedPayloads).count, 4)
    }

    func testEarlyJournaledCallbackAllowsIndependentResumeBeforeNextQuery() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let types = ["heart_rate", "respiratory_rate", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false, realUploads: true)
        let live = try LiveUploads(fixture.base)
        runtime.viewModel.observeBackgroundUploads(live.uploader)
        let journaled = expectation(description: "First 202 is durable behind the collection barrier")
        let drained = expectation(description: "All callbacks finalized")
        var observed = false
        var finished = false
        live.uploader.flightChanged = { _ in
            guard let records = try? live.owners.records() else { return }
            if !observed, records.first?.completion?.isAcceptedResponse == true {
                observed = true
                journaled.fulfill()
            }
            if observed, records.isEmpty, !finished {
                finished = true
                drained.fulfill()
            }
        }
        defer { live.uploader.flightChanged = nil; fixture.beforeQuantity = nil }
        fixture.beforeQuantity = { type in
            if type == "respiratory_rate" {
                await self.fulfillment(of: [journaled], timeout: 5)
            } else if type == "weight" {
                let items = try live.queue.pendingItems()
                XCTAssertEqual(items.count, 2)
                XCTAssertEqual(Set(try live.owners.records().map(\.itemID)), Set(items.map(\.id)))
            }
        }
        _ = try fixture.base.admit(types)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        await self.fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(Set(fixture.base.recorder.payloads).count, 3)
        XCTAssertEqual(fixture.base.recorder.payloads.count, 3)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
    }

    func testNutritionHeadDoesNotStallIndependentFileHandoff() async throws {
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let nutrition = try live.enqueue("dietary_protein")
        let heart = try live.enqueue("heart_rate")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let result = try await live.schedule(barrier)
        XCTAssertEqual(result.resumed, [heart.id])
        XCTAssertEqual(base.recorder.capabilityRequestCount, 0)
        XCTAssertEqual(try live.queue.pendingItems(), [nutrition, heart])
        barrier.release()
        if result.resumed.contains(heart.id) {
            let finished = expectation(description: "Heart rate retired independently")
            live.uploader.flightChanged = { _ in
                if (try? live.owners.records().isEmpty) == true {
                    live.uploader.flightChanged = nil
                    finished.fulfill()
                }
            }
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertEqual(try live.queue.pendingItems(), [nutrition])
        }
    }

    func testBootstrapReconcilesMixedColdTasksAndDefersUnreadableScope() async throws {
        let base = try AutomaticStepsFaultFixture()
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        let a = try live.enqueue("heart_rate")
        let b = try live.enqueue("respiratory_rate")
        let c = try live.enqueue("weight")
        let responses = ResponseBarrier()
        base.recorder.setHeldResponseHandler { responses.hold($0) }
        let running = try live.coldTask(a)
        let suspended = try live.coldTask(b)
        let invalid = try live.coldTask(c)
        invalid.taskDescription = "invalid"
        let orphan = try live.coldTask(c, owned: false)
        running.resume()
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer {
            barrier.release()
            responses.release()
        }
        base.tokenStore.locked = true
        do {
            _ = try await live.uploader.retainCollectingUploads(
                outbox: live.queue, receiverGeneration: live.generation, receiverBindingID: live.binding, barrier: barrier
            )
            XCTFail("Unavailable credentials must defer reconciliation")
        } catch {}
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(suspended.state, .suspended)
        XCTAssertEqual(try live.owners.records().count, 3)
        base.tokenStore.locked = false
        let retained = try await live.uploader.retainCollectingUploads(
            outbox: live.queue, receiverGeneration: live.generation, receiverBindingID: live.binding, barrier: barrier
        )
        XCTAssertEqual(retained, [a.id, b.id])
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(suspended.state, .running)
        for stale in [invalid, orphan] {
            XCTAssertTrue(stale.state == .canceling || stale.state == .completed)
        }
        XCTAssertEqual(Set(try live.owners.records().map(\.itemID)), [a.id, b.id])
        let drained = expectation(description: "Verified live owners finished")
        live.uploader.flightChanged = { _ in
            if (try? live.owners.records().isEmpty) == true {
                live.uploader.flightChanged = nil
                drained.fulfill()
            }
        }
        responses.release()
        barrier.release()
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(try live.queue.pendingItems(), [c])
        XCTAssertEqual(base.recorder.acceptedPayloads.count, 2)
    }

    func testManualSyncResumesAfterExistingOwnerWithoutAnotherTap() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: false, realUploads: true)
        let live = try LiveUploads(base)
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        let a = try live.enqueue("heart_rate")
        let payload = try Data(contentsOf: a.fileURL)
        let held = HeldFirstProtocolResponse()
        defer { held.release() }
        base.recorder.setHeldResponseHandler(forPayload: payload) { held.holdFirst($0) }
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        let result = try await live.schedule(barrier)
        barrier.release()
        XCTAssertEqual(result.resumed, [a.id])
        await fulfillment(of: [held.held], timeout: 5)
        var waited = false
        var resumed = 0
        let observation = vm.objectWillChange.sink {
            Task { @MainActor in
                if vm.statusMessage.contains("current uploads finish"), !waited {
                    waited = true
                    held.release()
                }
            }
        }
        _ = await vm.performManualSyncOpportunity {
            resumed += 1
            XCTAssertTrue(try live.owners.records().isEmpty)
            return true
        }
        observation.cancel()
        XCTAssertTrue(waited)
        XCTAssertEqual(resumed, 1)
        XCTAssertEqual(base.recorder.payloads, [payload])
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
    }

    func testManualWorkoutPrepassNeverCompetesWithFileTask() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["workout"], foreground: false, realUploads: true)
        let live = try LiveUploads(base)
        let vm = runtime.viewModel
        vm.observeBackgroundUploads(live.uploader)
        let a = try live.enqueue("heart_rate")
        let bytes = try Data(contentsOf: a.fileURL)
        let pending = try base.admit(["workout"])
        let held = HeldFirstProtocolResponse()
        let owners = live.owners
        base.recorder.setHeldResponseHandler(forPayload: bytes) { resume in
            (try? owners.records().contains { $0.itemID == a.id }) == true && held.holdFirst(resume)
        }
        var read = false
        fixture.beforeWorkout = {
            read = true
            vm.schedulePendingBackgroundOutboxUploadsIfAllowed()
            await vm.waitForBootstrapAndForegroundWork()
            XCTAssertTrue(try live.owners.records().isEmpty)
        }
        defer { fixture.beforeWorkout = nil; held.release() }
        _ = await vm.performManualSyncOpportunity {
            _ = await vm.processAutomaticSyncType("workout", pendingGenerations: pending)
            return true
        }
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(read)
        XCTAssertEqual(base.recorder.payloads.filter { $0 == bytes }.count, 1)
        XCTAssertTrue(try live.queue.pendingItems().isEmpty)
    }
    #endif

    func testPartialPublicationAndBootstrapKeepLiveTransfers() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        var drains = 0
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
        )
        let runtime = try await makeStepsFaultRuntime(
            fixture, realUploads: true, eligibleTypeCodes: [], automaticSyncPlatform: platform,
            platformBackgroundPayloadDrain: { drains += 1; return true }
        )
        let settings = fixture.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName)))
        let generation = settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let fault = OwnerRemovalFault()
        let owners = try FileBackgroundUploadTaskOwnershipStore(
            fileURL: fixture.root.appendingPathComponent("tasks"), fileManager: fault
        )
        let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: settings, taskOwnershipStore: owners)
        uploader.testConfiguration = .ephemeral
        uploader.testConfiguration?.protocolClasses = [PayloadFenceURLProtocol.self]
        runtime.viewModel.observeBackgroundUploads(uploader)
        let now = Date()
        for type in ["heart_rate", "weight", "respiratory_rate"] {
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(typeCode: type, samples: [.init(uuid: UUID(), typeCode: type, start: now, end: now, value: 1)],
                               deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
            ).first)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            _ = try queue.enqueueSequence([HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, direct: ledger)
        }
        let items = try queue.pendingItems()
        let a = try Data(contentsOf: items[0].fileURL)
        let started = expectation(description: "Independent requests started")
        started.expectedFulfillmentCount = 2
        let responses = ResponseBarrier()
        defer { responses.release() }
        fixture.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            started.fulfill()
            return true
        }
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        fault.arm(owners, survivors: 2)
        let publication = try await uploader.schedulePendingUploads(
            outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
            bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding,
            collectionBarrier: barrier
        )
        XCTAssertEqual(publication.resumed, [items[0].id, items[2].id])
        XCTAssertEqual(Array(publication.failures.keys), [items[1].id])
        await fulfillment(of: [started], timeout: 3)
        barrier.release()
        XCTAssertEqual(try queue.pendingItems(), items)
        let retried = expectation(description: "Only the failed sibling starts on replay")
        fixture.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            retried.fulfill()
            return true
        }
        let before = drains
        runtime.viewModel.directApplicationState = { (false, 30) }
        await runtime.bootstrap()
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fulfillment(of: [retried], timeout: 5)
        XCTAssertEqual(drains, before)
        let live = await uploader.currentScheduledItemIDs()
        XCTAssertEqual(live, Set(items.map(\.id)))
        XCTAssertEqual(try queue.pendingItems(), items)
        let finished = expectation(description: "All three owners finalized")
        let refresh = uploader.flightChanged
        var signaled = false
        uploader.flightChanged = { generation in
            refresh?(generation)
            if !signaled, (try? owners.records().isEmpty) == true {
                signaled = true
                finished.fulfill()
            }
        }
        defer { uploader.flightChanged = nil }
        responses.release()
        await fulfillment(of: [finished], timeout: 3)
        await uploader.recoverPersistedTaskCompletions()
        XCTAssertEqual(fixture.recorder.acceptedPayloads.filter { $0 == a }.count, 1)
        XCTAssertEqual(Set(fixture.recorder.acceptedPayloads).count, 3)
        XCTAssertEqual(fixture.recorder.payloads.count, 3)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        #endif
    }

    private func exerciseThreeLeases(finishWake: Bool, refill: Bool = false, rejectDisconnect: Bool = false) async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(fixture, platformBackgroundPayloadDrain: { true })
        let settings = fixture.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName)))
        let generation = settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let removal = OwnerRemovalFault()
        let ownership = try FileBackgroundUploadTaskOwnershipStore(
            fileURL: fixture.root.appendingPathComponent("tasks"), fileManager: removal
        )
        let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: settings, taskOwnershipStore: ownership)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        uploader.testConfiguration = configuration
        runtime.viewModel.observeBackgroundUploads(uploader)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        let now = Date()
        let types = refill ? ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate"]
            : ["steps", "steps", "heart_rate", "weight", "respiratory_rate"]
        for type in types {
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(typeCode: type, samples: [.init(uuid: UUID(), typeCode: type, start: now, end: now, value: 1)],
                               deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
            ).first)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            _ = try queue.enqueueSequence([HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, direct: ledger)
        }
        let items = try queue.pendingItems()
        let started = expectation(description: "All three file requests start before any reply")
        started.expectedFulfillmentCount = 3
        let responses = ResponseBarrier()
        defer { responses.release() }
        fixture.recorder.setResponseStatusCode(500)
        fixture.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            started.fulfill()
            return true
        }
        let beforeFailure = Date()
        let scheduled = try await uploader.schedulePendingUploads(
            outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
            bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding,
            collectionBarrier: barrier
        )
        XCTAssertEqual(scheduled.resumed.count, 3)
        let initial = try ownership.records().map(\.itemID)
        XCTAssertEqual(initial, refill ? Array(items.prefix(3)).map(\.id) : [items[0].id, items[2].id, items[3].id])
        XCTAssertEqual(runtime.viewModel.backgroundInFlightCount, 3)
        await fulfillment(of: [started], timeout: 30)
        XCTAssertTrue(runtime.viewModel.syncPresentation.detail.contains("3 in flight"))
        if refill {
            let fourth = expectation(description: "Fourth request starts while two original requests remain held")
            fourth.assertForOverFulfill = true
            fixture.recorder.setHeldResponseHandler { resume in
                guard responses.hold(resume) else { return false }
                fourth.fulfill()
                return true
            }
            fixture.recorder.setResponseStatusCode(202)
            removal.arm(ownership, survivors: 2)
            let finished = expectation(description: "Wake finishes independently of the fourth upload")
            finished.assertForOverFulfill = true
            uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {
                XCTAssertTrue(removal.verificationFailed, "Wake completed before durable owner removal")
                finished.fulfill()
            }
            uploader.setAutomaticContinuationAdmissionOpen(true)
            if rejectDisconnect {
                guard case .rejected(_, 4, true) = await runtime.viewModel.disconnectReceiver() else {
                    return XCTFail("All four files must block disconnect before the first response")
                }
                XCTAssertFalse(uploader.refillAfterEvents)
                XCTAssertTrue(uploader.automaticContinuationAdmissionIsOpen)
            }
            XCTAssertTrue(responses.resumeOne())
            if finishWake {
                let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    (try? ownership.records().contains { $0.completion != nil }) == true
                }, object: nil)
                await fulfillment(of: [received], timeout: 30)
                uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
                barrier.release()
            } else {
                barrier.release()
                let deferred = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    MainActor.assumeIsolated { uploader.refillAfterEvents }
                }, object: nil)
                await fulfillment(of: [deferred], timeout: 30)
                uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
            }
            await fulfillment(of: [finished, fourth], timeout: 30, enforceOrder: true)
            XCTAssertFalse(uploader.refillAfterEvents)
            let live = try ownership.records().map(\.itemID)
            XCTAssertTrue(removal.verificationFailed)
            XCTAssertEqual(Set(live).intersection(initial).count, 2)
            XCTAssertEqual(live.filter { $0 == items[3].id }.count, 1)
            uploader.setAutomaticContinuationAdmissionOpen(false)
            responses.release()
        } else if finishWake {
            let finished = expectation(description: "iOS may suspend while the other two requests are offline")
            uploader.setBackgroundCompletionHandler(forSessionIdentifier: BackgroundURLSessionOutboxUploader.sessionIdentifier) {
                finished.fulfill()
            }
            let enumerated = expectation(description: "Snapshot includes the first task before it finishes")
            let (release, snapshot) = AsyncStream<Void>.makeStream()
            defer { snapshot.finish() }
            let stale = Task {
                await uploader.currentScheduledItemIDs {
                    enumerated.fulfill()
                    for await _ in release { break }
                }
            }
            await fulfillment(of: [enumerated], timeout: 30)
            removal.arm(ownership, survivors: 2)
            barrier.release()
            responses.resumeOne()
            let retired = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? ownership.records().count) == 2
            }, object: nil)
            await fulfillment(of: [retired], timeout: 30)
            snapshot.finish()
            let ids = await stale.value
            XCTAssertEqual(ids?.count, 3)
            uploader.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
            await fulfillment(of: [finished], timeout: 30)
            XCTAssertTrue(removal.verificationFailed)
            XCTAssertEqual(runtime.viewModel.backgroundInFlightCount, 2)
            responses.release()
        } else {
            responses.release()
            let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    (try? ownership.records().filter { $0.completion?.statusCode == 500 }.count) == 3
                        && runtime.viewModel.backgroundInFlightCount == 0
                }
            }, object: nil)
            await fulfillment(of: [completed], timeout: 30)
            XCTAssertEqual(runtime.viewModel.backgroundInFlightCount, 0)
            XCTAssertEqual(runtime.viewModel.syncPresentation.title, "Updating upload queue")
            XCTAssertEqual(try ownership.records().count, 3)
            barrier.release()
        }
        let drained = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? ownership.records().isEmpty) == true
        }, object: nil)
        await fulfillment(of: [drained], timeout: 30)
        if refill {
            XCTAssertTrue(try queue.pendingItems().isEmpty)
        } else {
            XCTAssertEqual(runtime.viewModel.syncPresentation.title, "Waiting to send")
            XCTAssertEqual(try queue.pendingItems(), items)
            XCTAssertEqual(try queue.directUploadWindow(items, generation: generation, owned: [], limit: 3, now: beforeFailure), [items[4]])
        }
        #endif
    }

    func testAutomaticSyncDefaultEligibleTypesMatchRuntimeCatalog() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        XCTAssertEqual(
            runtime.viewModel.automaticSyncSelectedEligibleTypeCodes(),
            HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
    }

    func testAutomaticStepsTriggerInputMatrixAcceptsRawAndFreshCompletedDay() async throws {
        for eligible in [["steps"], ["basal_energy", "steps"]] {
            let input = eligible.count == 1 ? "steps" : "steps_and_basal_energy"
            let triggers: [(String, AutomaticSyncReason, AutomaticSyncDiagnosticTriggerReason)] = [
                ("observer", .observer(typeCode: "steps"), .observer),
                ("observerBatch", .observerBatch(typeCodes: Array(eligible.reversed()) + eligible), .observerBatch),
                ("scheduledRefresh", .scheduledRefresh, .scheduledRefresh),
                ("launchCatchUp", .launchCatchUp, .launchCatchUp),
            ]
            for (trigger, reason, diagnosticReason) in triggers {
                let fixture = try AutomaticStepsFaultFixture()
                defer { fixture.cleanUp() }
                let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, eligibleTypeCodes: eligible)
                XCTAssertEqual(runtime.viewModel.automaticSyncSelectedEligibleTypeCodes(), eligible)
                for opportunity in 1...2 {
                    let processed = trigger == "observer" && opportunity == 2 ? ["steps"] : eligible
                    let scenario = "\(trigger)/\(input)/opportunity_\(opportunity)"
                    fixture.completedStepsValue = opportunity == 1 ? 4_321 : 5_432
                    fixture.completedBasalEnergyValue = opportunity == 1 ? 345 : 456
                    if reason == .observer(typeCode: "steps") || diagnosticReason == .observerBatch {
                        if opportunity == 1 || diagnosticReason == .observerBatch {
                            _ = try fixture.admit(eligible)
                        } else {
                            try BackgroundSyncSettingsStore(
                                userDefaults: XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
                            ).markPendingObserverTypeCodes(["steps"])
                        }
                    } else {
                        XCTAssertTrue(try fixture.pending().isEmpty, scenario)
                        // The second revision arrives inside the sweep cooldown.
                        if opportunity == 2 { _ = try fixture.admit(eligible) }
                    }
                    let admitted = try fixture.pending()
                    let acceptedBefore = fixture.recorder.acceptedPayloads.count
                    let inspectionsBefore = fixture.recorder.responseInspectionCount
                    let dailyReadsBefore = fixture.dailyRequests.count
                    fixture.inspectBeforeACK(
                        eligible: processed, admitted: admitted,
                        acceptedBefore: acceptedBefore, opportunity: opportunity
                    )
                    let runID = UUID()

                    await runtime.automaticSyncRuntime.runAutomaticSync(reason: reason, diagnosticRunID: runID)

                    let diagnostic = try XCTUnwrap(AutomaticSyncDiagnosticStore(
                        fileURL: fixture.root.appendingPathComponent("diagnostics.json")
                    ).latestRecord)
                    XCTAssertEqual(diagnostic.runID, runID, scenario)
                    XCTAssertEqual(diagnostic.triggerReason, diagnosticReason, scenario)
                    XCTAssertEqual(diagnostic.admissionResult, .accepted, scenario)
                    XCTAssertNil(diagnostic.failure, scenario)
                    XCTAssertEqual(
                        Array(fixture.dailyRequests.dropFirst(dailyReadsBefore)).map { $0.joined(separator: ",") }.sorted(),
                        processed.sorted(), scenario
                    )
                    XCTAssertEqual(fixture.rawAnchors, opportunity == 1
                        ? [fixture.previousAnchor] : [fixture.previousAnchor, fixture.currentAnchor], scenario)
                    let payloads = Array(fixture.recorder.acceptedPayloads.dropFirst(acceptedBefore))
                    XCTAssertEqual(payloads.count, processed.count + (opportunity == 1 ? 1 : 0), scenario)
                    XCTAssertEqual(fixture.recorder.responseInspectionCount - inspectionsBefore, payloads.count, scenario)
                    XCTAssertEqual(fixture.recorder.payloads, fixture.recorder.acceptedPayloads, scenario)
                    let batches = try payloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
                    XCTAssertTrue(batches.allSatisfy { $0.samples.count == 1 }, scenario)
                    let samples = batches.flatMap(\.samples)
                    let raw = samples.filter { $0.metadata["sample_kind"] == "raw_quantity" }
                    let daily = samples.filter { $0.metadata["sample_kind"] == "daily_aggregate" }
                    XCTAssertEqual(raw.map(\.value), opportunity == 1 ? [17] : [], scenario)
                    XCTAssertEqual(raw.map(\.typeCode), opportunity == 1 ? ["steps"] : [], scenario)
                    XCTAssertEqual(daily.map(\.typeCode).sorted(), processed.sorted(), scenario)
                    XCTAssertEqual(raw.count + daily.count, samples.count, scenario)
                    let expected = try XCTUnwrap(fixture.completedStepsDay)
                    for sample in daily {
                        XCTAssertEqual(sample.value, sample.typeCode == "steps"
                            ? fixture.completedStepsValue : fixture.completedBasalEnergyValue, scenario)
                        XCTAssertEqual(sample.unit, sample.typeCode == "steps" ? "count" : "kcal", scenario)
                        XCTAssertEqual(sample.startTime, HealthBridgeUTCFormatter.string(from: expected.dayStart), scenario)
                        XCTAssertEqual(sample.endTime, HealthBridgeUTCFormatter.string(from: expected.dayEnd), scenario)
                        XCTAssertEqual(sample.metadata["aggregation"], "daily_sum", scenario)
                        XCTAssertEqual(sample.metadata["aggregation_completeness"], "complete", scenario)
                        XCTAssertEqual(sample.metadata["source_resolution"], "healthkit_statistics_merged_sources", scenario)
                        XCTAssertEqual(sample.metadata["calendar_day"], expected.calendarDay, scenario)
                        XCTAssertEqual(sample.metadata["time_zone_identifier"], Calendar.current.timeZone.identifier, scenario)
                        let day = try XCTUnwrap(expected.calendarDay).replacingOccurrences(of: "-", with: "")
                        let recordType = sample.typeCode == "steps" ? "steps" : "basal-energy"
                        XCTAssertEqual(sample.clientRecordID, "hk-daily-activity-\(recordType)-\(day)", scenario)
                    }
                    XCTAssertFalse(samples.contains { $0.value == 99 }, "Incomplete today must be excluded: \(scenario)")
                    let allRaw = try fixture.acceptedSamples(kind: "raw_quantity")
                    let allDaily = try fixture.acceptedSamples(kind: "daily_aggregate")
                    XCTAssertEqual(allRaw.count, 1, scenario)
                    XCTAssertTrue(Set(allRaw.map(\.clientRecordID)).isDisjoint(with: allDaily.map(\.clientRecordID)), scenario)
                    XCTAssertEqual(allDaily.filter { $0.typeCode == "steps" }.map(\.value),
                        opportunity == 1 ? [4_321] : [4_321, 5_432], scenario)
                    XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor, scenario)
                    let remaining = try fixture.pending()
                    XCTAssertTrue(remaining.isEmpty, scenario)
                    XCTAssertEqual(diagnostic.remainingPendingLaneCount, remaining.count, scenario)
                    XCTAssertTrue(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty, scenario)
                    print("ISSUE58_MATRIX \(scenario)")
                }
            }
        }
    }

    func testUnchangedRawAnchorDistinguishesEmptyAndMergedStatistics() async throws {
        for expectMergedDaily in [false, true].shuffled() {
            try await exerciseAutomaticStepsUnchangedAnchor(expectMergedDaily: expectMergedDaily)
        }
    }

    func testCursorlessAutomaticStepsRetriesIdenticalRawBytesBeforeDailyRepair() async throws {
        let fixture = try AutomaticStepsFaultFixture(hasInitialAnchor: false)
        defer { fixture.cleanUp() }
        fixture.projectRawSampleDay = true
        fixture.recorder.setFailedStepsSampleKinds(["raw_quantity"])
        var runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
        let pending = try fixture.admit(["steps"])
        let reason = AutomaticSyncReason.observerBatch(typeCodes: ["steps"])
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let automaticCursorKind = GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: reason)

        let queued = try outbox.pendingItems().map { try Data(contentsOf: $0.fileURL) }
        let batches = try queued.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(batches.flatMap(\.samples).compactMap { $0.metadata["sample_kind"] },
            ["raw_quantity"])
        XCTAssertTrue(fixture.dailyRequests.isEmpty)
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        XCTAssertEqual(try fixture.pending(), pending)
        let repairStart = try outbox.projectionRepairStart(
            receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            typeCodes: ["steps"]
        )
        XCTAssertNotNil(repairStart)
        XCTAssertFalse(try outbox.hasPendingGenerationRetirements(pending))
        XCTAssertNil(try fixture.stepCursor(kind: automaticCursorKind), "Enqueue alone cannot advance the anchor.")
        XCTAssertNil(try fixture.stepCursor())
        await runtime.automaticSyncRuntime.cancelAndWait()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()

        fixture.recorder.setFailedStepsSampleKinds([])
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
        runtime.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        XCTAssertEqual(try fixture.pending(), pending, "Relaunch must preserve the exact dirty generation.")
        XCTAssertFalse(try outbox.hasPendingGenerationRetirements(pending))
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: reason)

        XCTAssertEqual(Array(fixture.recorder.acceptedPayloads.prefix(queued.count)), queued)
        XCTAssertEqual(fixture.recorder.payloads, [try XCTUnwrap(queued.first)] + fixture.recorder.acceptedPayloads)
        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").map(\.value), [4_321])
        XCTAssertEqual(fixture.rawReadStarts.count, 1)
        XCTAssertEqual(fixture.dailyRequests, [["steps"]])
        XCTAssertEqual(try fixture.pending(), [:], "The ACK for the original daily transaction must retire Steps.")
        XCTAssertNil(try outbox.projectionRepairStart(
            receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            typeCodes: ["steps"]
        ), "The same ACK must settle the completed-day projection repair.")
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.stepCursor(kind: automaticCursorKind), fixture.currentAnchor)
        XCTAssertNil(try fixture.stepCursor(), "A one-day read must not checkpoint foreground history.")
    }

    func testCursorlessAutomaticStepsResumesRawProgressAfterDailyReadFailure() async throws {
        let fixture = try AutomaticStepsFaultFixture(hasInitialAnchor: false)
        defer { fixture.cleanUp() }
        fixture.projectRawSampleDay = true
        fixture.failStepsDailyRead = true
        var runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
        let pending = try fixture.admit(["steps"])
        let reason = AutomaticSyncReason.observerBatch(typeCodes: ["steps"])

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: reason)

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)
        XCTAssertEqual(try fixture.pending(), pending)
        XCTAssertEqual(fixture.rawReadStarts.count, 1)
        XCTAssertNotNil(fixture.rawReadStarts.first ?? nil)
        await runtime.automaticSyncRuntime.cancelAndWait()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()

        fixture.failStepsDailyRead = false
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: reason)

        XCTAssertEqual(fixture.rawReadStarts.count, 1)
        XCTAssertEqual(fixture.dailyRequests, [["steps"], ["steps"]])
        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").map(\.value), [4_321])
        XCTAssertTrue(try fixture.pending().isEmpty)
        XCTAssertNil(try fixture.stepCursor())

        _ = await runtime.viewModel.syncRecentStepCounts()
        let automaticStart = try XCTUnwrap(fixture.rawReadStarts.first ?? nil)
        let foregroundStart = try XCTUnwrap(fixture.rawReadStarts.last ?? nil)
        XCTAssertLessThan(foregroundStart, automaticStart, "Foreground must still read its wider history.")
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
    }

    func testAutomaticStepsDailyReadFailureKeepsGenerationAcrossRelaunch() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.failStepsDailyRead = true
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        let original = try fixture.admit(["steps"])

        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertTrue(fixture.dailyRequests.contains(["steps"]))
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)
        XCTAssertEqual(try fixture.pending(), original, "A raw ACK cannot cover the failed daily query.")
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.failStepsDailyRead = false
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        XCTAssertEqual(try fixture.pending(), original, "The original generation must survive reconstruction.")
        let rawReadsBeforeRetry = fixture.rawAnchors.count
        await runtime?.automaticSyncRuntime.runAutomaticSync(
            reason: .observerBatch(typeCodes: try fixture.pending().keys.sorted())
        )

        XCTAssertEqual(fixture.rawAnchors.count, rawReadsBeforeRetry, "The accepted raw proof survives a failed repair.")
        try assertStepsFaultCompletion(fixture)
    }

    func testAutomaticStepsRawReadFailureRetriesBothRepresentations() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.failRawRead = true
        let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        let original = try fixture.admit(["steps"])

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor])
        XCTAssertTrue(try fixture.acceptedSamples(kind: "raw_quantity").isEmpty)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertEqual(try fixture.pending(), original, "Daily availability cannot discharge a failed raw read.")

        fixture.failRawRead = false
        await runtime.automaticSyncRuntime.runAutomaticSync(
            reason: .observerBatch(typeCodes: try fixture.pending().keys.sorted())
        )

        XCTAssertEqual(fixture.rawAnchors, [fixture.previousAnchor, fixture.previousAnchor])
        try assertStepsFaultCompletion(fixture)
    }

    func testAutomaticStepsDailyReadFailureDoesNotBlockOtherSelectedDailyType() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let otherType = "basal_energy"
        XCTAssertTrue(HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(otherType))
        let entry = try XCTUnwrap(HealthKitTypeCatalog.entry(for: otherType))
        XCTAssertEqual(entry.objectKind, .quantity)
        XCTAssertEqual(entry.aggregation, .sum)
        XCTAssertEqual(entry.canonicalUnit, "kcal")
        fixture.failStepsDailyRead = true
        let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        XCTAssertTrue(runtime.viewModel.automaticSyncSelectedEligibleTypeCodes().contains(otherType))
        let selected = [otherType, "steps"]
        let original = try fixture.admit(selected)

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: selected))

        XCTAssertTrue(fixture.dailyRequests.contains(["steps"]))
        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        let otherSamples = try fixture.acceptedSamples(kind: "daily_aggregate").filter { $0.typeCode == otherType }
        XCTAssertEqual(otherSamples.map(\.value), [345])
        XCTAssertEqual(otherSamples.first?.unit, "kcal")
        let retained = try fixture.pending()
        XCTAssertEqual(retained, original.filter { $0.key == "steps" })
        XCTAssertNil(retained[otherType])

        fixture.failStepsDailyRead = false
        let dailyReadsBeforeRetry = fixture.dailyRequests.count
        await runtime.automaticSyncRuntime.runAutomaticSync(
            reason: .observerBatch(typeCodes: retained.keys.sorted())
        )

        XCTAssertEqual(Array(fixture.dailyRequests.dropFirst(dailyReadsBeforeRetry)), [["steps"]])
        XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").filter {
            $0.typeCode == otherType
        }.count, 1, "Retry must not broaden the retained Steps selection.")
        try assertStepsFaultCompletion(fixture)
    }

    func testAutomaticStepsRawTransportFailureKeepsGenerationAcrossRelaunch() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.recorder.setFailedStepsSampleKinds(["raw_quantity"])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        let original = try fixture.admit(["steps"])
        let schedulesBeforeFailure = fixture.declinedBackgroundSchedules

        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertTrue(try fixture.acceptedSamples(kind: "raw_quantity").isEmpty)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertEqual(try fixture.pending(), original)
        XCTAssertFalse(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty)
        XCTAssertGreaterThan(fixture.declinedBackgroundSchedules, schedulesBeforeFailure)
        let file = fixture.root.appendingPathComponent("diagnostics.json")
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: file, preferences: defaults)
        let lane = try XCTUnwrap(diagnostics.latestRecord?.causalChain?.lanes.first { $0.delivery == .failed })
        XCTAssertEqual(lane.timing?.stage, .callback)
        XCTAssertEqual(runtime?.viewModel.automaticSyncSettingsStore.lastRun?.succeeded, false)
        XCTAssertEqual(runtime?.viewModel.automaticSyncRunLine, "Last background sync was interrupted.")
        XCTAssertEqual(lane.timing?.response, .serverError)
        XCTAssertNotNil(lane.timing?.resumeToCallbackMS)
        XCTAssertNil(lane.timing?.callbackToAcceptanceMS)
        let stored = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(stored.contains("synthetic_failure"))
        XCTAssertFalse(stored.contains("responseBody"))
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.recorder.setFailedStepsSampleKinds([])
        fixture.failStepsDailyRead = true
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        runtime?.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertTrue(fixture.dailyRequests.contains(["steps"]))
        XCTAssertEqual(try fixture.pending(), original, "Restored raw ACK must not cover an uncollected daily representation.")
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)

        fixture.failStepsDailyRead = false
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        try assertStepsFaultCompletion(fixture)
    }

    func testAutomaticStepsDailyTransportFailureDoesNotRetireNewerGeneration() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.recorder.setFailedStepsSampleKinds(["daily_aggregate"])
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        let original = try fixture.admit(["steps"])
        let schedulesBeforeFailure = fixture.declinedBackgroundSchedules

        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)
        XCTAssertEqual(try fixture.pending(), original, "Queued daily data is not accepted coverage.")
        XCTAssertFalse(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty)
        XCTAssertGreaterThan(fixture.declinedBackgroundSchedules, schedulesBeforeFailure)
        let newer = try fixture.admit(["steps"])
        XCTAssertNotEqual(newer["steps"], original["steps"])
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.recorder.setFailedStepsSampleKinds([])
        fixture.failRawRead = true
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        runtime?.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        let rawReadsBeforeRetry = fixture.rawAnchors.count
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "daily_aggregate").filter { $0.typeCode == "steps" }.count, 1)
        XCTAssertEqual(fixture.rawAnchors.count, rawReadsBeforeRetry + 1)
        XCTAssertEqual(try fixture.pending(), newer, "Older daily ACK must not retire the newer failed raw generation.")

        fixture.failRawRead = false
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        try assertStepsFaultCompletion(fixture)
    }

    func testAutomaticStepsLegacyRawRetirementKeepsDailyObligationAcrossRelaunch() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.recorder.setFailedStepsSampleKinds(["raw_quantity"])
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        let original = try fixture.admit(["steps"])

        // The old dispatcher invoked this unchanged public worker with its Steps marker.
        // Persist through the real enqueue path; do not edit queue/cursor state afterward.
        let queuedRaw = await runtime?.automaticSyncRuntime.viewModel.syncRecentStepCounts(
            executionMode: .automatic,
            pendingGenerationRetirements: original
        )
        XCTAssertEqual(queuedRaw, true)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        let legacyOutbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        XCTAssertFalse(try legacyOutbox.pendingItems().isEmpty)
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(
            contentsOf: legacyOutbox.directoryURL.appendingPathComponent(".enqueue-transaction")
        )) as? [String: Any])
        XCTAssertEqual(journal["version"] as? Int, 2)
        let transactions = try XCTUnwrap(journal["transactions"] as? [[String: Any]])
        XCTAssertEqual(transactions.count, 1)
        let transaction = try XCTUnwrap(transactions.first)
        XCTAssertEqual(transaction["pendingGenerationRetirements"] as? [String: Int], original)
        XCTAssertNil(transaction["stepsRawAndDailyCoverage"])
        let checkpoint = try XCTUnwrap(transaction["cursorCheckpoint"] as? [String: Any])
        XCTAssertEqual(checkpoint["cursorKind"] as? String, StepCountSyncBatchFactory.anchoredCursorKind)
        XCTAssertTrue(fixture.dailyRequests.isEmpty)
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.recorder.setFailedStepsSampleKinds([])
        fixture.failStepsDailyRead = true
        runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true)
        runtime?.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))

        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertTrue(fixture.dailyRequests.contains(["steps"]), "An inherited raw retirement marker cannot stand for daily collection.")
        XCTAssertEqual(try fixture.pending(), original, "Legacy raw ACK must retain its unfulfilled daily Steps obligation.")
        XCTAssertTrue(try fixture.acceptedSamples(kind: "daily_aggregate").isEmpty)

        fixture.failStepsDailyRead = false
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        try assertStepsFaultCompletion(fixture)
    }

    private func makeStepsFaultRuntime(
        _ fixture: AutomaticStepsFaultFixture,
        inlineControl: Bool = false, realUploads: Bool = false, eligibleTypeCodes: [String]? = nil,
        automaticSyncPlatform: AutomaticSyncRuntime.Platform? = nil,
        platformBackgroundPayloadDrain: (@MainActor () async -> Bool)? = nil
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        if automaticSyncPlatform != nil {
            let calendar = Calendar.current
            let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1,
                to: calendar.startOfDay(for: Date())))
            fixture.sampleStart = yesterday.addingTimeInterval(3_600)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        // These scenarios model an active companion quantity with no new raw changes.
        if eligibleTypeCodes?.contains("basal_energy") != false {
            let cursors = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
            try cursors.savePackedAnchors([.init(
                receiverIdentity: fixture.receiverBindingID, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy"),
                cursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 41)), hasRawRecords: true
            )])
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        fixture.sessions.append(session)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let schedule: @MainActor () async throws -> DirectUploadPublication = {
            await fixture.beforeBackgroundSchedule?()
            guard fixture.acceptBackgroundHandoff else { return fixture.declineBackgroundScheduling() }
            let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
            let settings = fixture.makeSettingsStore(defaults: defaults)
            let owned = Set(fixture.startedIDs)
            let fresh = try outbox.directUploadWindow(
                outbox.pendingItems(), generation: settings.receiverSettingsGenerationToken,
                owned: owned, limit: BackgroundOutboxUploadPlanner.defaultMaxTaskCount - owned.count
            ).map(\.id)
            XCTAssertTrue(owned.isDisjoint(with: fresh))
            fixture.startedIDs += fresh
            return .init(resumed: Set(fresh))
        }
        let viewModel = try makeViewModel(
            root: fixture.root,
            defaults: defaults,
            settingsStore: fixture.makeSettingsStore(defaults: defaults),
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: fixture.pairingPendingStore,
                installationIDStore: fixture.installationStore,
                cancellationStore: fixture.pairingCancellationStore,
                installationIDGenerator: { "synthetic-steps-fault-installation" }
            ),
            outbox: try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")),
            receiverClient: ReceiverClient(session: session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                fileURL: fixture.root.appendingPathComponent("diagnostics.json"), preferences: defaults
            ),
            readAnchoredStepChanges: { anchor, start, receivedAt in
                await fixture.beforeRawRead?()
                return try fixture.readRaw(anchor: anchor, start: start, receivedAt: receivedAt)
            },
            automaticSyncEligibleTypeCodesForTesting: eligibleTypeCodes,
            readDailyActivityAggregates: { types, start, end, calendar in
                try fixture.readDaily(types: types, start: start, end: end, calendar: calendar)
            },
            scheduleDirectBackgroundUploads: realUploads ? nil : schedule,
            platformBackgroundPayloadDrain: platformBackgroundPayloadDrain,
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                try fixture.beforeQuantityRead?()
                fixture.quantityReadAnchors.append(anchor)
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode, samples: [], deletedSamples: [],
                    anchorCursorValue: try anchor ?? HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 0)),
                    windowStart: start ?? now, windowEnd: now
                )
            },
            requestProjectionReadAuthorization: { types in
                XCTAssertEqual(types, ["steps"])
            }
        )
        if inlineControl { viewModel.directExecutionContext = { _, _ in .activeForeground } }
        await viewModel.bootstrap()
        return HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel, automaticSyncPlatform: automaticSyncPlatform
        )
    }

    private func assertStepsFaultCompletion(_ fixture: AutomaticStepsFaultFixture) throws {
        XCTAssertEqual(try fixture.acceptedSamples(kind: "raw_quantity").map(\.value), [17])
        let daily = try fixture.acceptedSamples(kind: "daily_aggregate").filter { $0.typeCode == "steps" }
        XCTAssertFalse(daily.isEmpty, "Completion requires an accepted merged daily Steps payload.")
        let expected = try XCTUnwrap(fixture.completedStepsDay)
        for sample in daily {
            XCTAssertEqual(sample.value, 4_321)
            XCTAssertEqual(sample.unit, "count")
            XCTAssertEqual(sample.startTime, HealthBridgeUTCFormatter.string(from: expected.dayStart))
            XCTAssertEqual(sample.endTime, HealthBridgeUTCFormatter.string(from: expected.dayEnd))
            XCTAssertEqual(sample.metadata["aggregation"], "daily_sum")
            XCTAssertEqual(sample.metadata["aggregation_completeness"], "complete")
            XCTAssertEqual(sample.metadata["source_resolution"], "healthkit_statistics_merged_sources")
            XCTAssertEqual(sample.metadata["calendar_day"], expected.calendarDay)
            XCTAssertEqual(sample.metadata["time_zone_identifier"], expected.timeZoneIdentifier)
            let day = try XCTUnwrap(expected.calendarDay).replacingOccurrences(of: "-", with: "")
            XCTAssertEqual(sample.clientRecordID, "hk-daily-activity-steps-\(day)")
        }
        XCTAssertEqual(try fixture.stepCursor(), fixture.currentAnchor)
        XCTAssertTrue(try fixture.pending().isEmpty)
        XCTAssertTrue(try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty)
    }

    private func exerciseAutomaticStepsUnchangedAnchor(expectMergedDaily: Bool) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticStepsTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "AutomaticStepsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-steps-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let backgroundSyncStore = BackgroundSyncSettingsStore(userDefaults: defaults)
        try backgroundSyncStore.setEnabledDurably(true)
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        let previousAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 41))
        let currentAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 42))
        let cursorStore = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        try cursorStore.saveCursorValue(
            previousAnchor,
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        )
        CoreLaneUploadProofStore(userDefaults: defaults).markUploadedRecords(
            lane: .steps, receiverBindingID: receiverBindingID
        )
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let recorder = PayloadFenceNetworkRecorder()
        PayloadFenceURLProtocol.networkRecorder = recorder
        defer { PayloadFenceURLProtocol.networkRecorder = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var rawReadCount = 0
        var dailyReadCount = 0
        var statisticsWindows: [HealthBridgeTimeWindow] = []
        var unchangedRun = false
        var expectedCompletedDay: HealthKitDailyActivityAggregate?
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { "synthetic-steps-installation" }
            ),
            outbox: outbox,
            receiverClient: ReceiverClient(session: session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                fileURL: root.appendingPathComponent("diagnostics.json")
            ),
            readAnchoredStepChanges: { anchor, predicateStart, receivedAt in
                rawReadCount += 1
                XCTAssertEqual(anchor, unchangedRun ? currentAnchor : previousAnchor)
                XCTAssertNil(predicateStart)
                let start = receivedAt.addingTimeInterval(-120)
                return HealthKitAnchoredStepChanges(
                    stepSamples: unchangedRun ? [] : [HealthKitStepSampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000058")),
                        start: start,
                        end: receivedAt.addingTimeInterval(-60),
                        count: 17
                    )],
                    deletedStepSamples: [],
                    anchorCursorValue: currentAnchor,
                    windowStart: start,
                    windowEnd: receivedAt
                )
            },
            automaticSyncEligibleTypeCodesForTesting: ["steps"],
            readDailyActivityAggregates: { typeCodes, start, end, calendar in
                dailyReadCount += 1
                statisticsWindows.append(HealthBridgeTimeWindow(
                    startTime: HealthBridgeUTCFormatter.string(from: start),
                    endTime: HealthBridgeUTCFormatter.string(from: end)
                ))
                XCTAssertEqual(typeCodes, ["steps"])
                XCTAssertEqual(calendar.timeZone, Calendar.current.timeZone)
                guard unchangedRun, expectMergedDaily else { return [] }
                let today = calendar.startOfDay(for: end)
                let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
                let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
                XCTAssertLessThanOrEqual(start, yesterday)
                let formatter = DateFormatter()
                formatter.calendar = calendar
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = calendar.timeZone
                formatter.dateFormat = "yyyy-MM-dd"
                let completedDay = HealthKitDailyActivityAggregate(
                    typeCode: "steps", dayStart: yesterday, dayEnd: today, value: 4_321,
                    calendarDay: formatter.string(from: yesterday),
                    timeZoneIdentifier: calendar.timeZone.identifier
                )
                expectedCompletedDay = completedDay
                return [completedDay, HealthKitDailyActivityAggregate(
                    typeCode: "steps", dayStart: today, dayEnd: tomorrow, value: 99,
                    isComplete: false,
                    calendarDay: formatter.string(from: today),
                    timeZoneIdentifier: calendar.timeZone.identifier
                )]
            }
        )
        await viewModel.bootstrap()
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel)
        XCTAssertTrue(viewModel.automaticSyncSelectedEligibleTypeCodes().contains("steps"))
        let dailyCursorBefore = try cursorStore.cursorValue(
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        )
        try backgroundSyncStore.markPendingObserverTypeCodes(["steps"])
        let firstGeneration = try backgroundSyncStore.loadPendingObserverTypeCodeGenerations()
        XCTAssertNotNil(firstGeneration["steps"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)

        let firstBatches = try recorder.payloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(firstBatches.count, 2)
        let rawBatch = try XCTUnwrap(firstBatches.first)
        XCTAssertEqual(rawBatch.samples.count, 1)
        let rawSample = try XCTUnwrap(rawBatch.samples.first)
        XCTAssertEqual(rawSample.typeCode, "steps")
        XCTAssertEqual(rawSample.value, 17)
        XCTAssertEqual(rawSample.metadata["sample_kind"], "raw_quantity")
        XCTAssertEqual(rawBatch.sync.cursors.first?.cursorKind, StepCountSyncBatchFactory.anchoredCursorKind)
        XCTAssertEqual(try cursorStore.cursorValue(
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), currentAnchor)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try backgroundSyncStore.loadPendingObserverTypeCodeGenerations(), firstGeneration)
        XCTAssertEqual(try BackgroundSyncSettingsStore(userDefaults: defaults)
            .loadPendingObserverTypeCodeGenerations(), firstGeneration)
        let unknownBatch = try XCTUnwrap(firstBatches.last)
        XCTAssertTrue(unknownBatch.samples.isEmpty)
        XCTAssertTrue(unknownBatch.deletedRecords.isEmpty)
        XCTAssertTrue(unknownBatch.workouts.isEmpty)
        XCTAssertTrue(unknownBatch.sleepSessions.isEmpty)
        XCTAssertEqual(unknownBatch.sync.cursors.map(\.cursorKind), ["daily_projection_observation:steps"])
        let rawObservation = try issue63Observation(in: rawBatch)
        let unknownObservation = try issue63Observation(in: unknownBatch)
        XCTAssertEqual(unknownObservation.typeCode, "steps")
        XCTAssertFalse(unknownObservation.namespace.isEmpty)
        XCTAssertEqual(rawObservation.namespace, unknownObservation.namespace)
        XCTAssertGreaterThan(rawObservation.sequence, 0)
        XCTAssertGreaterThan(unknownObservation.sequence, rawObservation.sequence)
        XCTAssertNil(rawObservation.statisticsWindow)
        XCTAssertEqual(rawObservation.rawIntervals.count, 1)
        let rawInterval = try XCTUnwrap(rawObservation.rawIntervals.first)
        XCTAssertEqual(rawInterval.clientRecordID, rawSample.clientRecordID)
        XCTAssertEqual(rawInterval.startTime, rawSample.startTime)
        XCTAssertEqual(rawInterval.endTime, rawSample.endTime)
        XCTAssertTrue(unknownObservation.rawIntervals.isEmpty)
        XCTAssertEqual(unknownObservation.statisticsWindow, try XCTUnwrap(statisticsWindows.first))
        XCTAssertEqual(try cursorStore.cursorValue(
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        ), dailyCursorBefore)

        unchangedRun = true
        let dailyReadsBefore = dailyReadCount
        try backgroundSyncStore.markPendingObserverTypeCodes(["steps"])
        let secondGeneration = try backgroundSyncStore.loadPendingObserverTypeCodeGenerations()
        XCTAssertGreaterThan(try XCTUnwrap(secondGeneration["steps"]), try XCTUnwrap(firstGeneration["steps"]))
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)

        XCTAssertEqual(rawReadCount, 2)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try cursorStore.cursorValue(
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), currentAnchor)
        let laterBatches = try recorder.payloads.dropFirst(firstBatches.count).map {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0)
        }
        if expectMergedDaily {
            XCTAssertTrue(try backgroundSyncStore.loadPendingObserverTypeCodeGenerations().isEmpty)
            XCTAssertGreaterThan(dailyReadCount, dailyReadsBefore, "An unchanged raw anchor still requires merged daily statistics.")
            XCTAssertEqual(laterBatches.count, 1, "The Steps generation must not retire without delivering its completed-day total.")
            let dailyBatch = try XCTUnwrap(laterBatches.first, "Missing accepted daily Steps payload after the unchanged raw read.")
            let completedDay = try XCTUnwrap(expectedCompletedDay)
            XCTAssertEqual(dailyBatch.samples.count, 1, "Today must not be emitted as a complete day.")
            let sample = try XCTUnwrap(dailyBatch.samples.first)
            XCTAssertEqual(sample.typeCode, "steps")
            XCTAssertEqual(sample.unit, "count")
            XCTAssertEqual(sample.value, 4_321)
            XCTAssertNotEqual(sample.value, rawSample.value)
            XCTAssertEqual(sample.startTime, HealthBridgeUTCFormatter.string(from: completedDay.dayStart))
            XCTAssertEqual(sample.endTime, HealthBridgeUTCFormatter.string(from: completedDay.dayEnd))
            XCTAssertEqual(sample.metadata["sample_kind"], "daily_aggregate")
            XCTAssertEqual(sample.metadata["aggregation"], "daily_sum")
            XCTAssertEqual(sample.metadata["aggregation_completeness"], "complete")
            XCTAssertEqual(sample.metadata["source_resolution"], "healthkit_statistics_merged_sources")
            XCTAssertEqual(sample.metadata["calendar_day"], completedDay.calendarDay)
            XCTAssertEqual(sample.metadata["time_zone_identifier"], completedDay.timeZoneIdentifier)
            XCTAssertEqual(sample.clientRecordID, "hk-daily-activity-steps-\(try XCTUnwrap(completedDay.calendarDay).replacingOccurrences(of: "-", with: ""))")
            XCTAssertEqual(dailyBatch.sync.cursors.first?.cursorKind, DailyActivityAggregateSyncPolicy.cursorKind)
            let completedObservation = try issue63Observation(in: dailyBatch)
            XCTAssertEqual(completedObservation.namespace, unknownObservation.namespace)
            XCTAssertGreaterThan(completedObservation.sequence, unknownObservation.sequence)
        } else {
            XCTAssertEqual(dailyReadCount, 2)
            XCTAssertEqual(laterBatches.count, 1)
            let laterUnknown = try XCTUnwrap(laterBatches.first)
            XCTAssertTrue(laterUnknown.samples.isEmpty)
            XCTAssertTrue(laterUnknown.deletedRecords.isEmpty)
            XCTAssertTrue(laterUnknown.workouts.isEmpty)
            XCTAssertTrue(laterUnknown.sleepSessions.isEmpty)
            XCTAssertEqual(laterUnknown.sync.cursors.map(\.cursorKind), ["daily_projection_observation:steps"])
            let laterObservation = try issue63Observation(in: laterUnknown)
            XCTAssertEqual(laterObservation.typeCode, "steps")
            XCTAssertEqual(laterObservation.namespace, unknownObservation.namespace)
            XCTAssertGreaterThan(laterObservation.sequence, unknownObservation.sequence)
            XCTAssertTrue(laterObservation.rawIntervals.isEmpty)
            XCTAssertEqual(laterObservation.statisticsWindow, try XCTUnwrap(statisticsWindows.last))
            XCTAssertEqual(try backgroundSyncStore.loadPendingObserverTypeCodeGenerations(), secondGeneration)
            XCTAssertEqual(try BackgroundSyncSettingsStore(userDefaults: defaults)
                .loadPendingObserverTypeCodeGenerations(), secondGeneration)
            XCTAssertEqual(try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
            ), dailyCursorBefore)
        }
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testDidFinishLaunchingPreparesHealthKitObserversBeforeAsyncBootstrap() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ColdLaunchObserverPreparationTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ColdLaunchObserverPreparationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        let bootstrapEntered = expectation(description: "async bootstrap entered")
        let blocker = BlockingBootstrapCleanup(
            onStart: { bootstrapEntered.fulfill() },
            onCancel: {}
        )
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: try FileOutbox(directory: root.appendingPathComponent("outbox")),
            cancelInheritedLegacyUploads: { await blocker.wait() }
        )
        var observerPreparationCompleted = false
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel,
            backgroundLaunchPreparation: {
                observerPreparationCompleted = true
            }
        )
        XCTAssertTrue(runtime.automaticSyncRuntime.viewModel === viewModel)
        let delegate = HealthBridgeBackgroundURLSessionAppDelegate(
            applicationRuntime: runtime
        )

        let didFinish = delegate.application(
            UIApplication.shared,
            didFinishLaunchingWithOptions: nil
        )

        XCTAssertTrue(didFinish)
        XCTAssertTrue(observerPreparationCompleted)
        let entry = await XCTWaiter.fulfillment(of: [bootstrapEntered], timeout: 2)
        XCTAssertEqual(entry, .completed)
        guard entry == .completed else {
            blocker.release()
            return
        }
        let joinedBootstrap = Task { @MainActor in
            await runtime.bootstrap()
        }
        blocker.release()
        await joinedBootstrap.value
    }

    func testExpiredGrantsCancelColdBootstrapAndRearm() async throws {
        for processing in [false, true] {
            let fixture = try NutritionFixture()
            defer { fixture.cleanup() }
            let background = BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
            try background.setEnabledDurably(true)
            try background.markPendingObserverTypeCodes(["steps"])
            let pending = try background.loadPendingObserverTypeCodeGenerations()
            CompanionHealthPermissionRequestStore(userDefaults: fixture.defaults).recordCompletedRequest(
                runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                    forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
                )
            )
            let entered = expectation(description: "Grant reached inherited upload cleanup")
            let cancelled = expectation(description: "Expiration reached the bootstrap owner")
            let gate = BlockingBootstrapCleanup(onStart: { entered.fulfill() }, onCancel: { cancelled.fulfill() })
            defer { gate.release() }
            let vm = try makeViewModel(
                root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
                pairingStateStore: fixture.pairing, outbox: fixture.outbox, receiverClient: fixture.client,
                automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                    fileURL: fixture.root.appendingPathComponent("diagnostics.json")
                ),
                readAnchoredStepChanges: { _, _, _ in
                    XCTFail("An expired grant must never start a read")
                    throw CancellationError()
                },
                automaticSyncEligibleTypeCodesForTesting: ["steps"],
                cancelInheritedLegacyUploads: { await gate.wait() }, platformBackgroundPayloadDrain: { true }
            )
            var schedules = 0
            var grants = 0
            let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: vm, automaticSyncPlatform: .init(
                scheduleRefresh: { _ in schedules += 1 }, cancelRefresh: {}, consumeRefresh: { grants += 1 },
                setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
            ))
            let task = Task { @MainActor in
                if processing {
                    let success = await runtime.automaticSyncRuntime.handleDirectProcessing()
                    XCTAssertFalse(success)
                } else {
                    await runtime.handleBackgroundRefresh()
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertEqual(schedules, processing ? 0 : 1)
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            // Expiration rearms through the shared retry scheduler after bootstrap exits.
            BackgroundRefreshScheduler.simulateColdLaunch()
            var retries = 0
            BackgroundRefreshScheduler.submitRefreshForTesting = { _ in retries += 1 }
            BackgroundRefreshScheduler.submitProcessingForTesting = { _ in retries += 1 }
            defer {
                BackgroundRefreshScheduler.submitRefreshForTesting = nil
                BackgroundRefreshScheduler.submitProcessingForTesting = nil
                BackgroundRefreshScheduler.simulateColdLaunch()
            }
            #endif
            task.cancel()
            await fulfillment(of: [cancelled], timeout: 5)
            gate.release()
            await task.value
            await vm.waitForBootstrapAndForegroundWork()
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            await BackgroundRefreshScheduler.finishSubmissions()
            XCTAssertEqual(retries, 1)
            #endif
            XCTAssertEqual(grants, processing ? 0 : 1)
            XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
            XCTAssertFalse(vm.automaticSyncOwnerIsActive)
            XCTAssertTrue(fixture.receiver.routes.isEmpty)
            XCTAssertEqual(try background.loadPendingObserverTypeCodeGenerations(), pending)
            await runtime.automaticSyncRuntime.cancelAndWait()
        }
    }

    func testApplicationRuntimeCoalescesBackgroundAndVisibleBootstrapOnOneViewModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApplicationRuntimeTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ApplicationRuntimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        let entered = expectation(description: "application-owned bootstrap entered")
        let recorder = BootstrapInvocationRecorder()
        let blocker = BlockingBootstrapCleanup(
            onStart: {
                recorder.recordInvocation()
                entered.fulfill()
            },
            onCancel: {}
        )
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: try FileOutbox(directory: root.appendingPathComponent("outbox")),
            cancelInheritedLegacyUploads: { await blocker.wait() }
        )
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel)
        let delegate = HealthBridgeBackgroundURLSessionAppDelegate(
            applicationRuntime: runtime
        )

        let backgroundLaunch = Task { @MainActor in
            await runtime.bootstrap()
        }
        let entry = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(entry, .completed)
        guard entry == .completed else {
            backgroundLaunch.cancel()
            return
        }
        let visibleLaunch = Task { @MainActor in
            await runtime.bootstrap()
        }
        await Task.yield()
        blocker.release()
        await backgroundLaunch.value
        await visibleLaunch.value

        XCTAssertTrue(runtime.viewModel === viewModel)
        XCTAssertTrue(delegate.applicationRuntime === runtime)
        XCTAssertEqual(recorder.invocationCount, 1)
    }

    func testAutomaticSyncOwnerPublishesOneCoarseSyncingState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticSyncOwnerUIStateTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "AutomaticSyncOwnerUIStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: try FileOutbox(directory: root.appendingPathComponent("outbox"))
        )
        var observedStates: [Bool] = []
        let observation = viewModel.$automaticSyncOwnerIsActive.sink {
            observedStates.append($0)
        }

        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        withExtendedLifetime(observation) {}

        XCTAssertEqual(observedStates, [false, true, false])
        XCTAssertFalse(viewModel.syncPresentationIsActive)

        let uploader = BackgroundURLSessionOutboxUploader.shared
        uploader.setAutomaticContinuationAdmissionOpen(true)
        defer { uploader.setAutomaticContinuationAdmissionOpen(false) }
        runtime.automaticSyncRuntime.stopAdmission()
        XCTAssertFalse(uploader.automaticContinuationAdmissionIsOpen)
    }

    func testStaleSleepRecoveryDoesNotBlockLaterStepsQuery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticSleepBootstrapFIFOTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "AutomaticSleepBootstrapFIFOTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-sleep-fifo-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let currentGeneration = settingsStore.receiverSettingsGenerationToken
        let staleGeneration = "g0"
        XCTAssertNotEqual(currentGeneration, staleGeneration)

        let backgroundSyncStore = BackgroundSyncSettingsStore(userDefaults: defaults)
        try backgroundSyncStore.setEnabledDurably(true)
        try backgroundSyncStore.markPendingObserverTypeCodes(["sleep_analysis", "steps"])
        XCTAssertEqual(backgroundSyncStore.pendingObserverTypeCodes, ["sleep_analysis", "steps"])
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )

        let installationID = "synthetic-sleep-fifo-installation"
        let sleepSourceKey = "apple_health.phone.\(installationID)"
        let sleepStore = try FileSleepSyncManifestStore(
            fileURL: root.appendingPathComponent("sleep.json")
        )
        let staleReservation = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: staleGeneration,
            historyDepth: .allAvailable,
            historyStartDate: nil,
            sourceKey: sleepSourceKey,
            baselineResetEpoch: 1,
            identityNamespace: try XCTUnwrap(
                UUID(uuidString: "00000000-0000-0000-0000-000000000001")
            )
        )
        let staleTransition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: staleReservation,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [],
                deletedSamples: [],
                anchorCursorValue: "synthetic-stale-sleep-anchor",
                receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            receiverSettingsGeneration: staleGeneration,
            historyDepth: .allAvailable,
            historyStartDate: nil,
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        try sleepStore.saveManifest(staleTransition.manifest)
        try sleepStore.savePendingTransition(SleepSyncPendingTransition(
            payload: try HealthBridgeBatchEncoder().encode(staleTransition.batch),
            manifest: staleTransition.manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: staleGeneration,
            outboxItemID: "missing-synthetic-sleep-payload.json"
        ))

        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        let cursorStore = try FileSyncCursorStore(
            fileURL: root.appendingPathComponent("cursors.json")
        )
        try cursorStore.saveCursorValue(
            "synthetic-malformed-steps-anchor",
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        )
        CoreLaneUploadProofStore(userDefaults: defaults).markUploadedRecords(
            lane: .steps,
            receiverBindingID: receiverBindingID
        )
        let networkRecorder = PayloadFenceNetworkRecorder()
        networkRecorder.setBeforeResponse { payload, acceptedCount in
            guard acceptedCount == 0 else { return }
            let manifest = try JSONDecoder().decode(
                SleepSyncManifest.self, from: Data(contentsOf: root.appendingPathComponent("sleep.json")))
            let pending = try JSONDecoder().decode(
                SleepSyncPendingTransition.self,
                from: Data(contentsOf: root.appendingPathComponent("sleep.json.pending")))
            XCTAssertEqual(manifest.receiverSettingsGeneration, currentGeneration)
            XCTAssertNil(manifest.anchorCursorValue, "No durable anchor may advance before ACK.")
            XCTAssertEqual(pending.payload, payload)
            XCTAssertEqual(pending.connectionGeneration, currentGeneration)
            XCTAssertEqual(pending.receiverBindingID, receiverBindingID)
        }
        PayloadFenceURLProtocol.networkRecorder = networkRecorder
        defer { PayloadFenceURLProtocol.networkRecorder = nil }
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [PayloadFenceURLProtocol.self]
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { installationID }
            ),
            outbox: outbox,
            receiverClient: ReceiverClient(
                session: URLSession(configuration: sessionConfiguration)
            ),
            readAnchoredSleepChanges: { _, _, receivedAt in
                HealthKitAnchoredSleepChanges(
                    addedSamples: [],
                    deletedSamples: [],
                    anchorCursorValue: "synthetic-bootstrap-sleep-anchor",
                    receivedAt: receivedAt
                )
            },
            automaticSyncEligibleTypeCodesForTesting: ["sleep_analysis", "steps"]
        )
        await viewModel.bootstrap()
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel)

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)

        let replacementManifest = try XCTUnwrap(sleepStore.loadManifest())
        XCTAssertEqual(replacementManifest.receiverSettingsGeneration, currentGeneration)
        XCTAssertEqual(
            replacementManifest.anchorCursorValue,
            "synthetic-bootstrap-sleep-anchor"
        )
        XCTAssertNil(try sleepStore.loadPendingTransition())
        let acceptedBatches = try networkRecorder.acceptedPayloads.map {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0)
        }
        XCTAssertTrue(acceptedBatches.contains {
            $0.sync.cursors.contains { $0.cursorValue == "synthetic-bootstrap-sleep-anchor" }
        })
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertGreaterThan(networkRecorder.invocationCount, 0)

        try backgroundSyncStore.markPendingObserverTypeCodes(["sleep_analysis", "steps"])
        // The failed lane is normally oldest. Explicitly put recovery first
        // to exercise the subsequent read within the same snapshot.
        try backgroundSyncStore.recordAttempt(AutomaticReadJob("steps"), in: backgroundSyncStore.pendingObserverTypeCodes
        )
        var processedTypeCodes: [String] = []
        let engine = AutomaticSyncEngine(
            pendingStore: backgroundSyncStore,
            processType: { typeCode, pendingGenerations in
                processedTypeCodes.append(typeCode)
                return await viewModel.processAutomaticSyncType(
                    typeCode,
                    pendingGenerations: pendingGenerations
                )
            }
        )
        try await engine.requestRun(
            reason: .observerBatch(typeCodes: ["sleep_analysis", "steps"])
        )

        let committedManifest = try XCTUnwrap(sleepStore.loadManifest())
        XCTAssertEqual(committedManifest.receiverSettingsGeneration, currentGeneration)
        XCTAssertEqual(
            committedManifest.anchorCursorValue,
            "synthetic-bootstrap-sleep-anchor"
        )
        let currentTransition = try XCTUnwrap(sleepStore.loadPendingTransition())
        XCTAssertEqual(currentTransition.connectionGeneration, currentGeneration)
        XCTAssertEqual(
            currentTransition.manifest.receiverSettingsGeneration,
            currentGeneration
        )
        let currentOutboxItemID = try XCTUnwrap(currentTransition.outboxItemID)
        XCTAssertNotNil(try outbox.pendingItem(id: currentOutboxItemID))
        XCTAssertEqual(processedTypeCodes, ["sleep_analysis", "steps"])
        XCTAssertTrue(
            viewModel.statusMessage.hasPrefix(
                "Step sync failed: HealthKit anchor cursor was not valid base64."
            ),
            "The later Steps lane must reach its real query path while automatic Sleep finalizes receiver acceptance."
        )
    }

    func testAutomaticSyncDiagnosticStorePersistsCancellationInIOSContainers() async throws {
        let manager = FileManager.default
        let applicationSupport = try XCTUnwrap(
            manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        )
        for (label, base) in [
            ("temporary", manager.temporaryDirectory),
            ("application-support", applicationSupport),
        ] {
            let root = base
                .appendingPathComponent("HealthBridgeCompanionAppTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? manager.removeItem(at: root) }
            let probe = DiagnosticProtectionProbe()
            let store = AutomaticSyncDiagnosticStore(
                fileURL: root.appendingPathComponent("diagnostics.json"), fileManager: probe
            )
            let draft = AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh)
            draft.noteFailure(.classified(stage: .unknown, isCancellation: true))
            draft.noteCompletion(.interrupted)

            XCTAssertTrue(store.recordFinal(draft.record), label)
            // This read runs behind any deferred checkpoint on the store's serial queue.
            _ = await store.loadPresentation(timings: false)
            XCTAssertEqual(store.latestRecord?.failure?.category, .cancellation, label)
            XCTAssertEqual(probe.protectedPaths.first, root.path)
            XCTAssertEqual(probe.protectedPaths.count, 2)
            // Publication moves the already protected temporary file into place.
            let published = try manager.attributesOfItem(atPath: store.fileURL.path)
            XCTAssertEqual(published[.systemFileNumber] as? NSNumber, try XCTUnwrap(probe.protectedFileNumber))
            XCTAssertEqual(published[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
    }

    func testCancelledBackgroundHandlerFinalizesWithoutBootstrapOrMutatingFIFOAndCursors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "BackgroundHandlerCancellation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ReceiverSettingsStore(
            userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true }
        )
        try settings.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-cancellation-credential", rotateBindingID: true
        )
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        try enqueueSyntheticItems(count: 3, in: outbox, receiverBindingID: binding)
        let before = try outbox.pendingItems()
        let payloads = try before.map { try Data(contentsOf: $0.fileURL) }
        let cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        try cursors.saveCursorValue("synthetic-progress", receiverBindingID: binding, sourceKey: "steps", cursorKind: "anchor")
        let background = BackgroundSyncSettingsStore(userDefaults: defaults)
        try background.markPendingObserverTypeCodes(["sleep_analysis", "steps"])
        let generations = try background.loadPendingObserverTypeCodeGenerations()
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: root.appendingPathComponent("diagnostics.json"))
        let viewModel = try makeViewModel(
            root: root, defaults: defaults, settingsStore: settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: outbox,
            automaticSyncDiagnosticStore: diagnostics,
            cancelInheritedLegacyUploads: {
                XCTFail("An already expired handler must not start bootstrap payload cleanup")
                return BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true)
            }
        )
        let entered = expectation(description: "before real background handler")
        let returned = expectation(description: "real handler returned after cancellation finalization")
        var resume: CheckedContinuation<Void, Never>?
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel)
        let task = Task { @MainActor in
            await withCheckedContinuation { resume = $0; entered.fulfill() }
            await runtime.handleBackgroundRefresh()
            XCTAssertEqual(background.lastRun?.outcome, .interrupted)
            XCTAssertEqual(background.lastRun?.succeeded, false)
            XCTAssertEqual(viewModel.automaticSyncRunLine, "Last background sync was interrupted.")
            XCTAssertEqual(diagnostics.latestRecord?.failure?.category, .cancellation)
            returned.fulfill()
        }
        let entry = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(entry, .completed)
        guard entry == .completed else { task.cancel(); return }
        task.cancel()
        resume?.resume()
        let exit = await XCTWaiter.fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(exit, .completed)
        guard exit == .completed else { return }
        await task.value
        XCTAssertEqual(try outbox.pendingItems(), before)
        XCTAssertEqual(try before.map { try Data(contentsOf: $0.fileURL) }, payloads)
        XCTAssertEqual(try cursors.cursorValue(receiverBindingID: binding, sourceKey: "steps", cursorKind: "anchor"), "synthetic-progress")
        XCTAssertEqual(try background.loadPendingObserverTypeCodeGenerations(), generations)
        XCTAssertNil(background.lastTaskSchedule, "Disabled automatic sync must not submit a request")
    }

    private final class DiagnosticFiles: FileManager, @unchecked Sendable {
        let entered = XCTestExpectation(description: "Diagnostic I/O reached utility queue")
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var reads = 0
        private var writes = 0
        private var onMain = false
        var counts: (reads: Int, writes: Int, onMain: Bool) { lock.withLock { (reads, writes, onMain) } }
        var stallRead = false
        var stallWrite = false
        var stallMove = false
        var stallReplacement = false

        override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
            // The replacement is installed but still under fileLock until verification ends.
            if stallReplacement, path.hasSuffix("/diagnostics.json"), !Thread.isMainThread {
                stallReplacement = false
                entered.fulfill()
                if release.wait(timeout: .now() + 5) == .timedOut { XCTFail("Recovery waited for the writer") }
            }
            return try super.attributesOfItem(atPath: path)
        }

        override func moveItem(at source: URL, to destination: URL) throws {
            if stallMove && destination.lastPathComponent == "diagnostics.json" {
                entered.fulfill()
                if release.wait(timeout: .now() + 5) == .timedOut { XCTFail("Revocation waited on commit") }
            }
            try super.moveItem(at: source, to: destination)
        }

        private func observe(write: Bool) {
            let stall = lock.withLock {
                if write { writes += 1 } else { reads += 1 }
                onMain = onMain || Thread.isMainThread
                return write ? stallWrite && writes == 1 : stallRead && reads == 1
            }
            guard stall else { return }
            entered.fulfill()
            guard !Thread.isMainThread else { return }
            if release.wait(timeout: .now() + 15) == .timedOut { XCTFail("Reset waited on diagnostics") }
        }

        override func fileExists(atPath path: String) -> Bool {
            observe(write: false)
            return super.fileExists(atPath: path)
        }

        override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
            if path.hasSuffix(".tmp"), attributes[.protectionKey] != nil {
                XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
                observe(write: true)
            }
            try super.setAttributes(attributes, ofItemAtPath: path)
        }
    }

    private func diagnosticModel(
        _ fixture: AutomaticStepsFaultFixture, files: DiagnosticFiles,
        read: (@MainActor (String, String?, Date?, Date) async throws -> HealthKitAnchoredQuantityChanges)? = nil
    ) throws
        -> (HealthBridgeCompanionViewModel, AutomaticSyncDiagnosticStore) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        let store = AutomaticSyncDiagnosticStore(
            fileURL: fixture.root.appendingPathComponent("diagnostics.json"), fileManager: files, preferences: defaults
        )
        let model = try makeViewModel(
            root: fixture.root, defaults: defaults, settingsStore: fixture.makeSettingsStore(defaults: defaults),
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: fixture.pairingPendingStore, installationIDStore: fixture.installationStore,
                cancellationStore: fixture.pairingCancellationStore
            ),
            outbox: try FileOutbox(directory: fixture.root.appendingPathComponent("outbox")),
            automaticSyncDiagnosticStore: store, automaticSyncEligibleTypeCodesForTesting: ["heart_rate", "weight"],
            readAnchoredQuantityChanges: read
        )
        return (model, store)
    }

    private func writeLegacyTimings(to url: URL) throws -> Data {
        let records = (Array(repeating: 42, count: 30) + [29, 72]).map { count in
            let draft = AutomaticSyncDiagnosticDraft(reason: .launchCatchUp)
            draft.notePlan(Array(repeating: .quantity, count: count))
            draft.noteOpportunity(.init(app: .active, protectedDataAvailable: true, budgetSeconds: nil,
                                        queued: 7, inFlight: 1, oldestRead: .unknown, oldestSealed: .unknown))
            draft.noteAttempt(.quantity)
            draft.noteQueryStarted()
            draft.noteQuery(.noRecords, newestSampleAge: nil)
            return draft.record
        }
        XCTAssertEqual(records.compactMap { $0.causalChain?.lanes.count }.reduce(0, +), 1_361)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(records))
        var data = try JSONSerialization.data(withJSONObject: [
            "version": 1, "records": json, "pendingSinceBucketByLane": ["obsolete": 1]
        ])
        data.append(Data(repeating: 32, count: max(0, 357_066 - data.count)))
        XCTAssertEqual(data.count, 357_066)
        try data.write(to: url)
        return data
    }

    func testLegacyTimingRenderingIsCachedReadOnlyAndNextWriteCompacts() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let files = DiagnosticFiles()
        let original = try writeLegacyTimings(to: fixture.root.appendingPathComponent("diagnostics.json"))
        let (model, store) = try diagnosticModel(fixture, files: files)
        for _ in 0..<10 { _ = model.automaticSyncTimingSummary }
        XCTAssertEqual(files.counts.reads, 0)
        await model.showActivityDiagnostics(advanced: true, timings: true)?.value
        XCTAssertTrue(model.automaticSyncTimingSummary.contains("7 queued"))
        for _ in 0..<10 { _ = model.automaticSyncTimingSummary }
        XCTAssertEqual(files.counts.reads, 1)
        XCTAssertFalse(files.counts.onMain)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
        XCTAssertFalse(model.automaticSyncLaneDiagnosticLine.contains("; lanes="))
        XCTAssertTrue(model.automaticSyncLaneDetails.contains("quantity"))
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        await model.showActivityDiagnostics(advanced: true, timings: true)?.value
        XCTAssertEqual(changes, 0)
        store.measure(.pending, types: ["heart_rate"], now: Date())
        await model.showActivityDiagnostics(advanced: true, timings: true)?.value
        XCTAssertLessThanOrEqual(try Data(contentsOf: store.fileURL).count, 20 * 1024)
        XCTAssertTrue(model.automaticSyncTimingSummary.contains("7 queued"))
        XCTAssertFalse(files.counts.onMain)
        XCTAssertEqual(files.counts.writes, 1)
        XCTAssertEqual(store.history.count, 4)
        XCTAssertTrue(store.history.allSatisfy { $0.causalChain?.truncated == true })
    }

    func testStaleTimingLoadCannotPublishAfterDisableOrReset() async throws {
        enum Change: CaseIterable { case disable, reset, disconnect, scope }
        for change in Change.allCases {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let files = DiagnosticFiles()
            let (model, store) = try diagnosticModel(fixture, files: files)
            await model.bootstrap()
            _ = try writeLegacyTimings(to: store.fileURL)
            files.stallRead = true
            let load = model.showActivityDiagnostics(advanced: true, timings: true)
            await fulfillment(of: [files.entered], timeout: 5)
            switch change {
            case .disable: model.showActivityDiagnostics(advanced: true, timings: false)
            case .reset: await model.clearPendingOutbox()
            case .disconnect: _ = await model.disconnectReceiver()
            case .scope:
                let old = model.healthHistoryDepth
                model.setHealthHistoryDepthOption(old == .allAvailable ? "last_30_days" : "all_available")
                XCTAssertNotEqual(old, model.healthHistoryDepth)
            }
            files.release.signal()
            await load?.value
            XCTAssertFalse(model.automaticSyncTimingSummary.contains("7 queued"))
            XCTAssertFalse(files.counts.onMain)
        }
    }

    func testStalledTimingWriterCannotOutliveResetOrDisconnect() async throws {
        for disconnect in [false, true] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let files = DiagnosticFiles()
            let (model, store) = try diagnosticModel(fixture, files: files)
            await model.bootstrap()
            files.stallWrite = true
            store.measure(.pending, types: ["heart_rate"], now: Date())
            await fulfillment(of: [files.entered], timeout: 5)
            for _ in 0..<12 { store.measure(.pending, types: ["heart_rate"], now: Date()) }
            if disconnect {
                let outcome = await model.disconnectReceiver()
                XCTAssertEqual(outcome, .disconnected(pendingOutboxCount: 0))
            } else {
                await model.clearPendingOutbox()
                XCTAssertFalse(model.statusIsError)
            }
            files.release.signal()
            await model.showActivityDiagnostics(advanced: true, timings: true)?.value
            XCTAssertFalse(files.counts.onMain)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        }
    }

    func testTimingOptOutRevokesPendingRenameAndCheckpointEdits() async throws {
        enum OptOut: CaseIterable { case preferenceOnly, disabled, reenabled }
        for (checkpoint, mode) in [false, true].flatMap({ checkpoint in OptOut.allCases.map { (checkpoint, $0) } }) {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let files = DiagnosticFiles()
            let (model, store) = try diagnosticModel(fixture, files: files)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
            files.stallWrite = true
            store.measure(.pending, types: ["weight"], now: Date())
            await fulfillment(of: [files.entered], timeout: 5)
            defaults.set(false, forKey: AutomaticSyncDiagnosticStore.timingPreference)
            if mode != .preferenceOnly { model.showActivityDiagnostics(advanced: true, timings: false) }
            if mode == .reenabled { defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference) }
            if checkpoint { store.noteEvent(.trigger) }
            files.release.signal()
            _ = await store.loadPresentation(timings: false)
            XCTAssertNil(store.measurement(.pending, type: "weight"))
            XCTAssertEqual(store.counter(for: .trigger)?.count, checkpoint ? 1 : nil)
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.fileURL.path), checkpoint)
        }
    }

    func testReadCheckpointDoesNotWaitForOptionalTimingReplacement() async throws {
        enum Finish: CaseIterable { case keep, optOut, reset }
        for finish in Finish.allCases {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let files = DiagnosticFiles()
            let (model, store) = try diagnosticModel(fixture, files: files)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
            store.noteEvent(.trigger)
            let prior = try Data(contentsOf: store.fileURL)
            files.stallReplacement = true
            store.measure(.grant, types: ["heart_rate"], now: Date())
            defer { files.release.signal() }
            await fulfillment(of: [files.entered], timeout: 5)
            let replacement = try Data(contentsOf: store.fileURL)
            XCTAssertNotEqual(replacement, prior)
            let writes = files.counts.writes
            let draft = AutomaticSyncDiagnosticDraft(reason: .scheduledRefresh)
            draft.noteAdmission()
            draft.noteRunAccepted()
            store.noteEvent(.read)
            XCTAssertTrue(store.recordAccepted(draft.record))
            let pending = store.pendingSnapshot(pendingTypeCodes: ["heart_rate"])
            XCTAssertEqual(pending.pendingLaneCount, 1)
            draft.noteCompletion(.deferred, remainingPendingSnapshot: pending)
            XCTAssertTrue(store.recordFinal(draft.record))
            XCTAssertEqual(files.counts.writes, writes)
            XCTAssertEqual(try Data(contentsOf: store.fileURL), replacement)
            switch finish {
            case .keep: break
            case .optOut:
                defaults.set(false, forKey: AutomaticSyncDiagnosticStore.timingPreference)
                model.showActivityDiagnostics(advanced: true, timings: false)
            case .reset:
                await model.clearPendingOutbox()
            }
            files.release.signal()
            _ = await store.loadPresentation(timings: false)
            let reopened = AutomaticSyncDiagnosticStore(fileURL: store.fileURL, preferences: defaults)
            XCTAssertEqual(reopened.counter(for: .trigger)?.count, 1)
            XCTAssertEqual(reopened.measurement(.grant, type: "heart_rate")?.count, finish == .keep ? 1 : nil)
            if finish == .reset {
                XCTAssertEqual(try Data(contentsOf: store.fileURL), prior)
            } else {
                XCTAssertEqual(reopened.counter(for: .read)?.count, 1)
                XCTAssertEqual(reopened.history.map(\.runID), [draft.runID])
                XCTAssertEqual(reopened.latestRecord?.runOutcome, .deferred)
                XCTAssertEqual(reopened.latestRecord?.remainingPendingLaneCount, 1)
            }
        }
    }

    func testActiveSyncCancellationDoesNotWaitForDiagnosticReplacement() async throws {
        for disconnect in [false, true] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let files = DiagnosticFiles()
            let reading = expectation(description: "Scheduled quantity read suspended")
            let gate = ObserverGate()
            var cancelled = false
            let (model, store) = try diagnosticModel(fixture, files: files) { _, _, _, _ in
                reading.fulfill()
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    Task { @MainActor in gate.signal() }
                }
                cancelled = Task.isCancelled
                throw CancellationError()
            }
            await model.bootstrap()
            model.directApplicationState = { (false, 30) }
            _ = try fixture.admit(["heart_rate"])
            let runtime = AutomaticSyncRuntime(viewModel: model, platform: .init(beginBackgroundOwner: { _ in {} }))
            let run = Task { await runtime.runAutomaticSync(reason: .scheduledRefresh) }
            defer { run.cancel(); gate.signal(); files.release.signal() }
            await fulfillment(of: [reading], timeout: 5)
            _ = await store.loadPresentation(timings: true)
            XCTAssertEqual(store.latestRecord?.runOutcome, .accepted)
            let prior = try Data(contentsOf: store.fileURL)
            files.stallReplacement = true
            store.measure(.grant, types: ["heart_rate"], now: Date())
            await fulfillment(of: [files.entered], timeout: 5)
            let replacement = try Data(contentsOf: store.fileURL)
            XCTAssertNotEqual(replacement, prior)
            let writes = files.counts.writes

            if disconnect {
                let result = await model.disconnectReceiver()
                XCTAssertEqual(result, .disconnected(pendingOutboxCount: 0))
            } else {
                await model.clearPendingOutbox()
                XCTAssertFalse(model.statusIsError)
            }
            XCTAssertTrue(cancelled)
            XCTAssertEqual(files.counts.writes, writes)
            XCTAssertEqual(try Data(contentsOf: store.fileURL), replacement)
            files.release.signal()
            await run.value
            _ = await store.loadPresentation(timings: true)
            XCTAssertEqual(try Data(contentsOf: store.fileURL), prior)
        }
    }

    func testCommitStallCannotBlockDiagnosticRevocation() async throws {
        for durable in [true, false] {
            for disconnect in [false, true] {
                let fixture = try AutomaticStepsFaultFixture()
                defer { fixture.cleanUp() }
                let files = DiagnosticFiles()
                let (model, store) = try diagnosticModel(fixture, files: files)
                await model.bootstrap()
                files.stallMove = true
                let file = store.fileURL
                struct Writer: @unchecked Sendable {
                    let manager: FileManager
                    func commit() { AutomaticSyncDiagnosticStore(fileURL: url, fileManager: manager).noteEvent(.trigger) }
                    let url: URL
                }
                let target = Writer(manager: files, url: file)
                let writer = Task.detached {
                    if durable { target.commit() }
                }
                if !durable { store.measure(.pending, types: ["weight"], now: Date()) }
                await fulfillment(of: [files.entered], timeout: 5)
                if disconnect {
                    let result = await model.disconnectReceiver()
                    XCTAssertEqual(result, .disconnected(pendingOutboxCount: 0))
                } else {
                    await model.clearPendingOutbox()
                    XCTAssertFalse(model.statusIsError)
                }
                files.release.signal()
                await writer.value
                _ = await store.loadPresentation(timings: true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    func testMailboxProviderFailureCannotBecomePartialSuccess() async throws {
        for (existing, cancel) in [(false, false), (true, false), (false, true), (true, true)] {
            let fixture = try NutritionMailboxFixture(nativePairing: true)
            defer { fixture.base.cleanup() }
            try fixture.writeCapabilities()
            let settings = BackgroundSyncSettingsStore(userDefaults: fixture.base.defaults)
            try settings.setEnabledDurably(true)
            CompanionHealthPermissionRequestStore(userDefaults: fixture.base.defaults).recordCompletedRequest(
                runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                    forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
                )
            )
            fixture.base.values = ["weight": 70]
            let model = try await fixture.base.makeViewModel(mailbox: fixture, eligibleTypeCodes: ["weight"])
            if existing { _ = try fixture.base.enqueueMixed() }
            try settings.markPendingObserverTypeCodes(["weight"])
            var failed = false
            fixture.beforeDeliveryComponents = {
                if !failed {
                    failed = true
                    if cancel { throw CancellationError() }
                    throw MailboxLocatorError.symbolicLink
                }
            }
            let runtime = AutomaticSyncRuntime(viewModel: model, platform: .init(beginBackgroundOwner: { _ in {} }))
            await runtime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertTrue(failed)
            XCTAssertFalse(try fixture.base.outbox.pendingItems().isEmpty)
            if !existing { XCTAssertTrue(fixture.base.reads.contains("weight")) }
            let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
            if cancel { XCTAssertEqual(diagnostics.latestRecord?.failure?.category, .cancellation) }
            else { XCTAssertEqual(diagnostics.latestRecord?.failure?.stage, .transport) }
            XCTAssertEqual(settings.lastRun?.succeeded, false)
            XCTAssertEqual(model.automaticSyncRunLine, "Last background sync was interrupted.")
        }
    }

    func testRejectedPartialLifecycleKeepsUnfinishedMarker() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let defaults = try XCTUnwrap(RejectingStartMarkerDefaults(suiteName: fixture.base.suiteName))
        let runtime = try await makeIssue63StreamRuntime(
            fixture, eligible: ["heart_rate", "weight"], foreground: true, runDefaults: defaults
        )
        let model = runtime.viewModel
        _ = try fixture.base.admit(["heart_rate", "weight"])
        defaults.rejectedOutcome = "partial"
        defaults.reject = true
        let engine = AutomaticSyncEngine(
            pendingStore: model.automaticSyncSettingsStore,
            processType: { type, pending in
                type == "weight" ? .noPayload : .deferredCovering([type: pending[type]!])
            },
            performOpportunity: { opportunity, process in
                _ = await model.performAutomaticSyncOpportunity(opportunity: opportunity, processPendingTypes: process)
            }
        )
        try await engine.requestRun(reason: .launchCatchUp)
        XCTAssertFalse(defaults.reject)
        XCTAssertEqual(defaults.succeededAtRejection, false)
        XCTAssertTrue(model.hasTransientPrivateStorageFailure)
        let reopened = try XCTUnwrap(BackgroundSyncSettingsStore(userDefaults: defaults).lastRun)
        XCTAssertFalse(reopened.succeeded)
        XCTAssertEqual(reopened.outcome, .accepted)
        XCTAssertNil(reopened.finishedAt)
        XCTAssertEqual(model.automaticSyncRunLine, "Last background sync started but did not finish.")
    }

    func testClearedGenerationAndFutureDailyProbeRecordPartialProgress() async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        fixture.emptyStepsDailyRead = true
        let runtime = try await makeIssue63InlineRuntime(fixture)
        let initial = try fixture.admit(["steps"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        let model = runtime.viewModel
        let settings = model.automaticSyncSettingsStore
        try settings.markPendingObserverTypeCodes(["weight"])
        let engine = AutomaticSyncEngine(
            pendingStore: settings,
            processType: { type, pending in
                type == "weight" ? .noPayload : .deferredCovering([type: pending[type]!])
            },
            performOpportunity: { opportunity, process in
                _ = await model.performAutomaticSyncOpportunity(opportunity: opportunity, processPendingTypes: process)
            }
        )
        try await engine.requestRun(reason: .scheduledRefresh)
        XCTAssertEqual(try fixture.pending(), initial)
        XCTAssertEqual(settings.lastRun?.outcome, .partial)
        XCTAssertEqual(settings.lastRun?.succeeded, true)
        XCTAssertEqual(model.automaticSyncRunLine, "Last sync made progress. More data remains to sync.")
        try await engine.requestRun(reason: .scheduledRefresh)
        XCTAssertEqual(settings.lastRun?.outcome, .waitingForCoverage)
        XCTAssertEqual(settings.lastRun?.succeeded, false)
    }

    func testHealthyPartialRunPersistsProgressAndRealInterruptionsStillFail() async throws {
        for reason in [AutomaticSyncReason.launchCatchUp, .scheduledRefresh] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let (model, diagnostics) = try diagnosticModel(fixture, files: DiagnosticFiles())
            await model.bootstrap()
            let settings = model.automaticSyncSettingsStore
            let initial = try fixture.admit(["heart_rate", "weight"])
            let engine = AutomaticSyncEngine(
                pendingStore: settings,
                processType: { type, pending in
                    type == "heart_rate" ? .noPayload : .deferredCovering([type: pending[type]!])
                },
                performOpportunity: { opportunity, process in
                    _ = await model.performAutomaticSyncOpportunity(opportunity: opportunity, processPendingTypes: process)
                }
            )
            try await engine.requestRun(reason: reason)
            XCTAssertEqual(try fixture.pending(), initial.filter { $0.key == "weight" })
            XCTAssertEqual(diagnostics.latestRecord?.runOutcome, .deferred)
            XCTAssertEqual(settings.lastRun?.succeeded, true)
            XCTAssertEqual(model.automaticSyncRunLine, "Last sync made progress. More data remains to sync.")
            try settings.recordRunLifecycle(startedAt: Date(), finishedAt: nil, outcome: .accepted,
                                            succeeded: false, summary: "Synthetic start")
            XCTAssertEqual(settings.lastRun?.succeeded, false)
            XCTAssertEqual(model.automaticSyncRunLine, "Last background sync started but did not finish.")
            let failing = AutomaticSyncEngine(
                pendingStore: settings, processType: { _, _ in throw CocoaError(.fileReadUnknown) },
                performOpportunity: { opportunity, process in
                    _ = await model.performAutomaticSyncOpportunity(opportunity: opportunity, processPendingTypes: process)
                }
            )
            try await failing.requestRun(reason: reason)
            XCTAssertEqual(settings.lastRun?.succeeded, false)
            XCTAssertEqual(model.automaticSyncRunLine, "Last background sync was interrupted.")
        }
    }

    func testBlockedAutomaticOpportunityCannotRecordCompletedSuccess() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlockedAutomaticOpportunityTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "BlockedAutomaticOpportunityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settings.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-blocked-opportunity-credential",
            rotateBindingID: true
        )
        let background = BackgroundSyncSettingsStore(userDefaults: defaults)
        try background.setEnabledDurably(true)
        try background.markPendingObserverTypeCodes(["steps"])
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        let diagnostics = AutomaticSyncDiagnosticStore(
            fileURL: root.appendingPathComponent("diagnostics.json")
        )
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: try FileOutbox(directory: root.appendingPathComponent("outbox")),
            automaticSyncDiagnosticStore: diagnostics
        )
        await viewModel.bootstrap()
        let engine = AutomaticSyncEngine(
            pendingStore: background,
            processType: { _, _ in .blocked },
            performOpportunity: { opportunity, processPendingTypes in
                _ = await viewModel.performAutomaticSyncOpportunity(
                    opportunity: opportunity,
                    processPendingTypes: processPendingTypes
                )
            }
        )

        try await engine.requestRun(reason: .observerBatch(typeCodes: ["steps"]))

        let lastRun = try XCTUnwrap(background.lastRun)
        XCTAssertEqual(lastRun.outcome, .interrupted)
        XCTAssertFalse(lastRun.succeeded)
        XCTAssertEqual(diagnostics.latestRecord?.runOutcome, .deferred)
        XCTAssertGreaterThan(diagnostics.latestRecord?.remainingPendingLaneCount ?? 0, 0)
        XCTAssertEqual(try background.loadPendingObserverTypeCodeGenerations(), ["steps": 1])
    }

    func testRuntimeIneligibleGenerationRetiresWithoutBlockingLaterEligibleWork() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeIneligibleAutomaticTypeTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "RuntimeIneligibleAutomaticTypeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settings.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-ineligible-type-credential",
            rotateBindingID: true
        )
        let unavailableTypeCode = "aaa_runtime_unavailable_quantity"
        let background = BackgroundSyncSettingsStore(userDefaults: defaults)
        try background.setEnabledDurably(true)
        try background.markPendingObserverTypeCodes([unavailableTypeCode, "steps"])
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(),
                installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            outbox: outbox
        )
        await viewModel.bootstrap()
        XCTAssertFalse(
            viewModel.automaticSyncSelectedEligibleTypeCodes().contains(unavailableTypeCode)
        )
        var processedTypeCodes: [String] = []
        let engine = AutomaticSyncEngine(
            pendingStore: background,
            processType: { typeCode, pendingGenerations in
                processedTypeCodes.append(typeCode)
                guard typeCode == unavailableTypeCode else { return .noPayload }
                return await viewModel.processAutomaticSyncType(
                    typeCode,
                    pendingGenerations: pendingGenerations
                )
            }
        )

        try await engine.requestRun(reason: .scheduledRefresh)

        XCTAssertEqual(processedTypeCodes, [unavailableTypeCode, "steps"])
        XCTAssertTrue(try background.loadPendingObserverTypeCodeGenerations().isEmpty)

        try background.markPendingObserverTypeCodes([unavailableTypeCode])
        let retainedGenerations = try background.loadPendingObserverTypeCodeGenerations()
        var outboxRetirements = retainedGenerations
        outboxRetirements["synthetic_group_peer"] = 1
        _ = try outbox.enqueueSequence(
            [Data("synthetic-ineligible-retirement".utf8)],
            receiverIdentity: try XCTUnwrap(settings.receiverBindingID),
            pendingGenerationRetirements: outboxRetirements
        )

        let protectedResult = await viewModel.processAutomaticSyncType(
            unavailableTypeCode,
            pendingGenerations: retainedGenerations
        )

        XCTAssertEqual(protectedResult.query, .notRun)
        XCTAssertEqual(protectedResult.upload, .sealed)
        XCTAssertEqual(protectedResult.coverage, .awaitingProof)
        XCTAssertEqual(
            try background.loadPendingObserverTypeCodeGenerations(),
            retainedGenerations
        )
    }

    func testConfirmedResetDuringPairingTerminalRequestWaitsThenDeletes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        try enqueueSyntheticItems(count: 36, in: outbox, receiverBindingID: receiverBindingID)

        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())

        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox
        )
        XCTAssertEqual(viewModel.pendingOutboxCount, 36)
        XCTAssertEqual(try outbox.pendingItems().count, 36)

        let resetReturned = expectation(description: "confirmed reset returned")
        var resetObservation: ResetObservation?
        var resetObservationError: Error?
        let resetObservationTask = Task { @MainActor in
            for await requestIsActive in viewModel.$terminalTransitionRequestIsActive.values {
                guard requestIsActive,
                      viewModel.terminalTransitionRequestIsActive else {
                    continue
                }
                await viewModel.clearPendingOutbox()
                do {
                    resetObservation = ResetObservation(
                        queuedItemCount: try outbox.pendingItems().count,
                        clearIntentIsActive: outbox.clearIntentIsActive
                    )
                } catch {
                    resetObservationError = error
                }
                resetReturned.fulfill()
                return
            }
        }
        await Task.yield()
        let bootstrapTask = Task { @MainActor in
            await viewModel.bootstrap()
        }
        await fulfillment(of: [resetReturned], timeout: 3)
        resetObservationTask.cancel()
        await resetObservationTask.value
        if let resetObservationError {
            throw resetObservationError
        }
        let observation = try XCTUnwrap(resetObservation)

        XCTAssertEqual(observation.queuedItemCount, 0)
        XCTAssertFalse(observation.clearIntentIsActive)

        await bootstrapTask.value
        XCTAssertNil(try pairingStateStore.loadPending())
    }

    func testConfirmedResetCancelsBlockingBootstrapCleanupBeforeWaiting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        try enqueueSyntheticItems(count: 36, in: outbox, receiverBindingID: receiverBindingID)

        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())

        let cleanupStarted = expectation(description: "bootstrap cleanup started")
        let transferStore = makeResetTestTransferStore(root: root, defaults: defaults)
        let transfer = LastAcceptedTransferObservation(
            bindingID: receiverBindingID, generation: settingsStore.receiverSettingsGenerationToken,
            observedAt: Date(timeIntervalSince1970: 1_700_000_000), evidenceKind: .directResponse
        )
        transferStore.record(transfer)
        XCTAssertEqual(transferStore.load(bindingID: transfer.bindingID, generation: transfer.generation), transfer)
        let cleanupCancelled = expectation(description: "bootstrap cleanup cancelled")
        let blockingCleanup = BlockingBootstrapCleanup(
            onStart: { cleanupStarted.fulfill() },
            onCancel: { cleanupCancelled.fulfill() }
        )
        defer { blockingCleanup.release() }
        var cleanupInvocationCount = 0
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            cancelInheritedLegacyUploads: {
                cleanupInvocationCount += 1
                if cleanupInvocationCount == 1 {
                    return await blockingCleanup.wait()
                }
                return BackgroundUploadCancellationResult(
                    cancelledCount: 0,
                    fullyFinalized: true
                )
            }
        )

        let bootstrapTask = Task { @MainActor in
            await viewModel.bootstrap()
        }
        await fulfillment(of: [cleanupStarted], timeout: 1)

        let resetReturned = expectation(description: "confirmed reset returned")
        let resetTask = Task { @MainActor in
            await viewModel.clearPendingOutbox()
            resetReturned.fulfill()
        }
        await fulfillment(of: [cleanupCancelled, resetReturned], timeout: 1)
        blockingCleanup.release()
        await resetTask.value
        await bootstrapTask.value

        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertFalse(outbox.clearIntentIsActive)
        XCTAssertNil(try pairingStateStore.loadPending())
        XCTAssertNil(transferStore.load(bindingID: transfer.bindingID, generation: transfer.generation))
    }

    func testPendingPairingCancellationBlocksConnectionCheckDuringBootstrapCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())

        let cleanupStarted = expectation(description: "bootstrap cleanup started")
        let cleanupCancelled = expectation(description: "bootstrap cleanup cancelled")
        let blockingCleanup = BlockingBootstrapCleanup(
            releaseOnCancellation: false,
            onStart: { cleanupStarted.fulfill() },
            onCancel: { cleanupCancelled.fulfill() }
        )
        defer { blockingCleanup.release() }
        let networkRecorder = PayloadFenceNetworkRecorder()
        PayloadFenceURLProtocol.networkRecorder = networkRecorder
        defer { PayloadFenceURLProtocol.networkRecorder = nil }
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [PayloadFenceURLProtocol.self]
        var cleanupInvocationCount = 0
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            receiverClient: ReceiverClient(
                session: URLSession(configuration: sessionConfiguration)
            ),
            cancelInheritedLegacyUploads: {
                cleanupInvocationCount += 1
                if cleanupInvocationCount == 1 {
                    return await blockingCleanup.wait()
                }
                return BackgroundUploadCancellationResult(
                    cancelledCount: 0,
                    fullyFinalized: true
                )
            }
        )

        let bootstrapTask = Task { @MainActor in
            await viewModel.bootstrap()
        }
        await fulfillment(of: [cleanupStarted], timeout: 1)

        let cancellationReturned = expectation(description: "pending pairing cancellation returned")
        let cancellationTask = Task { @MainActor in
            await viewModel.cancelPendingPairing()
            cancellationReturned.fulfill()
        }
        await fulfillment(of: [cleanupCancelled], timeout: 1)
        XCTAssertTrue(try pairingStateStore.hasPendingCancellation())
        XCTAssertNotNil(settingsStore.terminalCancellationExpectedGeneration)

        let originalHistoryDepth = viewModel.healthHistoryDepth
        let competingHistoryDepthOption = originalHistoryDepth == .allAvailable
            ? "last_30_days"
            : "all_available"
        viewModel.setHealthHistoryDepthOption(competingHistoryDepthOption)
        XCTAssertEqual(viewModel.healthHistoryDepth, originalHistoryDepth)

        let statusBeforeConnectionCheck = viewModel.statusMessage
        let statusErrorBeforeConnectionCheck = viewModel.statusIsError
        let settingsGenerationBeforeConnectionCheck =
            settingsStore.receiverSettingsGenerationToken
        let receiverURLBeforeConnectionCheck = settingsStore.receiverURLString
        let pendingItemsBeforeConnectionCheck = try outbox.pendingItems().count
        await viewModel.checkConnection()

        XCTAssertFalse(viewModel.backgroundRefreshSchedulingAdmissionIsOpen)
        XCTAssertEqual(networkRecorder.invocationCount, 0)
        XCTAssertFalse(viewModel.isCheckingConnection)
        XCTAssertEqual(viewModel.statusMessage, statusBeforeConnectionCheck)
        XCTAssertEqual(viewModel.statusIsError, statusErrorBeforeConnectionCheck)
        XCTAssertEqual(
            settingsStore.receiverSettingsGenerationToken,
            settingsGenerationBeforeConnectionCheck
        )
        XCTAssertEqual(settingsStore.receiverURLString, receiverURLBeforeConnectionCheck)
        XCTAssertEqual(try outbox.pendingItems().count, pendingItemsBeforeConnectionCheck)

        await viewModel.bootstrap()
        XCTAssertEqual(cleanupInvocationCount, 1)

        blockingCleanup.release()
        await fulfillment(of: [cancellationReturned], timeout: 1)
        await cancellationTask.value
        await bootstrapTask.value

        XCTAssertNil(try pairingStateStore.loadPending())
        XCTAssertTrue(try settingsStore.receiverSettingsAreCleared())
        XCTAssertFalse(viewModel.hasPendingPairing)
    }

    func testPendingPairingCancellationSurvivesRelaunchWhileTerminalDrainIsBlocked() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())
        let cancellationGeneration = settingsStore.receiverSettingsGenerationToken

        let drainStarted = expectation(description: "terminal background drain started")
        let blockingDrain = BlockingBootstrapCleanup(
            releaseOnCancellation: false,
            onStart: { drainStarted.fulfill() },
            onCancel: {}
        )
        defer { blockingDrain.release() }
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            terminalBackgroundPayloadDrain: {
                await blockingDrain.wait().fullyFinalized
            }
        )

        let cancellationTask = Task { @MainActor in
            await viewModel.cancelPendingPairing()
        }
        await fulfillment(of: [drainStarted], timeout: 1)
        XCTAssertTrue(try pairingStateStore.hasPendingCancellation())
        XCTAssertEqual(
            settingsStore.terminalCancellationExpectedGeneration,
            cancellationGeneration
        )
        XCTAssertEqual(
            settingsStore.receiverSettingsGenerationToken,
            cancellationGeneration
        )

        let relaunchedCoordinator = ReceiverPairingCoordinator(
            client: ReceiverClient(),
            stateStore: pairingStateStore,
            settingsStore: settingsStore
        )
        let recovered = try await relaunchedCoordinator.resumePendingPairing()

        XCTAssertNil(recovered)
        XCTAssertNil(try pairingStateStore.loadPending())
        XCTAssertTrue(try settingsStore.receiverSettingsAreCleared())
        XCTAssertFalse(try pairingStateStore.hasPendingCancellation())
        XCTAssertNil(settingsStore.terminalCancellationExpectedGeneration)

        cancellationTask.cancel()
        blockingDrain.release()
        await cancellationTask.value
    }

    func testBootstrapFinishesTerminalIntentAfterCommittedClearWithTrustedEmptyOutbox() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let receiverTokenStore = MemoryReceiverTokenStore()
        let preCutoverBackupStore = MemoryReceiverTokenStore()
        let pendingStore = MemoryReceiverTokenStore()
        let installationIDStore = MemoryReceiverTokenStore()
        let cancellationStore = MemoryReceiverTokenStore()
        var synchronizationCount = 0
        let synchronize = {
            synchronizationCount += 1
            return synchronizationCount == 1
        }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: receiverTokenStore,
            preCutoverBackupStore: preCutoverBackupStore,
            synchronize: synchronize
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationIDStore,
            cancellationStore: cancellationStore,
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        let cancellationGeneration = settingsStore.receiverSettingsGenerationToken
        let coordinator = ReceiverPairingCoordinator(
            client: ReceiverClient(),
            stateStore: pairingStateStore,
            settingsStore: settingsStore
        )

        let outcome = try coordinator.cancelPendingPairing()

        XCTAssertEqual(outcome, .committedCleanupPending)
        XCTAssertTrue(try settingsStore.receiverSettingsAreCleared())
        XCTAssertFalse(try pairingStateStore.hasPendingCancellation())
        XCTAssertEqual(
            settingsStore.terminalCancellationExpectedGeneration,
            cancellationGeneration
        )
        let committedGeneration = settingsStore.receiverSettingsGenerationToken
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        XCTAssertEqual(try outbox.pendingItems().count, 0)

        let relaunchedSettingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: receiverTokenStore,
            preCutoverBackupStore: preCutoverBackupStore,
            synchronize: synchronize
        )
        let relaunchedPairingStateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationIDStore,
            cancellationStore: cancellationStore,
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        let relaunchedViewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: relaunchedSettingsStore,
            pairingStateStore: relaunchedPairingStateStore,
            outbox: outbox
        )

        await relaunchedViewModel.bootstrap()

        XCTAssertEqual(synchronizationCount, 3)
        XCTAssertNil(relaunchedSettingsStore.terminalCancellationExpectedGeneration)
        XCTAssertFalse(relaunchedViewModel.hasPendingPairing)
        XCTAssertTrue(try relaunchedSettingsStore.receiverSettingsAreCleared())
        XCTAssertEqual(
            relaunchedSettingsStore.receiverSettingsGenerationToken,
            committedGeneration
        )
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }

    func testBootstrapRetiresCancellationAfterReceiverRemovalCommitsBeforeMirrors() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let receiverTokenStore = MemoryReceiverTokenStore()
        let preCutoverBackupStore = MemoryReceiverTokenStore()
        let pendingStore = MemoryReceiverTokenStore()
        let installationIDStore = MemoryReceiverTokenStore()
        let cancellationStore = MemoryReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: receiverTokenStore,
            preCutoverBackupStore: preCutoverBackupStore,
            synchronize: { true }
        )
        let receiverURLString = "https://old.example/v1/batches"
        let bearerToken = "synthetic-device-credential"
        try settingsStore.save(
            receiverURLString: receiverURLString,
            bearerToken: bearerToken,
            rotateBindingID: true
        )
        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationIDStore,
            cancellationStore: cancellationStore,
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())
        let cancellationGeneration = settingsStore.receiverSettingsGenerationToken
        let coordinator = ReceiverPairingCoordinator(
            client: ReceiverClient(),
            stateStore: pairingStateStore,
            settingsStore: settingsStore
        )
        try coordinator.beginPendingCancellation(
            expectedGeneration: cancellationGeneration
        )

        let mailboxIdentity = MailboxConnectionIdentityV1(
            receiverID: String(repeating: "1", count: 32),
            deviceID: String(repeating: "2", count: 32),
            devicePrincipal: "installation:" + String(repeating: "3", count: 64),
            deviceSigningKeyID: String(repeating: "4", count: 32),
            deviceAgreementKeyID: String(repeating: "5", count: 32),
            receiverSigningKeyID: "6c9a98e60055e4d14e5d591d6b7c1104",
            receiverAgreementKeyID: "cf09eac7ec4fb8e8acc48b7cc1ee77e5",
            receiverSigningPublicKey: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
            receiverAgreementPublicKey: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8",
            opaqueBinding: "Q0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0M",
            connectionGeneration: 1
        )
        let committedPairedMailboxRecord = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try XCTUnwrap(
                    settingsStore.currentConnectionRecordV2()
                ).localScope.generation,
                bindingID: mailboxIdentity.opaqueBinding
            ),
            mailboxIdentity: .available(mailboxIdentity),
            activation: .paired(activeTransport: .mailbox),
            transportConfigurations: [
                .directHTTP(
                    activation: .inactive,
                    configuration: DirectHTTPConnectionConfigurationV1(
                        receiverURLString: receiverURLString,
                        bearerToken: bearerToken
                    )
                ),
                .mailbox(
                    activation: .active,
                    configuration: MailboxConnectionConfigurationV1()
                ),
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encodedRecord = try encoder.encode(committedPairedMailboxRecord)
        try receiverTokenStore.saveToken(
            "health-bridge-connection-v2:" + encodedRecord.base64EncodedString()
        )

        let relaunchedSettingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: receiverTokenStore,
            preCutoverBackupStore: preCutoverBackupStore,
            synchronize: { true }
        )
        let relaunchedPairingStateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationIDStore,
            cancellationStore: cancellationStore,
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertEqual(
            relaunchedSettingsStore.terminalCancellationExpectedGeneration,
            cancellationGeneration
        )
        XCTAssertEqual(
            relaunchedSettingsStore.receiverSettingsGenerationToken,
            cancellationGeneration
        )
        XCTAssertEqual(
            try relaunchedPairingStateStore.pendingCancellationExpectedGeneration(),
            cancellationGeneration
        )
        XCTAssertNotNil(try relaunchedPairingStateStore.loadPending())
        XCTAssertEqual(
            try relaunchedSettingsStore.currentConnectionRecordV2(),
            committedPairedMailboxRecord
        )
        XCTAssertEqual(
            committedPairedMailboxRecord.transportConfigurations,
            [
                .directHTTP(
                    activation: .inactive,
                    configuration: DirectHTTPConnectionConfigurationV1(
                        receiverURLString: receiverURLString,
                        bearerToken: bearerToken
                    )
                ),
                .mailbox(
                    activation: .active,
                    configuration: MailboxConnectionConfigurationV1()
                ),
            ]
        )
        XCTAssertEqual(relaunchedSettingsStore.activeTransport, .mailbox)
        XCTAssertFalse(try relaunchedSettingsStore.receiverSettingsAreCleared())
        XCTAssertEqual(
            relaunchedSettingsStore.receiverURLString,
            receiverURLString
        )
        XCTAssertNotEqual(
            relaunchedSettingsStore.receiverURLString,
            ReceiverSettingsStore.defaultReceiverURLString
        )
        XCTAssertEqual(try relaunchedSettingsStore.loadBearerToken(), bearerToken)
        XCTAssertEqual(
            defaults.string(forKey: "receiverURLString"),
            receiverURLString
        )

        let relaunchedViewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: relaunchedSettingsStore,
            pairingStateStore: relaunchedPairingStateStore,
            outbox: outbox
        )
        await relaunchedViewModel.bootstrap()

        XCTAssertNil(relaunchedSettingsStore.terminalCancellationExpectedGeneration)
        XCTAssertNil(try relaunchedPairingStateStore.loadPending())
        XCTAssertFalse(try relaunchedPairingStateStore.hasPendingCancellation())
        XCTAssertFalse(relaunchedViewModel.hasPendingPairing)
        XCTAssertNotEqual(
            try relaunchedSettingsStore.currentConnectionRecordV2(),
            committedPairedMailboxRecord
        )
        XCTAssertNil(relaunchedSettingsStore.activeTransport)
        XCTAssertTrue(try relaunchedSettingsStore.receiverSettingsAreCleared())
        XCTAssertEqual(
            relaunchedSettingsStore.receiverSettingsGenerationToken,
            cancellationGeneration
        )
        XCTAssertEqual(
            relaunchedSettingsStore.receiverURLString,
            ReceiverSettingsStore.defaultReceiverURLString
        )
        XCTAssertEqual(try relaunchedSettingsStore.loadBearerToken(), "")
        XCTAssertNil(defaults.string(forKey: "receiverURLString"))
        XCTAssertEqual(try outbox.pendingItems().count, 0)
    }

    func testConfirmedResetRejectsBootstrapReadmissionWhileCancellationIsDraining() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        try enqueueSyntheticItems(count: 36, in: outbox, receiverBindingID: receiverBindingID)

        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )
        _ = try pairingStateStore.stage(invitation: syntheticInvitation())

        let cleanupStarted = expectation(description: "bootstrap cleanup started")
        let cleanupCancelled = expectation(description: "bootstrap cleanup cancelled")
        let blockingCleanup = BlockingBootstrapCleanup(
            releaseOnCancellation: false,
            onStart: { cleanupStarted.fulfill() },
            onCancel: { cleanupCancelled.fulfill() }
        )
        defer { blockingCleanup.release() }
        var cleanupInvocationCount = 0
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            cancelInheritedLegacyUploads: {
                cleanupInvocationCount += 1
                if cleanupInvocationCount == 1 {
                    return await blockingCleanup.wait()
                }
                return BackgroundUploadCancellationResult(
                    cancelledCount: 0,
                    fullyFinalized: true
                )
            }
        )

        let initialBootstrapTask = Task { @MainActor in
            await viewModel.bootstrap()
        }
        await fulfillment(of: [cleanupStarted], timeout: 1)

        let resetReturned = expectation(description: "confirmed reset returned")
        let resetTask = Task { @MainActor in
            await viewModel.clearPendingOutbox()
            resetReturned.fulfill()
        }
        await fulfillment(of: [cleanupCancelled], timeout: 1)

        let racingBootstrapReturned = expectation(
            description: "bootstrap requested during reset cancellation was rejected"
        )
        let racingBootstrapTask = Task { @MainActor in
            await viewModel.bootstrap()
            racingBootstrapReturned.fulfill()
        }
        await fulfillment(of: [racingBootstrapReturned], timeout: 0.5)

        blockingCleanup.release()
        await fulfillment(of: [resetReturned], timeout: 2)
        await resetTask.value
        await initialBootstrapTask.value
        await racingBootstrapTask.value

        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertFalse(outbox.clearIntentIsActive)
        XCTAssertNil(try pairingStateStore.loadPending())
    }

    func testConfirmedResetPersistsIntentBeforeNonCooperativeBackgroundDrain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthBridgeResetAdmissionTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "HealthBridgeResetAdmissionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(),
            synchronize: { true }
        )
        try settingsStore.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-device-credential",
            rotateBindingID: true
        )
        let receiverBindingID = try XCTUnwrap(settingsStore.receiverBindingID)
        let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        try enqueueSyntheticItems(count: 36, in: outbox, receiverBindingID: receiverBindingID)

        let mailboxItem = try XCTUnwrap(try outbox.pendingItems().first)
        let mailboxPayload = try Data(contentsOf: mailboxItem.fileURL)
        _ = try outbox.finalizeMailboxEnvelope(
            itemID: mailboxItem.id,
            envelope: Data("synthetic-mailbox-envelope".utf8),
            expectedPayloadSHA256: SHA256.hash(data: mailboxPayload)
                .map { String(format: "%02x", $0) }
                .joined()
        )

        let pairingStateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "synthetic-installation" },
            deviceCredentialGenerator: { "synthetic-pairing-credential" }
        )

        let drainStarted = expectation(description: "background drain started")
        let blockingDrain = BlockingBootstrapCleanup(
            releaseOnCancellation: false,
            onStart: { drainStarted.fulfill() },
            onCancel: {}
        )
        defer { blockingDrain.release() }
        let viewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            terminalBackgroundPayloadDrain: {
                await blockingDrain.wait().fullyFinalized
            },
            terminalRecoveryDrainTimeoutNanoseconds: 100_000_000
        )

        let resetReturned = expectation(description: "confirmed reset returned after bounded drain")
        let resetTask = Task { @MainActor in
            await viewModel.clearPendingOutbox()
            resetReturned.fulfill()
        }
        await fulfillment(of: [drainStarted, resetReturned], timeout: 1)
        await resetTask.value

        XCTAssertEqual(try outbox.pendingItems().count, 36)
        XCTAssertTrue(outbox.terminalResetRequestIsActive)
        XCTAssertFalse(outbox.clearIntentIsActive)

        blockingDrain.release()
        let relaunchedViewModel = try makeViewModel(
            root: root,
            defaults: defaults,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            outbox: outbox,
            terminalBackgroundPayloadDrain: { true },
            terminalRecoveryDrainTimeoutNanoseconds: 100_000_000
        )
        await relaunchedViewModel.bootstrap()

        XCTAssertEqual(try outbox.pendingItems().count, 0)
        XCTAssertFalse(outbox.terminalResetRequestIsActive)
        XCTAssertFalse(outbox.clearIntentIsActive)
    }

    private func enqueueSyntheticItems(
        count: Int,
        in outbox: FileOutbox,
        receiverBindingID: String
    ) throws {
        for sequence in 0..<count {
            let payload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(
                now: Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence))
            ))
            _ = try outbox.enqueue(payload, receiverIdentity: receiverBindingID)
        }
    }

    func testHTTPPendingPairingRetryStillAdvancesGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HTTPPairingRetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "HTTPPairingRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ReceiverSettingsStore(
            userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true }
        )
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        let pending = try state.markRedemptionReady(state.stage(invitation: syntheticInvitation()), binding: "")
        XCTAssertNil(pending.mailboxBootstrap)
        let recorder = PayloadFenceNetworkRecorder()
        PayloadFenceURLProtocol.networkRecorder = recorder
        defer { PayloadFenceURLProtocol.networkRecorder = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let viewModel = try makeViewModel(
            root: root, defaults: defaults, settingsStore: settings, pairingStateStore: state,
            outbox: FileOutbox(directory: root.appendingPathComponent("outbox")),
            receiverClient: ReceiverClient(session: session),
            cancelInheritedLegacyUploads: {
                BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true)
            },
            platformBackgroundPayloadDrain: { true }
        )
        let originalGeneration = settings.receiverSettingsGeneration
        await viewModel.bootstrap()
        await viewModel.waitForBootstrapAndForegroundWork()
        let firstGeneration = settings.receiverSettingsGeneration
        XCTAssertGreaterThan(firstGeneration, originalGeneration)
        XCTAssertEqual(recorder.invocationCount, 1)
        // The fixture's ordinary {"status":"ok"} body is not a pairing completion.
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertEqual(try state.loadPending(), pending)
        await viewModel.retryPendingPairing()
        await viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertGreaterThan(settings.receiverSettingsGeneration, firstGeneration)
        XCTAssertEqual(recorder.invocationCount, 2)
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertEqual(try state.loadPending(), pending)
    }

    private func syntheticInvitation() throws -> ReceiverPairingInvitation {
        try ReceiverPairingInvitation(jsonData: Data(
            """
            {
              "schema_id": "health_bridge.receiver_pairing_invitation.v2",
              "schema_version": "2.0.0",
              "label": "Synthetic reset regression",
              "receiver_url": "http://127.0.0.1:8765/v1/batches",
              "redeem_url": "http://127.0.0.1:8765/v1/pairing/redeem",
              "invitation_secret": "synthetic-invitation-credential",
              "expires_at": "2099-01-01T00:00:00Z"
            }
            """.utf8
        ))
    }

    func testAutomaticSleepPersistenceFailuresPreserveRetryWorkAcrossACK() async throws {
        for point in [SleepStoreFaultFixture.Point.pendingSave, .manifestSave, .pendingClear].shuffled() {
            try await exerciseSleepStoreFailure(point)
        }
    }

    func testAutomaticSleepStoreCancellationRetainsPendingState() async throws {
        let fixture = try SleepStoreFaultFixture(point: .manifestSave)
        defer { fixture.cleanUp() }
        let runtime = try await makeSleepStoreFaultRuntime(fixture)
        fixture.store.failure = CancellationError()
        fixture.store.faultEnabled = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(recordedSleepFailure(runtime.viewModel)?.category, .cancellation)
        XCTAssertEqual(recordedSleepFailure(runtime.viewModel)?.stage, .transport)
        XCTAssertEqual(try fixture.store.loadPendingTransition(), fixture.pending)
        XCTAssertEqual(try fixture.store.loadManifest(), fixture.reservation)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [fixture.pending.payload])
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 1)
        XCTAssertTrue(runtime.viewModel.canSyncSleep)
        fixture.store.faultEnabled = false
        _ = await runtime.viewModel.syncRecentSleepSessions()
        XCTAssertNil(try fixture.store.loadPendingTransition())
        XCTAssertEqual(try fixture.store.loadManifest(), fixture.pending.manifest)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [fixture.pending.payload, fixture.pending.payload])
    }

    func testAutomaticDirectExpiryKeepsSleepEligibleAcrossDrainStates() async throws {
        enum Backlog: CaseIterable { case none, retained, controlOnly, blockedDrain }
        for backlog in Backlog.allCases.shuffled() {
            try await exerciseAutomaticDirectExpiry(
                retainedBacklog: backlog != .none, initiallyBlockedDrain: backlog == .blockedDrain,
                controlProbeBacklog: backlog == .controlOnly
            )
        }
    }

    func testNutritionCapabilityCancellationAndEarlyHandoffKeepIndependentLanesMoving() async throws {
        enum Scenario: CaseIterable { case sleep, quantity, earlyHandoff, stalledRead }
        for scenario in Scenario.allCases.shuffled() {
            try await exerciseNutritionCapabilityCollection(
                support: scenario == .earlyHandoff ? true : nil,
                independentType: scenario == .sleep ? "sleep_analysis" : "heart_rate",
                scheduledCapabilityRead: scenario == .stalledRead, earlyHandoff: scenario == .earlyHandoff
            )
        }
    }

    func testNutritionOnlyCollectionRequiresFreshSupportOrRetainsGeneration() async throws {
        for supported in [false, true].shuffled() {
            try await exerciseNutritionCapabilityCollection(support: supported, independentType: nil)
        }
    }


    private func exerciseNutritionCapabilityCollection(
        support: Bool?, independentType: String?, scheduledCapabilityRead: Bool = false,
        earlyHandoff: Bool = false
    ) async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.markPendingObserverTypeCodes(["dietary_protein"])
        if independentType != "sleep_analysis" {
            try fixture.background.clearPendingObserverTypeCodes(
                matching: fixture.generations, typeCodes: ["sleep_analysis"]
            )
        }
        if let independentType, independentType != "sleep_analysis" {
            try fixture.background.markPendingObserverTypeCodes([independentType])
        }
        let generations = try fixture.background.loadPendingObserverTypeCodeGenerations()
        let recorder = fixture.recorder
        var retainedNutritionPayload: Data?
        if scheduledCapabilityRead {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
                samples: [HealthKitQuantitySampleSummary(
                    uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000174")),
                    typeCode: "dietary_protein", start: now, end: now.addingTimeInterval(60), value: 1
                )],
                selectedTypeCodes: ["dietary_protein"], windowStart: now, windowEnd: now.addingTimeInterval(60)
            ))
            let payload = try HealthBridgeBatchEncoder().encode(batch)
            retainedNutritionPayload = payload
            _ = try fixture.outbox.enqueueSequence(
                [payload], receiverIdentity: try XCTUnwrap(fixture.settings.receiverBindingID),
                pendingGenerationRetirements: ["dietary_protein": try XCTUnwrap(generations["dietary_protein"])]
            )
        }
        let schedulingStarted = scheduledCapabilityRead
            ? expectation(description: "Background capability request started") : nil
        if let schedulingStarted {
            recorder.setHeldCapabilityHandler { schedulingStarted.fulfill() }
        }
        if let support { recorder.setCapabilitySupport(support) }
        PayloadFenceURLProtocol.networkRecorder = recorder
        var nutritionReads = 0
        var independentQuantityReads = 0
        var handedOffIDs: [String] = []
        let selected = ["dietary_protein"] + (independentType.map { [$0] } ?? [])
        let client = ReceiverClient(session: fixture.session)
        let receiverURL = try XCTUnwrap(URL(string: fixture.settings.receiverURLString))
        let bearer = try fixture.settings.loadBearerToken()
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: client,
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                fileURL: fixture.root.appendingPathComponent("diagnostics.json")
            ),
            sleepManifestStore: fixture.sleep,
            readAnchoredSleepChanges: { anchor, _, now in
                fixture.readAnchors.append(anchor)
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [HealthKitSleepChildSample(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000172")),
                        stage: "core", start: now.addingTimeInterval(-3600), end: now
                    )],
                    deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: now
                )
            },
            automaticSyncEligibleTypeCodesForTesting: selected,
            scheduleDirectBackgroundUploads: {
                if earlyHandoff {
                    let fresh = try fixture.outbox.pendingItems().map(\.id).filter { !handedOffIDs.contains($0) }
                    if handedOffIDs.isEmpty { XCTAssertEqual(nutritionReads, 0) }
                    handedOffIDs += fresh
                    return .init(resumed: Set(fresh))
                }
                if scheduledCapabilityRead {
                    _ = await client.receiverCapabilities(forBatchURL: receiverURL, bearerToken: bearer)
                    if Task.isCancelled { fixture.cancelledSchedulingCount += 1 }
                    try Task.checkCancellation()
                }
                return .init()
            },
            terminalBackgroundPayloadDrain: { true }, platformBackgroundPayloadDrain: { true },
            readAnchoredQuantityChanges: { type, _, start, now in
                if NutritionCompatibility.isNutrition(type) {
                    nutritionReads += 1
                    XCTAssertEqual(support, true, "Nutrition must not read before supported capabilities.")
                    XCTAssertGreaterThan(recorder.capabilityRequestCount, 0)
                } else {
                    independentQuantityReads += 1
                    XCTAssertEqual(type, independentType)
                }
                return HealthKitAnchoredQuantityChanges(
                    typeCode: type,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000173")),
                        typeCode: type, start: now.addingTimeInterval(-60), end: now, value: 1
                    )],
                    deletedSamples: [],
                    anchorCursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 173)),
                    windowStart: start ?? now.addingTimeInterval(-60), windowEnd: now
                )
            }
        )
        await viewModel.bootstrap()
        viewModel.directApplicationState = { (!earlyHandoff, 30) }
        if let schedulingStarted {
            viewModel.schedulePendingBackgroundOutboxUploadsIfAllowed()
            await fulfillment(of: [schedulingStarted], timeout: 10)
        }
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Only synthetic readers may run.") }, stopQuery: { _ in },
            enableDelivery: { _, completion in completion(false, nil) }, disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in },
            beginBackgroundOwner: { expire in
                if support == nil { recorder.setHeldCapabilityHandler { expire() } }
                return {}
            },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel, automaticSyncPlatform: platform
        )
        // Reverse the quantity case's request order; the engine still canonicalizes it.
        let requested = independentType == "heart_rate" ? Array(selected.reversed()) : selected
        await runtime.automaticSyncRuntime.runAutomaticSync(
            reason: earlyHandoff ? .observerBatch(typeCodes: requested) : .launchCatchUp
        )
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertGreaterThan(recorder.capabilityRequestCount, 0)
        let remaining = try fixture.background.loadPendingObserverTypeCodeGenerations()
        if earlyHandoff {
            XCTAssertEqual(independentQuantityReads, 1)
            XCTAssertEqual(nutritionReads, 1)
            XCTAssertTrue(recorder.acceptedPayloads.isEmpty)
            XCTAssertEqual(remaining, generations)
            let items = try fixture.outbox.pendingItems()
            XCTAssertEqual(handedOffIDs, items.map(\.id))
            XCTAssertEqual(Set(handedOffIDs).count, 2)
            let batches = try items.map {
                try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL))
            }
            XCTAssertEqual(batches.flatMap(\.samples).map(\.typeCode), ["heart_rate", "dietary_protein"])
            for (type, generation) in generations {
                XCTAssertTrue(try fixture.outbox.hasPendingGenerationRetirement(typeCode: type, generation: generation))
            }
            return
        }
        if let retainedNutritionPayload {
            XCTAssertEqual(fixture.cancelledSchedulingCount, 1)
            XCTAssertEqual(independentQuantityReads, 1)
            XCTAssertEqual(nutritionReads, 0)
            XCTAssertEqual(remaining, generations)
            let items = try fixture.outbox.pendingItems()
            XCTAssertEqual(items.count, 2)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(items.first).fileURL), retainedNutritionPayload)
            XCTAssertTrue(recorder.acceptedPayloads.isEmpty)
            return
        } else if independentType == "sleep_analysis" {
            XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
            XCTAssertEqual(try fixture.sleep.loadManifest()?.anchorCursorValue, fixture.nextAnchor)
            XCTAssertEqual(try fixture.sleep.loadManifest()?.activeChildSamples.count, fixture.children.count + 1)
            XCTAssertNil(try fixture.sleep.loadPendingTransition())
            XCTAssertEqual(recorder.acceptedPayloads.count, 1)
            XCTAssertEqual(remaining, ["dietary_protein": try XCTUnwrap(generations["dietary_protein"])])
        } else if independentType == "heart_rate" {
            XCTAssertEqual(independentQuantityReads, 1)
            XCTAssertTrue(fixture.readAnchors.isEmpty)
            XCTAssertEqual(recorder.acceptedPayloads.count, 1)
            let payload = try XCTUnwrap(recorder.acceptedPayloads.first)
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
            XCTAssertEqual(batch.samples.map(\.typeCode), ["heart_rate"])
            XCTAssertEqual(remaining, ["dietary_protein": try XCTUnwrap(generations["dietary_protein"])])
        } else if support == true {
            XCTAssertEqual(nutritionReads, 1)
            XCTAssertEqual(recorder.acceptedPayloads.count, 1)
            XCTAssertTrue(remaining.isEmpty)
        } else {
            XCTAssertEqual(recorder.acceptedPayloads.count, 0)
            XCTAssertEqual(remaining, generations)
        }
        if support != true { XCTAssertEqual(nutritionReads, 0) }
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testCollectionAfterConcurrentDrainStillSchedulesItsNewPayload() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let olderProbe = try HealthBridgeBatchEncoder().encode(
            ConnectionTestBatchFactory.make(now: Date(timeIntervalSince1970: 1_700_000_000))
        )
        _ = try fixture.outbox.enqueue(
            olderProbe, receiverIdentity: try XCTUnwrap(fixture.settings.receiverBindingID)
        )
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let viewModel = runtime.viewModel
        let responseGate = HeldFirstProtocolResponse()
        defer { _ = responseGate.release() }
        fixture.recorder.setHeldResponseHandler { responseGate.holdFirst($0) }
        fixture.recorder.setFailedCursorKinds([SleepSyncBatchFactory.anchoredCursorKind])
        let scheduledBefore = fixture.directScheduleCount
        let automaticAdmitted = expectation(description: "Automatic work waits behind the connection test")
        let runID = UUID()
        let diagnosticsURL = fixture.root.appendingPathComponent("diagnostics.json")
        // The direct runtime marks the foreground catch-up accepted before collection.
        let subscription = viewModel.$automaticSyncLaneDiagnosticLine.sink { _ in
            let record = AutomaticSyncDiagnosticStore(fileURL: diagnosticsURL).latestRecord
            if record?.runID == runID, record?.runOutcome == .accepted {
                automaticAdmitted.fulfill()
            }
        }
        defer { subscription.cancel() }

        let connectionTest = Task { await viewModel.sendConnectionTestBatch() }
        await fulfillment(of: [responseGate.held], timeout: 10)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 2)
        let automatic = Task {
            await runtime.automaticSyncRuntime.runAutomaticSync(
                reason: .launchCatchUp, diagnosticRunID: runID
            )
        }
        await fulfillment(of: [automaticAdmitted], timeout: 10)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 2)
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        XCTAssertTrue(responseGate.release(), "The matching admission must arrive with the response still held.")
        await connectionTest.value
        await automatic.value
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(fixture.recorder.acceptedPayloads.count, 2, "Only the two connection probes were accepted.")
        XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        let pending = try XCTUnwrap(fixture.sleep.loadPendingTransition())
        let items = try fixture.outbox.pendingItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, pending.outboxItemID)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertGreaterThan(fixture.directScheduleCount, scheduledBefore,
            "New payloads must be detected inside collection's gate, after the earlier owner drains its items.")
    }

    func testAutomaticDirectCollectionThrowSchedulesOnlyNewDurableWork() async throws {
        for enqueueBeforeThrow in [false, true] {
            let fixture = try AutomaticStepsFaultFixture()
            defer { fixture.cleanUp() }
            let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            let pending = try fixture.admit(["steps"])
            let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
            let probe = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: Date()))
            _ = try outbox.enqueue(probe, receiverIdentity: fixture.receiverBindingID)
            let scheduledBefore = fixture.declinedBackgroundSchedules

            let viewModel = runtime.viewModel
            let engine = AutomaticSyncEngine(
                pendingStore: BackgroundSyncSettingsStore(
                    userDefaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
                ),
                processType: { type, generations in
                    await viewModel.processAutomaticSyncType(type, pendingGenerations: generations)
                },
                performOpportunity: { opportunity, processPendingTypes in
                    let diagnostic = await viewModel.performAutomaticSyncOpportunity(opportunity: opportunity) {
                        if enqueueBeforeThrow {
                            _ = try await processPendingTypes()
                            XCTAssertEqual(fixture.declinedBackgroundSchedules, scheduledBefore,
                                "Scheduling must wait for the collection gate to release.")
                        }
                        throw AutomaticStepsFaultFixture.ReadFailure.injected
                    }
                    XCTAssertEqual(diagnostic.record.failure?.stage, .store)
                }
            )

            try await engine.requestRun(reason: .observerBatch(typeCodes: ["steps"]))

            let items = try outbox.pendingItems()
            XCTAssertEqual(items.count, enqueueBeforeThrow ? 2 : 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(items.first).fileURL), probe)
            if enqueueBeforeThrow {
                let raw = try JSONDecoder().decode(
                    HealthBridgeBatchV1.self, from: Data(contentsOf: XCTUnwrap(items.last).fileURL)
                )
                XCTAssertEqual(raw.samples.map(\.value), [17])
            }
            XCTAssertEqual(fixture.declinedBackgroundSchedules - scheduledBefore, enqueueBeforeThrow ? 1 : 0)
            XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
            XCTAssertEqual(try fixture.pending(), pending)
            XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        }
    }

    func testConnectionTestResponseArrivingAfterReleaseDoesNotInstallAHold() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let responseGate = HeldFirstProtocolResponse()
        XCTAssertFalse(responseGate.release(), "No callback has arrived yet.")
        fixture.recorder.setHeldResponseHandler { resume in
            let held = responseGate.holdFirst(resume)
            XCTAssertFalse(held, "An early release must disarm the gate for this late response.")
            if held { _ = responseGate.release() } // Let the red case finish instead of hanging.
            return held
        }

        await runtime.viewModel.sendConnectionTestBatch()

        XCTAssertEqual(fixture.recorder.acceptedPayloads.count, 1)
        XCTAssertFalse(responseGate.release(), "The callback must not be retained or resumed twice.")
    }

    func testExpiredAutomaticCollectionFinishesWhileSchedulingIsSuspended() async throws {
        for expireWhileWaiting in [false, true] {
            try await exerciseExpiredAutomaticCollection(expireWhileWaiting: expireWhileWaiting)
        }
    }

    private func exerciseExpiredAutomaticCollection(expireWhileWaiting: Bool) async throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeStepsFaultRuntime(fixture, inlineControl: true, platformBackgroundPayloadDrain: { true })
        let viewModel = runtime.viewModel
        await viewModel.waitForBootstrapAndForegroundWork()
        let pending = try fixture.admit(["steps"])
        let outbox = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let schedulesBefore = fixture.declinedBackgroundSchedules
        let schedulingEntered = expectation(description: "Independent retry reached the scheduler")
        let timing = expireWhileWaiting ? "after joining scheduler" : "before handoff"
        let ownerFinished = expectation(description: "Owner expired \(timing) finished while retry was held")
        let (release, gate) = AsyncStream<Void>.makeStream()
        var expire: AutomaticSyncEngine.CancelOwner?
        var schedulerReleased = false
        fixture.beforeBackgroundSchedule = {
            schedulingEntered.fulfill()
            if expireWhileWaiting {
                // Both tasks are on the main actor. The scheduler can only run after
                // the owner suspends in the scheduling handoff.
                XCTAssertNotNil(expire)
                expire?()
            }
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
            XCTAssertTrue(schedulerReleased, "Only the test may release the independent retry")
            XCTAssertFalse(Task.isCancelled, "Expiring the owner must not cancel the scheduler")
        }
        let engine = AutomaticSyncEngine(
            pendingStore: BackgroundSyncSettingsStore(
                userDefaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
            ),
            processType: { type, generations in
                await viewModel.processAutomaticSyncType(type, pendingGenerations: generations)
            },
            performOpportunity: { opportunity, processPendingTypes in
                let diagnostic = await viewModel.performAutomaticSyncOpportunity(opportunity: opportunity) {
                    _ = try await processPendingTypes()
                    XCTAssertEqual(try outbox.pendingItems().count, 1)
                    if !expireWhileWaiting {
                        try XCTUnwrap(expire)()
                        try Task.checkCancellation()
                    }
                    throw AutomaticStepsFaultFixture.ReadFailure.injected
                }
                XCTAssertEqual(diagnostic.record.runOutcome, .interrupted)
            },
            startOwner: { cancel in
                expire = cancel
                return { ownerFinished.fulfill() }
            }
        )

        let run = Task { try await engine.requestRun(reason: .observerBatch(typeCodes: ["steps"])) }
        await fulfillment(of: [schedulingEntered, ownerFinished], timeout: 5)
        XCTAssertEqual(fixture.declinedBackgroundSchedules, schedulesBefore, timing)
        schedulerReleased = true
        gate.finish()
        try await run.value
        await viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertEqual(fixture.declinedBackgroundSchedules, schedulesBefore + 1, timing)
        let items = try outbox.pendingItems()
        XCTAssertEqual(items.count, 1)
        let raw = try JSONDecoder().decode(
            HealthBridgeBatchV1.self, from: Data(contentsOf: XCTUnwrap(items.first).fileURL)
        )
        XCTAssertEqual(raw.samples.map(\.value), [17])
        XCTAssertEqual(try fixture.pending(), pending)
        XCTAssertEqual(try fixture.stepCursor(), fixture.previousAnchor)
        XCTAssertNil(viewModel.lastAcceptedTransferObservation)
    }

    func testAutomaticCollectionRecoversAfterInterruptedSleepDurableBoundaries() async throws {
        for boundary in [Issue96CodecCase.firstJournal, .trackedJournal] {
            try await runIssue96SuspensionFence(boundary, invalidation: .cancel, resumeAfterCancellation: true)
        }
    }

    private func exerciseAutomaticDirectExpiry(
        retainedBacklog: Bool, initiallyBlockedDrain: Bool = false, controlProbeBacklog: Bool = false
    ) async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.markPendingObserverTypeCodes(["heart_rate"])
        let selectedTypes = controlProbeBacklog
            ? ["heart_rate", "sleep_analysis", "steps"] : ["heart_rate", "sleep_analysis"]
        if controlProbeBacklog { try fixture.background.markPendingObserverTypeCodes(["steps"]) }
        let transferReached = controlProbeBacklog
            ? expectation(description: "Collection releases its gate and reaches both probe transfers") : nil
        transferReached?.expectedFulfillmentCount = 2
        var retainedPayload: Data?
        if retainedBacklog {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let batch: HealthBridgeBatchV1
            if controlProbeBacklog {
                batch = ConnectionTestBatchFactory.make(now: now)
            } else {
                batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000173")),
                        typeCode: "heart_rate", start: now, end: now.addingTimeInterval(60), value: 71
                    )],
                    selectedTypeCodes: ["heart_rate"], windowStart: now, windowEnd: now.addingTimeInterval(120),
                    generatedAt: now
                ))
            }
            let payload = try HealthBridgeBatchEncoder().encode(batch)
            retainedPayload = payload
            let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
            _ = try fixture.outbox.enqueueSequence(
                [payload], receiverIdentity: binding,
                cursorCheckpoint: controlProbeBacklog ? nil : FileOutboxCursorCheckpoint(
                    receiverIdentity: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                    cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "heart_rate"),
                    cursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 173))
                ),
                pendingGenerationRetirements: controlProbeBacklog ? [:] : ["heart_rate": 1]
            )
            if !controlProbeBacklog {
                try fixture.background.markPendingObserverTypeCodes(["heart_rate"])
            }
        }
        let generations = try fixture.background.loadPendingObserverTypeCodeGenerations()
        var quantityReadCount = 0
        var stepReadCount = 0
        var stepDailyReadCount = 0
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(
                fileURL: fixture.root.appendingPathComponent("diagnostics.json")
            ),
            sleepManifestStore: fixture.sleep,
            readAnchoredSleepChanges: { anchor, _, now in
                fixture.readAnchors.append(anchor)
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [], deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor, receivedAt: now
                )
            },
            readAnchoredStepChanges: { anchor, _, now in
                stepReadCount += 1
                XCTAssertNil(anchor, "A connection probe cannot select a HealthKit anchor.")
                return HealthKitAnchoredStepChanges(
                    stepSamples: [HealthKitStepSampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000175")),
                        start: now.addingTimeInterval(-60), end: now, count: 17
                    )],
                    deletedStepSamples: [],
                    anchorCursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 175)),
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            },
            automaticSyncEligibleTypeCodesForTesting: selectedTypes,
            readDailyActivityAggregates: { types, start, end, calendar in
                guard controlProbeBacklog else {
                    XCTFail("Daily Steps was not selected.")
                    return []
                }
                stepDailyReadCount += 1
                XCTAssertEqual(types, ["steps"])
                let today = calendar.startOfDay(for: end)
                let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
                XCTAssertLessThanOrEqual(start, yesterday)
                return [HealthKitDailyActivityAggregate(
                    typeCode: "steps", dayStart: yesterday, dayEnd: today, value: 123,
                    timeZoneIdentifier: calendar.timeZone.identifier
                )]
            },
            scheduleDirectBackgroundUploads: { .init() },
            terminalBackgroundPayloadDrain: { true },
            platformBackgroundPayloadDrain: { fixture.platformDrainReady },
            readAnchoredQuantityChanges: { type, _, start, now in
                quantityReadCount += 1
                return HealthKitAnchoredQuantityChanges(
                    typeCode: type,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000171")),
                        typeCode: type, start: now, end: now, value: 70
                    )],
                    deletedSamples: [],
                    anchorCursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 171)),
                    windowStart: start ?? now, windowEnd: now
                )
            }
        )
        await viewModel.bootstrap()
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Only synthetic readers may run.") }, stopQuery: { _ in },
            enableDelivery: { _, completion in completion(false, nil) }, disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in },
            beginBackgroundOwner: { expire in
                if retainedBacklog {
                    fixture.recorder.setHeldResponseHandler { _ in
                        transferReached?.fulfill()
                        expire()
                        return true
                    }
                } else {
                    fixture.recorder.setBeforeResponse { _, _ in expire() }
                }
                return {}
            },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel, automaticSyncPlatform: platform
        )

        if initiallyBlockedDrain {
            XCTAssertTrue(viewModel.canSyncSleep, "Bootstrap must finish before testing an incomplete collection drain.")
            fixture.platformDrainReady = false
            await runtime.automaticSyncRuntime.runAutomaticSync(
                reason: .observerBatch(typeCodes: ["heart_rate", "sleep_analysis"])
            )
            XCTAssertTrue(fixture.readAnchors.isEmpty)
            XCTAssertNil(try fixture.sleep.loadPendingTransition())
            XCTAssertEqual(try fixture.outbox.pendingItems().count, 1)
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), generations)
            fixture.platformDrainReady = true
        }
        let runs = Task { @MainActor in
            for _ in 0..<(retainedBacklog ? 2 : 1) {
                guard !Task.isCancelled else { return }
                await runtime.automaticSyncRuntime.runAutomaticSync(
                    reason: .launchCatchUp
                )
            }
        }
        if let transferReached {
            // The timeout is only a deadlock circuit breaker; the transport event synchronizes.
            await fulfillment(of: [transferReached], timeout: 10)
            runs.cancel()
            await runtime.automaticSyncRuntime.cancelAndWait()
        }
        await runs.value
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
        if controlProbeBacklog {
            XCTAssertEqual(quantityReadCount, 1)
            XCTAssertEqual(stepReadCount, 1)
            XCTAssertEqual(stepDailyReadCount, 0)
        }
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        let pending = try XCTUnwrap(fixture.sleep.loadPendingTransition())
        XCTAssertEqual(pending.manifest.anchorCursorValue, fixture.nextAnchor)
        XCTAssertEqual(pending.manifest.publishedSessions, fixture.initialManifest.publishedSessions)
        let items = try fixture.outbox.pendingItems()
        let healthItems = controlProbeBacklog ? Array(items.dropFirst()) : items
        let queuedBatches = try healthItems.map {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL))
        }
        let queuedTypes = queuedBatches.flatMap { $0.healthTypes.map(\.typeCode) }
        XCTAssertEqual(Set(queuedTypes), Set(selectedTypes))
        if controlProbeBacklog {
            let queuedStepSamples = queuedBatches.flatMap(\.samples).filter { $0.typeCode == "steps" }
            XCTAssertEqual(queuedStepSamples.map { $0.metadata["sample_kind"] ?? "" },
                ["raw_quantity"], "Daily collection must wait for raw acceptance.")
            XCTAssertEqual(queuedStepSamples.map(\.value), [17])

            let cursors = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
            let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
            for kind in [
                GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps"),
                StepCountSyncBatchFactory.anchoredCursorKind,
                DailyActivityAggregateSyncPolicy.cursorKind,
            ] {
                XCTAssertNil(try cursors.cursorValue(
                    receiverBindingID: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                    cursorKind: kind
                ), "A held connection probe cannot commit \(kind).")
            }
        }
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), generations)
        if let retainedPayload {
            if !controlProbeBacklog {
                XCTAssertEqual(quantityReadCount, 0, "A retained cursor blocks its own lane, not unrelated Sleep.")
            }
            XCTAssertEqual(items.count, controlProbeBacklog ? 4 : 2,
                "Repeated failed delivery must not duplicate any payload.")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(items.first).fileURL), retainedPayload)
            XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
            XCTAssertEqual(fixture.recorder.invocationCount, 2)
        }
    }

    func testOrphanFullSleepPageResumesAtACKThenConfirmsEmptyWithoutObserver() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let lane = "sleep_analysis"
        try fixture.background.clearPendingObserverTypeCodes(matching: fixture.generations, typeCodes: [lane])
        let generation = fixture.settings.receiverSettingsGenerationToken
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(addedSamples: [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: Date(), mayHaveMoreChanges: true),
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil
        ))
        try fixture.sleep.savePendingTransition(SleepSyncPendingTransition(
            payload: try HealthBridgeBatchEncoder().encode(transition.batch),
            manifest: transition.manifest, receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
            connectionGeneration: generation, mayHaveMoreChanges: true
        ))
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let vm = runtime.viewModel
        vm.directExecutionContext = { _, _ in .activeForeground }
        XCTAssertTrue(vm.directProcessingSnapshot().orphanSleep)
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertFalse(try fixture.background.hasSleepSuccessor())
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        XCTAssertEqual(try fixture.sleep.loadManifest(), transition.manifest)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(vm.directProcessingSnapshot().sleepSuccessor)
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertEqual(fixture.readAnchors, [fixture.nextAnchor])
        XCTAssertFalse(try fixture.background.hasSleepSuccessor())
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
    }

    func testReplayedSleepJournalDoesNotRetireAYoungerUnreadGeneration() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: Date()
            ),
            receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
            historyDepth: .allAvailable, historyStartDate: nil
        ))
        try fixture.sleep.savePendingTransition(SleepSyncPendingTransition(
            payload: try HealthBridgeBatchEncoder().encode(transition.batch),
            manifest: transition.manifest,
            receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
            connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        ))
        try fixture.background.markPendingObserverTypeCodes(["sleep_analysis"])
        let younger = try fixture.background.loadPendingObserverTypeCodeGenerations()
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)

        XCTAssertTrue(fixture.readAnchors.isEmpty, "Replaying an old journal is not a fresh HealthKit query.")
        XCTAssertEqual(try fixture.sleep.loadManifest(), transition.manifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), younger)

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        await runtime.automaticSyncRuntime.cancelAndWait()
        XCTAssertEqual(fixture.readAnchors, [fixture.nextAnchor])
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
    }

    func testForegroundSleepRestartRespectsDurableACKAndCleanupState() async throws {
        for state in ForegroundSleepRestartState.allCases.shuffled() {
            try await runForegroundSleepRestart(state)
        }
    }

    func testReceiverSettingsSaveKeepsGenerationForPendingSleepCleanup() async throws {
        enum Evidence: CaseIterable { case payload, missing, legacy }
        for evidence in Evidence.allCases.shuffled() {
            try await runReceiverSettingsSaveWithPendingSleepCleanup(
                payloadStillPresent: evidence == .payload, legacyUnchecked: evidence == .legacy
            )
        }
    }

    func testColdLegacySleepACKWithoutJournalPausesSleepUntilConfirmedResetFinishes() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires the isolated app test host.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let (item, pending) = try Self.stageSleepForConnectionTransition(
            settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
            previous: fixture.initialManifest, generations: fixture.generations
        )
        XCTAssertNotNil(try fixture.outbox.recordDirectUploadAccepted(
            itemID: item.id, receiverIdentity: pending.receiverBindingID
        ))
        try fixture.sleep.saveManifest(pending.manifest)
        try fixture.sleep.clearPendingTransition(id: pending.id)
        let outbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let store = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        var drains = 0
        var enqueues = 0
        var quantityReads: [String] = []
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: store, outbox: outbox, terminalDrain: {
                drains += 1
                return false
            },
            readAnchoredQuantityChanges: { type, _, start, now in
                quantityReads.append(type)
                return HealthKitAnchoredQuantityChanges(
                    typeCode: type, samples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor,
                    windowStart: start ?? now, windowEnd: now
                )
            },
            requestProjectionReadAuthorization: { _ in XCTFail("Sleep authorization reached during hold") },
            beforeBootstrap: { $0.observeSleepEnqueueAttemptForTesting = { enqueues += 1 } }
        )
        let model = runtime.viewModel
        XCTAssertTrue(model.automaticSyncRuntimeIsReady)
        XCTAssertEqual(model.pendingOutboxCount, 0)
        XCTAssertFalse(model.hasPendingSleepTransition)
        XCTAssertFalse(model.hasPendingPrivateStorageRecovery)
        XCTAssertEqual(
            model.acceptedFinalizationRecoveryMessage,
            "The server accepted an earlier upload, but this iPhone no longer has enough evidence to finish its local processing safely. Sleep sync is paused to avoid accidentally sending Sleep twice."
        )
        let automatic = await model.processAutomaticSyncType("sleep_analysis", pendingGenerations: fixture.generations)
        XCTAssertEqual(automatic, .deferredCovering(fixture.generations))
        try fixture.background.markPendingObserverTypeCodes(["steps", "weight", "workouts"])
        var visitedTypes: [String] = []
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.background,
            processType: { typeCode, generations in
                visitedTypes.append(typeCode)
                return await model.processAutomaticSyncType(typeCode, pendingGenerations: generations)
            }
        )
        try await engine.requestRun(reason: .manualSync)
        XCTAssertEqual(visitedTypes, ["sleep_analysis", "steps", "weight", "workouts"])
        XCTAssertEqual(quantityReads, ["weight"])
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        let manual = await model.syncRecentSleepSessions()
        XCTAssertFalse(manual)
        XCTAssertTrue(model.statusIsError)
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        XCTAssertEqual(enqueues, 0)

        model.requestBackgroundSyncEnabled(false)
        await model.waitForAutomaticSyncDisableCleanup()
        let connection = try fixture.settings.currentConnectionRecordV2()
        model.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        await model.saveReceiverSettings()
        XCTAssertTrue(model.statusMessage.contains("code=transition_requires_empty_outbox"))
        let disconnect = await model.disconnectReceiver()
        guard case .rejected(_, 0, true) = disconnect else {
            return XCTFail("Expected a preserved connection and zero payloads")
        }
        model.pairingImportText = String(decoding: try JSONEncoder().encode(syntheticInvitation()), as: UTF8.self)
        await model.importPairingText()
        XCTAssertTrue(model.statusIsError)
        XCTAssertTrue(model.statusMessage.contains("code=pairing_commit_outbox_not_empty"))
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), connection)
        XCTAssertEqual(drains, 0)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertTrue(try outbox.hasUncheckedDirectAcknowledgment(itemID: item.id, receiverBindingID: pending.receiverBindingID))
        XCTAssertEqual(try store.loadManifest(), pending.manifest)
        XCTAssertNil(try store.loadPendingTransition())
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)

        await model.clearPendingOutbox()
        XCTAssertEqual(drains, 1)
        XCTAssertTrue(outbox.terminalResetRequestIsActive)
        XCTAssertFalse(outbox.clearIntentIsActive)
        XCTAssertEqual(try outbox.acceptedFinalizationHold()?.reason, .proofMissing)
        XCTAssertNotNil(model.acceptedFinalizationRecoveryMessage)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        let reopened = try FileOutbox(directory: outbox.directoryURL)
        let resumed = try await makeIssue96CodecRuntime(fixture, store: store, outbox: reopened)
        XCTAssertFalse(reopened.destructiveRecoveryIsRequested)
        XCTAssertNil(try reopened.acceptedFinalizationHold())
        XCTAssertNil(resumed.viewModel.acceptedFinalizationRecoveryMessage)
        XCTAssertNil(try store.loadManifest())
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        #endif
    }

    func testSaveRechecksPayloadlessSleepReceiptCreatedDuringDrain() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let before = try fixture.settings.currentConnectionRecordV2()
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep, terminalDrain: {
            do {
                let (item, pending) = try Self.stageSleepForConnectionTransition(
                    settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
                    previous: fixture.initialManifest, generations: fixture.generations
                )
                _ = try fixture.outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: pending.receiverBindingID)
                try fixture.sleep.clearPendingTransition(id: pending.id)
            } catch { XCTFail("Failed to stage the interrupted acceptance: \(error)") }
            return true
        })
        XCTAssertNil(runtime.viewModel.acceptedFinalizationRecoveryMessage)
        runtime.viewModel.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        await runtime.viewModel.saveReceiverSettings()
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), before)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertNotNil(runtime.viewModel.acceptedFinalizationRecoveryMessage)
        XCTAssertEqual(runtime.viewModel.pendingOutboxCount, 0)
    }

    func testSleepHoldCreatedDuringReadDefersOnlySleepLane() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires the isolated app test host.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        var readCount = 0
        let runtime = try await makeIssue96CodecRuntime(
            fixture,
            store: fixture.sleep,
            readAnchoredSleepChanges: { _, _, receivedAt in
                readCount += 1
                if readCount == 1 {
                    let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
                    let checkpoint = FileOutboxCursorCheckpoint(
                        receiverIdentity: binding,
                        sourceKey: DirectSleepPreparationFixture.installationID,
                        cursorKind: SleepSyncBatchFactory.anchoredCursorKind,
                        cursorValue: fixture.nextAnchor
                    )
                    let item = try XCTUnwrap(fixture.outbox.enqueueSequence(
                        [Data("{}".utf8)],
                        receiverIdentity: binding,
                        cursorCheckpoint: checkpoint,
                        pendingGenerationRetirements: fixture.generations
                    ).first)
                    XCTAssertNotNil(try fixture.outbox.recordDirectUploadAccepted(
                        itemID: item.id,
                        receiverIdentity: binding
                    ))
                    try FileManager.default.removeItem(at: item.fileURL)
                }
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [],
                    deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor,
                    receivedAt: receivedAt
                )
            }
        )
        let model = runtime.viewModel
        XCTAssertNil(model.acceptedFinalizationRecoveryMessage)
        try fixture.background.markPendingObserverTypeCodes(["steps", "workouts"])
        var visitedTypes: [String] = []
        var sleepResult: AutomaticSyncTypeResult?
        let engine = AutomaticSyncEngine(
            pendingStore: fixture.background,
            processType: { typeCode, generations in
                visitedTypes.append(typeCode)
                if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode {
                    let result = await model.processAutomaticSyncType(typeCode, pendingGenerations: generations)
                    sleepResult = result
                    return result
                }
                return .noPayload
            }
        )

        try await engine.requestRun(reason: .manualSync)

        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(sleepResult?.query, .interrupted)
        XCTAssertEqual(sleepResult?.coverage, .unresolved)
        XCTAssertEqual(sleepResult?.upload, AutomaticSyncTypeResult.Upload.none)
        XCTAssertEqual(visitedTypes, ["sleep_analysis", "steps", "workouts"])
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(try fixture.outbox.acceptedFinalizationHold()?.reason, .proofMissing)
        XCTAssertNotNil(model.acceptedFinalizationRecoveryMessage)
        XCTAssertEqual(model.pendingOutboxCount, 0)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        #endif
    }

    func testUnreadableFinalizationEvidenceClearsPublishedSleepRecoveryMessageDuringSave() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires the isolated app test host.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let (item, pending) = try Self.stageSleepForConnectionTransition(
            settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
            previous: fixture.initialManifest, generations: fixture.generations
        )
        XCTAssertNotNil(try fixture.outbox.recordDirectUploadAccepted(
            itemID: item.id, receiverIdentity: pending.receiverBindingID
        ))
        try fixture.sleep.clearPendingTransition(id: pending.id)
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let model = runtime.viewModel
        XCTAssertNotNil(model.acceptedFinalizationRecoveryMessage)
        let connection = try fixture.settings.currentConnectionRecordV2()
        let journal = fixture.outbox.directoryURL.appendingPathComponent(".enqueue-transaction")
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)

        model.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        await model.saveReceiverSettings()

        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), connection)
        XCTAssertTrue(model.statusIsError)
        XCTAssertNil(model.acceptedFinalizationRecoveryMessage)
        #endif
    }

    func testRejectedSettingsSaveReservationDoesNotInterruptAcceptedSleepWriter() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let driver = Issue96CodecInvalidationDriver(target: .encodeManifest)
        defer { driver.releaseCodec() }
        let store = try FileSleepSyncManifestStore(
            fileURL: fixture.root.appendingPathComponent("sleep.json"),
            observeCodec: { driver.beforeCodec($0) }
        )
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: store, terminalDrain: { false }
        )
        let viewModel = runtime.viewModel
        let savedURL = fixture.settings.receiverURLString
        let (item, pending) = try Self.stageSleepForConnectionTransition(
            settings: fixture.settings, outbox: fixture.outbox, store: store,
            previous: fixture.initialManifest, generations: fixture.generations
        )
        let codecEntered = expectation(description: "the accepted response is encoding its manifest")
        driver.start(waitForAdmissionClose: true) {
            codecEntered.fulfill()
        }
        let gate = viewModel.terminalTransitionRequestGateForTesting
        try await gate.acquire()
        let writing = Task { @MainActor in
            await viewModel.syncRecentSleepSessions(executionMode: .foreground)
        }
        await fulfillment(of: [codecEntered], timeout: 5)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
        XCTAssertEqual(try store.loadPendingTransition(), pending)
        XCTAssertEqual(try store.loadManifest(), fixture.initialManifest)
        XCTAssertNil(try fixture.outbox.directSleepCleanupRecord(receiverBindingID: pending.receiverBindingID))

        let reserved = expectation(description: "Save reserves the request before awaiting the held gate")
        let subscription = viewModel.$terminalTransitionRequestIsActive.filter { $0 }.prefix(1).sink { _ in
            reserved.fulfill()
        }
        viewModel.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        let saving = Task { @MainActor in await viewModel.saveReceiverSettings() }
        await fulfillment(of: [reserved], timeout: 5)
        XCTAssertTrue(viewModel.terminalTransitionRequestIsActive)
        XCTAssertEqual(fixture.settings.receiverURLString, savedURL)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, pending.connectionGeneration)
        XCTAssertEqual(fixture.settings.receiverBindingID, pending.receiverBindingID)
        driver.invalidationApplied()
        _ = await writing.value

        XCTAssertTrue(viewModel.terminalTransitionRequestIsActive, "The writer must finish while Save is still awaiting the real gate.")
        XCTAssertTrue(driver.didInvalidateWhileHeld)
        XCTAssertEqual(try store.loadManifest(), pending.manifest)
        XCTAssertNil(try store.loadPendingTransition())
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path))
        XCTAssertNil(try fixture.outbox.directFinalizationRecordReady(receiverIdentity: pending.receiverBindingID))
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)

        await gate.release()
        await saving.value
        subscription.cancel()
        driver.releaseCodec()
        try await driver.join().get()
        XCTAssertTrue(viewModel.statusIsError, "The incomplete drain must refuse the changed settings.")
        XCTAssertEqual(fixture.settings.receiverURLString, savedURL)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, pending.connectionGeneration)
        XCTAssertEqual(fixture.settings.receiverBindingID, pending.receiverBindingID)
        XCTAssertEqual(fixture.recorder.payloads, [pending.payload], "The original writer must retire without a second POST.")
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        #endif
    }

    func testPendingPairingCancellationDoesNotWriteMarkersOverPayloadlessSleepCleanup() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { DirectSleepPreparationFixture.installationID }
        )
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep, pairingStateStore: state)
        let invitation = try state.stage(invitation: syntheticInvitation())
        let before = try fixture.settings.currentConnectionRecordV2()
        let (item, pending) = try Self.stageSleepForConnectionTransition(
            settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
            previous: fixture.initialManifest, generations: fixture.generations
        )
        let cleanup = try Self.recordPayloadlessSleepCleanup(item, pending: pending, outbox: fixture.outbox, store: fixture.sleep)

        await runtime.viewModel.cancelPendingPairing()

        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertTrue(runtime.viewModel.statusMessage.contains("code=transition_requires_empty_outbox"))
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), before)
        XCTAssertEqual(try state.loadPending(), invitation)
        XCTAssertFalse(try state.hasPendingCancellation())
        XCTAssertNil(fixture.settings.terminalCancellationExpectedGeneration)
        XCTAssertEqual(try fixture.sleep.loadPendingTransition(), pending)
        XCTAssertEqual(try fixture.outbox.directSleepCleanupRecord(receiverBindingID: pending.receiverBindingID), cleanup)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)

        await runtime.viewModel.retryPrivateStorage()
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), before)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(try fixture.sleep.loadManifest(), pending.manifest)
        XCTAssertNil(try fixture.outbox.directFinalizationRecordReady(receiverIdentity: pending.receiverBindingID))
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        #endif
    }

    static func stageSleepForConnectionTransition(
        settings: ReceiverSettingsStore, outbox: FileOutbox, store: FileSleepSyncManifestStore,
        previous: SleepSyncManifest, generations: [String: Int]
    ) throws -> (FileOutboxItem, SleepSyncPendingTransition) {
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let generation = settings.receiverSettingsGenerationToken
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: previous,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: "synthetic-transition-anchor", receivedAt: date
            ),
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let item = try XCTUnwrap(try outbox.enqueueSequence(
            [payload], receiverIdentity: binding, pendingGenerationRetirements: generations
        ).first)
        let pending = SleepSyncPendingTransition(
            payload: payload, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: item.id
        )
        try store.savePendingTransition(pending)
        return (item, pending)
    }

    static func recordPayloadlessSleepCleanup(
        _ item: FileOutboxItem, pending: SleepSyncPendingTransition, outbox: FileOutbox,
        store: FileSleepSyncManifestStore
    ) throws -> FileOutboxFinalizationRecord {
        try store.saveManifest(pending.manifest)
        let record = try outbox.recordDirectSleepAcceptance(DirectSleepCleanupIntent(
            itemID: item.id, journalID: pending.id, receiverBindingID: pending.receiverBindingID,
            receiverGeneration: pending.connectionGeneration
        ), onNewAcceptance: {})
        try FileManager.default.removeItem(at: item.fileURL)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        return record
    }

    private func runReceiverSettingsSaveWithPendingSleepCleanup(
        payloadStillPresent: Bool, legacyUnchecked: Bool = false
    ) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        try fixture.background.setEnabledDurably(false)
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let viewModel = runtime.viewModel
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let savedURL = fixture.settings.receiverURLString
        let savedToken = try fixture.settings.loadBearerToken()
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let item = try XCTUnwrap(try fixture.outbox.enqueueSequence(
            [payload], receiverIdentity: binding, pendingGenerationRetirements: fixture.generations
        ).first)
        let pending = SleepSyncPendingTransition(
            payload: payload, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: item.id
        )
        try fixture.sleep.savePendingTransition(pending)
        try fixture.sleep.saveManifest(pending.manifest)
        let intent: DirectSleepCleanupIntent?
        let record: FileOutboxFinalizationRecord
        if legacyUnchecked {
            intent = nil
            record = try XCTUnwrap(try fixture.outbox.recordDirectUploadAccepted(
                itemID: item.id, receiverIdentity: binding
            ))
        } else {
            let scoped = DirectSleepCleanupIntent(
                itemID: item.id, journalID: pending.id, receiverBindingID: binding, receiverGeneration: generation
            )
            intent = scoped
            record = try fixture.outbox.recordDirectSleepAcceptance(scoped, onNewAcceptance: {})
            if !payloadStillPresent {
                try FileManager.default.removeItem(at: item.fileURL)
            }
        }
        let outbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let sleep = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json")),
            pendingGenerationStore: fixture.background
        )
        func assertRetained(_ phase: String) throws {
            XCTAssertEqual(try sleep.loadPendingTransition(), pending, phase)
            XCTAssertEqual(try sleep.loadManifest(), pending.manifest, phase)
            XCTAssertEqual(try outbox.directFinalizationRecordReady(receiverIdentity: binding), record, phase)
            XCTAssertEqual(try outbox.directSleepCleanupIntent(for: record), intent, phase)
            XCTAssertTrue(try outbox.hasUncheckedDirectAcknowledgment(
                itemID: item.id, receiverBindingID: binding
            ), phase)
            XCTAssertEqual(try outbox.pendingItems().map(\.id), payloadStillPresent ? [item.id] : [], phase)
            if payloadStillPresent {
                XCTAssertEqual(try Data(contentsOf: item.fileURL), payload, phase)
            }
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations, phase)
        }

        let wrongBinding = try await finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: "synthetic-wrong-binding", receiverGeneration: generation,
            sleepStore: sleep, validate: {}
        )
        XCTAssertFalse(wrongBinding)
        try assertRetained("Wrong binding with correct generation")
        let wrongGeneration = try await finalizer.finalizeDirectAcknowledgments(
            receiverBindingID: binding, receiverGeneration: "g999999",
            sleepStore: sleep, validate: {}
        )
        XCTAssertFalse(wrongGeneration)
        try assertRetained("Wrong generation with correct binding")

        viewModel.receiverURLString = "http://127.0.0.1:8766/v1/batches"
        await viewModel.saveReceiverSettings()
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertTrue(viewModel.statusIsError, "A connection change cannot abandon accepted Sleep cleanup.")
        XCTAssertTrue(viewModel.statusMessage.contains("code=transition_requires_empty_outbox"))
        XCTAssertEqual(fixture.settings.receiverURLString, savedURL)
        XCTAssertEqual(try fixture.settings.loadBearerToken(), savedToken)
        XCTAssertEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), pending.manifest)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertNil(try outbox.directSleepCleanupIntent(for: record))
        XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        #endif
    }

    private enum ForegroundSleepRestartState: CaseIterable {
        case cleanupIntent, uncheckedACK, noACK, writerInterruption
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private func interruptForegroundSleepWriter(
        _ fixture: DirectSleepPreparationFixture,
        item: FileOutboxItem,
        pending: SleepSyncPendingTransition
    ) async throws {
        let fault = SleepPayloadUnlinkInterruption(payloadURL: item.fileURL)
        let directory = fixture.outbox.directoryURL
        let interruptedOutbox = try FileOutbox(directory: directory, fileManager: fault)
        var enqueueAttempts = 0
        let installObserver: @MainActor (HealthBridgeCompanionViewModel) -> Void = { model in
            model.observeSleepEnqueueAttemptForTesting = { enqueueAttempts += 1 }
        }
        let binding = pending.receiverBindingID
        var recordedAcceptance: LastAcceptedTransferObservation?
        do {
            let writer = try await makeIssue96CodecRuntime(
                fixture, store: fixture.sleep, outbox: interruptedOutbox, beforeBootstrap: installObserver
            )
            XCTAssertEqual(try interruptedOutbox.pendingItems().map(\.id), [item.id])
            XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
            XCTAssertEqual(try fixture.sleep.loadPendingTransition(), pending)
            XCTAssertEqual(fixture.recorder.invocationCount, 0)
            XCTAssertNil(writer.viewModel.lastAcceptedTransferObservation)

            _ = await writer.viewModel.syncRecentSleepSessions(executionMode: .foreground)
            writer.automaticSyncRuntime.stopAdmission()
            await writer.automaticSyncRuntime.cancelAndWait()
            await writer.viewModel.waitForBootstrapAndForegroundWork()
            recordedAcceptance = writer.viewModel.lastAcceptedTransferObservation
            XCTAssertEqual(recordedAcceptance?.bindingID, binding)
            XCTAssertEqual(recordedAcceptance?.evidenceKind, .directResponse)
        }

        XCTAssertEqual(fault.interruptions, 1, "Stop inside the ACK-driven payload unlink, after removal.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path))
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
        XCTAssertEqual(enqueueAttempts, 0)
        let checked = try interruptedOutbox.hasDirectAcknowledgmentWithSleepChecked(
            itemID: item.id, receiverIdentity: binding
        )
        let unchecked = try interruptedOutbox.hasUncheckedDirectAcknowledgment(
            itemID: item.id, receiverBindingID: binding
        )
        XCTAssertTrue(checked || unchecked, "The real writer persisted the ACK before unlinking the payload.")
        XCTAssertTrue(checked, "The ACK must record that the accepted Sleep journal was checked.")
        XCTAssertEqual(try fixture.sleep.loadManifest(), pending.manifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)

        let recoveredOutbox = try FileOutbox(directory: directory)
        let recoveredStore = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        let restarted = try await makeIssue96CodecRuntime(
            fixture, store: recoveredStore, outbox: recoveredOutbox, beforeBootstrap: installObserver
        )
        restarted.automaticSyncRuntime.stopAdmission()
        await restarted.automaticSyncRuntime.cancelAndWait()
        await restarted.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(restarted.viewModel.lastAcceptedTransferObservation, recordedAcceptance)
        XCTAssertEqual(try recoveredStore.loadManifest(), pending.manifest)
        XCTAssertNil(try recoveredStore.loadPendingTransition())
        XCTAssertTrue(try recoveredOutbox.pendingItems().isEmpty)
        XCTAssertNil(try recoveredOutbox.directFinalizationRecordReady(receiverIdentity: binding))
        XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertTrue(fixture.readAnchors.isEmpty)
        XCTAssertEqual(enqueueAttempts, 0)
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
    }
    #endif

    private func runForegroundSleepRestart(_ state: ForegroundSleepRestartState) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let generation = fixture.settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        if state == .cleanupIntent {
            // Give bootstrap a ready non-Sleep record so the foreground owner has to resume Sleep.
            let earlier = try XCTUnwrap(try fixture.outbox.enqueueSequence(
                [Data("{}".utf8)], receiverIdentity: binding,
                cursorCheckpoint: FileOutboxCursorCheckpoint(
                    receiverIdentity: binding, sourceKey: "synthetic.issue194",
                    cursorKind: "synthetic_issue194", cursorValue: "synthetic-checkpoint"
                )
            ).first)
            XCTAssertNotNil(try fixture.outbox.recordDirectUploadAccepted(itemID: earlier.id, receiverIdentity: binding))
        }
        let item: FileOutboxItem
        if state == .noACK {
            item = try fixture.outbox.enqueue(payload, receiverIdentity: binding)
            // Model an absent tracked file with no durable acceptance to consult.
            try FileManager.default.removeItem(at: item.fileURL)
        } else {
            item = try XCTUnwrap(try fixture.outbox.enqueueSequence(
                [payload], receiverIdentity: binding, pendingGenerationRetirements: fixture.generations
            ).first)
        }
        let pending = SleepSyncPendingTransition(
            payload: payload, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: item.id
        )
        try fixture.sleep.savePendingTransition(pending)
        if state == .writerInterruption {
            try await interruptForegroundSleepWriter(fixture, item: item, pending: pending)
            return
        }
        let acceptedRecord: FileOutboxFinalizationRecord?
        if state == .noACK {
            acceptedRecord = nil
        } else {
            let record = try XCTUnwrap(try fixture.outbox.recordDirectUploadAccepted(
                itemID: item.id, receiverIdentity: binding
            ))
            acceptedRecord = record
            if state == .cleanupIntent {
                try fixture.sleep.saveManifest(pending.manifest)
                try fixture.outbox.beginDirectSleepCleanup(DirectSleepCleanupIntent(
                    itemID: item.id, journalID: pending.id,
                    receiverBindingID: binding, receiverGeneration: generation
                ), for: record)
            }
        }

        let outbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let store = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        var enqueueAttempts = 0
        fixture.recorder.setResponseStatusCode(500)
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: store, outbox: outbox,
            beforeBootstrap: { model in model.observeSleepEnqueueAttemptForTesting = { enqueueAttempts += 1 } }
        )
        XCTAssertEqual(enqueueAttempts, 0)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertEqual(try store.loadPendingTransition(), pending)
        XCTAssertEqual(try store.loadManifest(), state == .cleanupIntent ? pending.manifest : fixture.initialManifest)
        XCTAssertNotEqual(fixture.initialManifest, pending.manifest)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try outbox.directFinalizationRecordReady(receiverIdentity: binding), acceptedRecord)
        XCTAssertEqual(try outbox.hasUncheckedDirectAcknowledgment(itemID: item.id, receiverBindingID: binding), state != .noACK)
        XCTAssertEqual(try outbox.hasDirectSleepCleanupIntent(
            itemID: item.id, receiverBindingID: binding, receiverGeneration: generation
        ), state == .cleanupIntent)

        _ = await runtime.viewModel.syncRecentSleepSessions(executionMode: .foreground)
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertTrue(fixture.readAnchors.isEmpty)
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        XCTAssertEqual(enqueueAttempts, state == .noACK ? 1 : 0)
        XCTAssertEqual(fixture.recorder.invocationCount, state == .noACK ? 1 : 0)
        switch state {
        case .cleanupIntent:
            XCTAssertFalse(runtime.viewModel.statusIsError)
            XCTAssertNil(try store.loadPendingTransition())
            XCTAssertEqual(try store.loadManifest(), pending.manifest)
            XCTAssertTrue(try outbox.pendingItems().isEmpty)
            XCTAssertNil(try outbox.directFinalizationRecordReady(receiverIdentity: binding))
            XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        case .uncheckedACK:
            XCTAssertTrue(runtime.viewModel.statusIsError)
            XCTAssertEqual(try store.loadPendingTransition(), pending)
            XCTAssertEqual(try store.loadManifest(), fixture.initialManifest)
            XCTAssertTrue(try outbox.pendingItems().isEmpty)
            XCTAssertEqual(try outbox.directFinalizationRecordReady(receiverIdentity: binding), acceptedRecord)
            XCTAssertFalse(try outbox.hasDirectSleepCleanupIntent(
                itemID: item.id, receiverBindingID: binding, receiverGeneration: generation
            ))
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        case .noACK:
            let replacement = try XCTUnwrap(try outbox.pendingItems().first)
            XCTAssertEqual(try outbox.pendingItems().map(\.id), [replacement.id])
            XCTAssertNotEqual(replacement.id, item.id)
            XCTAssertEqual(try store.loadPendingTransition(), pending.assigningOutboxItemID(replacement.id))
            XCTAssertEqual(try Data(contentsOf: replacement.fileURL), payload)
            XCTAssertEqual(fixture.recorder.payloads, [payload])
            XCTAssertEqual(try store.loadManifest(), fixture.initialManifest)
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        case .writerInterruption:
            XCTFail("The live writer case must run before seeding an ACK.")
        }
        #endif
    }

    func testPlainDirectItemKeepsScopedTransferWhenPayloadUnlinkThrows() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires isolated app host.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let bytes = try HealthBridgeBatchEncoder().encode(
            ConnectionTestBatchFactory.make(now: Date(timeIntervalSince1970: 1_700_000_000))
        )
        let item = try fixture.outbox.enqueue(bytes, receiverIdentity: binding)
        let fault = SleepPayloadUnlinkInterruption(payloadURL: item.fileURL)
        let directory = fixture.outbox.directoryURL
        var accepted: LastAcceptedTransferObservation?
        for first in [true, false] {
            let outbox = try FileOutbox(directory: directory, fileManager: first ? fault : .default)
            let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep, outbox: outbox)
            let model = runtime.viewModel
            if first { XCTAssertNil(model.lastAcceptedTransferObservation) }
            let retry = AutomaticSyncEngine(
                pendingStore: fixture.background, processType: { _, _ in .blocked },
                performOpportunity: { opportunity, processPendingTypes in
                    _ = await model.performAutomaticSyncOpportunity(
                        opportunity: opportunity, processPendingTypes: processPendingTypes
                    )
                }
            )
            try await retry.requestRun(reason: .manualSync)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await model.waitForBootstrapAndForegroundWork()
            let reopened = try FileOutbox(directory: directory)
            let ready = try reopened.directFinalizationRecordReady(receiverIdentity: binding)
            if first {
                accepted = model.lastAcceptedTransferObservation
                XCTAssertEqual(ready?.itemIDs, [item.id])
            } else {
                XCTAssertNil(ready, "Retry must retire the accepted record, not just remove its payload.")
                XCTAssertEqual(model.lastAcceptedTransferObservation, accepted)
            }
            XCTAssertEqual(model.lastAcceptedTransferObservation?.bindingID, binding)
            XCTAssertEqual(model.lastAcceptedTransferObservation?.evidenceKind, .directResponse)
            XCTAssertEqual(fixture.recorder.acceptedPayloads, [bytes])
        }
        XCTAssertEqual(fault.interruptions, 1)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        #endif
    }

    func testForegroundSleepRetryRetiresAcceptanceAcrossJournalUnlinkFaultsWithoutReposting() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        for afterUnlink in [false, true] {
            for tracksGeneration in [false, true] {
                try await runForegroundSleepJournalUnlinkFault(
                    afterUnlink: afterUnlink, tracksGeneration: tracksGeneration
                )
            }
        }
        #endif
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private func runForegroundSleepJournalUnlinkFault(
        afterUnlink: Bool, tracksGeneration: Bool
    ) async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let context = "afterUnlink=\(afterUnlink), tracksGeneration=\(tracksGeneration)"
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let expectedManifest = transition.manifest
        XCTAssertNotEqual(expectedManifest, fixture.initialManifest, context)
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let item = try fixture.outbox.enqueueIfAbsent(
            payload, receiverIdentity: binding,
            pendingGenerationRetirements: tracksGeneration ? fixture.generations : [:]
        ).item
        let sentinelPayload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make(now: date))
        let sentinel = try fixture.outbox.enqueue(sentinelPayload, receiverIdentity: binding)
        let pending = SleepSyncPendingTransition(
            payload: payload, manifest: expectedManifest, receiverBindingID: binding,
            connectionGeneration: generation, outboxItemID: item.id
        )
        try fixture.sleep.savePendingTransition(pending)

        let sleepURL = fixture.root.appendingPathComponent("sleep.json")
        let journalURL = sleepURL.appendingPathExtension("pending")
        let fault = SleepJournalUnlinkInterruption(journalURL: journalURL, afterUnlink: afterUnlink)
        var enqueueAttempts = 0
        let installObserver: @MainActor (HealthBridgeCompanionViewModel) -> Void = { model in
            model.observeSleepEnqueueAttemptForTesting = { enqueueAttempts += 1 }
        }
        do {
            let store = try FileSleepSyncManifestStore(fileURL: sleepURL, fileManager: fault)
            let writer = try await makeIssue96CodecRuntime(fixture, store: store, beforeBootstrap: installObserver)
            XCTAssertEqual(fixture.recorder.invocationCount, 0, context)
            XCTAssertEqual(try store.loadPendingTransition(), pending, context)
            _ = await writer.viewModel.syncRecentSleepSessions(executionMode: .foreground)
            writer.automaticSyncRuntime.stopAdmission()
            await writer.automaticSyncRuntime.cancelAndWait()
            await writer.viewModel.waitForBootstrapAndForegroundWork()
        }
        XCTAssertEqual(fault.interruptions, 1, context)
        XCTAssertEqual(FileManager.default.fileExists(atPath: journalURL.path), !afterUnlink, context)
        XCTAssertEqual(try fixture.sleep.loadPendingTransition(), afterUnlink ? nil : pending, context)
        XCTAssertEqual(try fixture.sleep.loadManifest(), expectedManifest, context)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations, context)
        XCTAssertTrue(try fixture.outbox.hasDirectSleepCleanupIntent(
            itemID: item.id, receiverBindingID: binding, receiverGeneration: generation
        ), context)
        XCTAssertEqual(fixture.recorder.invocationCount, 1, context)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [payload], context)
        XCTAssertEqual(enqueueAttempts, 0, context)

        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [item.id, sentinel.id], context)
        XCTAssertEqual(try Data(contentsOf: item.fileURL), payload, context)
        XCTAssertEqual(try fixture.outbox.uploadablePendingItems(for: binding).map(\.id), [], context)

        let recoveredOutbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let recoveredStore = try FileSleepSyncManifestStore(fileURL: sleepURL)
        XCTAssertEqual(try recoveredOutbox.pendingItems().map(\.id), [item.id, sentinel.id], context)
        XCTAssertEqual(try recoveredOutbox.uploadablePendingItems(for: binding).map(\.id), [], context)
        try await recoveredOutbox.prepareNutritionCompatibility()
        XCTAssertEqual(try recoveredOutbox.nutritionCompatibleItems(for: binding, support: .supported).map(\.id), [], context)
        let restarted = try await makeIssue96CodecRuntime(
            fixture, store: recoveredStore, outbox: recoveredOutbox, beforeBootstrap: installObserver
        )
        XCTAssertNil(try recoveredStore.loadPendingTransition(), context)
        XCTAssertEqual(try recoveredOutbox.pendingItems().map(\.id), [sentinel.id], context)
        XCTAssertEqual(try recoveredOutbox.uploadablePendingItems(for: binding).map(\.id), [sentinel.id], context)
        XCTAssertEqual(fixture.recorder.invocationCount, 1, context)
        // Run the real Direct queue drain without letting a fresh HealthKit read
        // produce a new cursor-only transition after recovery.
        let viewModel = restarted.viewModel
        let retry = AutomaticSyncEngine(
            pendingStore: fixture.background,
            processType: { _, _ in .blocked },
            performOpportunity: { opportunity, processPendingTypes in
                _ = await viewModel.performAutomaticSyncOpportunity(
                    opportunity: opportunity, processPendingTypes: processPendingTypes
                )
            }
        )
        try await retry.requestRun(reason: .manualSync)
        restarted.automaticSyncRuntime.stopAdmission()
        await restarted.automaticSyncRuntime.cancelAndWait()
        await restarted.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertFalse(restarted.viewModel.statusIsError, context)
        XCTAssertEqual(fixture.background.lastRun?.outcome, tracksGeneration ? .completed : .interrupted, context)
        XCTAssertEqual(try recoveredStore.loadManifest(), expectedManifest, context)
        XCTAssertNil(try recoveredStore.loadPendingTransition(), context)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path), context)
        XCTAssertTrue(try recoveredOutbox.pendingItems().isEmpty, context)
        XCTAssertNil(try recoveredOutbox.directFinalizationRecordReady(receiverIdentity: binding), context)
        XCTAssertFalse(try recoveredOutbox.hasDirectSleepCleanupIntent(
            itemID: item.id, receiverBindingID: binding, receiverGeneration: generation
        ), context)
        XCTAssertEqual(
            try fixture.background.loadPendingObserverTypeCodeGenerations(),
            tracksGeneration ? [:] : fixture.generations,
            context
        )
        XCTAssertEqual(fixture.recorder.invocationCount, 2, context)
        XCTAssertEqual(fixture.recorder.payloads, [payload, sentinelPayload], context)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [payload, sentinelPayload], context)
        XCTAssertEqual(enqueueAttempts, 0, context)
        XCTAssertTrue(fixture.readAnchors.isEmpty, context)
    }
    #endif

    func testAutomaticSleepColdOwnerCompletesAcceptedJournalBeforeNextRead() async throws {
        let fixture = try SleepStoreFaultFixture(point: .pendingClear, withReadableBaseline: true)
        defer { fixture.cleanUp() }
        let pending = fixture.pending
        // A reset-only, empty baseline deliberately ignores its stored anchor on the next read.
        // This fixture represents an accepted populated baseline where that would be a regression.
        XCTAssertFalse(pending.manifest.baselineResetPending == true)
        let expectedAnchor = try XCTUnwrap(pending.manifest.anchorCursorValue)
        let itemID = try XCTUnwrap(pending.outboxItemID)
        let binding = pending.receiverBindingID
        let sleepURL = fixture.root.appendingPathComponent("sleep.json")
        let debt = BackgroundSyncSettingsStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName)))
        XCTAssertNotEqual(fixture.reservation, pending.manifest)
        XCTAssertEqual(try fixture.store.loadManifest(), fixture.reservation)

        // Stop the real Direct writer after it commits the manifest and ACK, but before it clears the journal.
        do {
            let writer = try await makeSleepStoreFaultRuntime(fixture)
            fixture.store.faultEnabled = true
            await writer.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
            writer.automaticSyncRuntime.stopAdmission()
            await writer.automaticSyncRuntime.cancelAndWait()
            await writer.viewModel.waitForBootstrapAndForegroundWork()
        }
        XCTAssertGreaterThan(fixture.store.faultCount, 0)

        let reopenedOutbox = try FileOutbox(directory: fixture.outbox.directoryURL)
        let reopenedStore = try FileSleepSyncManifestStore(fileURL: sleepURL)
        let record = try XCTUnwrap(try reopenedOutbox.directSleepCleanupRecord(receiverBindingID: binding, itemID: itemID))
        XCTAssertEqual(try reopenedOutbox.directSleepCleanupIntent(for: record), DirectSleepCleanupIntent(
            itemID: itemID, journalID: pending.id, receiverBindingID: binding,
            receiverGeneration: pending.connectionGeneration
        ))
        XCTAssertTrue(try reopenedOutbox.hasUncheckedDirectAcknowledgment(itemID: itemID, receiverBindingID: binding))
        let item = try XCTUnwrap(try reopenedOutbox.pendingItem(id: itemID))
        XCTAssertEqual(try Data(contentsOf: item.fileURL), pending.payload)
        XCTAssertTrue(try reopenedOutbox.uploadablePendingItems(for: binding).isEmpty)
        XCTAssertNil(record.cursorCheckpoint)
        XCTAssertEqual(try reopenedStore.loadPendingTransition(), pending)
        XCTAssertEqual(try reopenedStore.loadManifest(), pending.manifest)
        XCTAssertEqual(try debt.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
        let cursorURL = fixture.root.appendingPathComponent("cursors.json")
        let priorCursors = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: cursorURL))

        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        var enqueueAttempts = 0
        let installObserver: @MainActor (HealthBridgeCompanionViewModel) -> Void = { model in
            model.observeSleepEnqueueAttemptForTesting = { enqueueAttempts += 1 }
        }
        #else
        let installObserver: @MainActor (HealthBridgeCompanionViewModel) -> Void = { _ in }
        #endif
        let stores = (outbox: reopenedOutbox, sleep: reopenedStore)
        do {
            let recovering = try await makeSleepStoreFaultRuntime(
                fixture, reopened: stores, beforeBootstrap: installObserver
            )
            XCTAssertFalse(recovering.viewModel.statusIsError)
            XCTAssertNil(try reopenedStore.loadPendingTransition())
            XCTAssertEqual(try reopenedStore.loadManifest(), pending.manifest)
            XCTAssertTrue(try reopenedOutbox.pendingItems().isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path))
            XCTAssertNil(try reopenedOutbox.directSleepCleanupRecord(receiverBindingID: binding, itemID: itemID))
            XCTAssertNil(try reopenedOutbox.directFinalizationRecordReady(receiverIdentity: binding))
            XCTAssertFalse(try reopenedOutbox.hasUncheckedDirectAcknowledgment(itemID: itemID, receiverBindingID: binding))
            XCTAssertEqual(
                try debt.loadPendingObserverTypeCodeGenerations(), fixture.generations,
                "Finishing an old accepted journal does not satisfy the next fresh-read obligation."
            )
            XCTAssertEqual(fixture.recorder.invocationCount, 1)
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            XCTAssertEqual(enqueueAttempts, 0)
            #endif
            recovering.automaticSyncRuntime.stopAdmission()
            await recovering.automaticSyncRuntime.cancelAndWait()
            await recovering.viewModel.waitForBootstrapAndForegroundWork()
        }

        var nextReadAnchors: [String?] = []
        let next = try await makeSleepStoreFaultRuntime(
            fixture, reopened: stores, beforeBootstrap: installObserver, readAttempted: { anchor in
                nextReadAnchors.append(anchor)
            }
        )
        await next.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        next.automaticSyncRuntime.stopAdmission()
        await next.automaticSyncRuntime.cancelAndWait()
        await next.viewModel.waitForBootstrapAndForegroundWork()

        XCTAssertEqual(nextReadAnchors, [expectedAnchor], "The first new read must use the recovered Sleep anchor.")
        XCTAssertNil(try reopenedStore.loadPendingTransition())
        XCTAssertEqual(try reopenedStore.loadManifest(), pending.manifest)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: cursorURL)), priorCursors)
        XCTAssertEqual(try debt.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertEqual(fixture.recorder.invocationCount, 1)
        XCTAssertEqual(fixture.recorder.acceptedPayloads, [pending.payload])
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        XCTAssertEqual(enqueueAttempts, 0)
        #endif
    }

    func testRejectedSleepRecoveryKeepsJournalAndResetErrorsPrivate() async throws {
        for point in [SleepStoreFaultFixture.Point.rejectionPendingSave, .rejectionReset].shuffled() {
            try await exerciseRejectedSleepRecoveryFailure(point)
        }
    }

    private func exerciseRejectedSleepRecoveryFailure(_ point: SleepStoreFaultFixture.Point) async throws {
        let fixture = try SleepStoreFaultFixture(point: point)
        defer { fixture.cleanUp() }
        let runtime = try await makeSleepStoreFaultRuntime(fixture)
        let rejected = fixture.pending.markingRejected(minimumResetEpoch: 2)
        try fixture.store.base.savePendingTransition(rejected)
        fixture.store.faultEnabled = true

        await runtime.viewModel.retryPrivateStorage()

        XCTAssertGreaterThan(fixture.store.faultCount, 0)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertFalse(runtime.viewModel.statusMessage.contains(SleepStoreFaultFixture.privateMarker))
        XCTAssertEqual(try fixture.store.base.loadPendingTransition(), rejected)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, point == .rejectionPendingSave ? 1 : 0)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)

        fixture.store.faultEnabled = false
        await runtime.viewModel.retryPrivateStorage()
        XCTAssertTrue(runtime.viewModel.canSyncSleep)
        XCTAssertNil(try fixture.store.loadPendingTransition())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(fixture.recorder.invocationCount, 0)
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        withExtendedLifetime(runtime) {}
    }

    private func exerciseSleepStoreFailure(_ point: SleepStoreFaultFixture.Point) async throws {
        let fixture = try SleepStoreFaultFixture(point: point)
        defer { fixture.cleanUp() }
        let runtime = try await makeSleepStoreFaultRuntime(fixture)
        let posts: (automaticFault: Int, foregroundFault: Int, recovery: Int)
        switch point {
        case .pendingSave: posts = (0, 0, 1)
        case .manifestSave: posts = (1, 2, 3) // HTTP 202 arrives before the app can persist its ACK.
        case .pendingClear: posts = (1, 1, 1) // The durable ACK and cleanup intent prevent another POST.
        case .rejectionPendingSave, .rejectionReset:
            XCTFail("Rejection faults are exercised separately.")
            return
        }
        let hasCleanupIntent = point == .pendingClear
        let faultedManifest = hasCleanupIntent ? fixture.pending.manifest : fixture.reservation
        let binding = fixture.pending.receiverBindingID

        func assertPosts(_ count: Int, phase: String) {
            XCTAssertEqual(fixture.recorder.invocationCount, count, phase)
            XCTAssertEqual(fixture.recorder.acceptedPayloads, Array(repeating: fixture.pending.payload, count: count), phase)
        }

        func assertFaultedStorage(_ itemID: String, phase: String) throws {
            XCTAssertEqual(try fixture.store.loadPendingTransition(), fixture.pending, phase)
            XCTAssertEqual(try fixture.store.loadManifest(), faultedManifest, phase)
            XCTAssertEqual(try fixture.outbox.hasUncheckedDirectAcknowledgment(
                itemID: itemID, receiverBindingID: binding
            ), hasCleanupIntent, phase)
            let record = try fixture.outbox.directFinalizationRecordReady(receiverIdentity: binding)
            let intent = try record.flatMap { try fixture.outbox.directSleepCleanupIntent(for: $0) }
            XCTAssertEqual(intent, hasCleanupIntent ? DirectSleepCleanupIntent(
                itemID: itemID, journalID: fixture.pending.id,
                receiverBindingID: binding, receiverGeneration: fixture.pending.connectionGeneration
            ) : nil, phase)
        }
        fixture.store.faultEnabled = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(recordedSleepFailure(runtime.viewModel), AutomaticSyncDiagnosticFailure(
            stage: .store, category: .operationFailed
        ))
        XCTAssertGreaterThan(fixture.store.faultCount, 0)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertTrue(runtime.viewModel.canSyncSleep)
        assertPosts(posts.automaticFault, phase: "automatic while faulted")
        XCTAssertFalse(runtime.viewModel.statusMessage.contains(SleepStoreFaultFixture.privateMarker))
        XCTAssertFalse(fixture.diagnostics.latestRecord?.latestLaneSummary.contains(SleepStoreFaultFixture.privateMarker) ?? true)
        let item = try XCTUnwrap(try fixture.outbox.pendingItems().first)
        XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.pending.payload)
        try assertFaultedStorage(item.id, phase: "automatic while faulted")
        let automaticFaultCount = fixture.store.faultCount
        _ = await runtime.viewModel.syncRecentSleepSessions()
        assertPosts(posts.foregroundFault, phase: "foreground retry while faulted")
        try assertFaultedStorage(item.id, phase: "foreground retry while faulted")
        XCTAssertGreaterThan(fixture.store.faultCount, automaticFaultCount)
        XCTAssertFalse(runtime.viewModel.statusMessage.contains(SleepStoreFaultFixture.privateMarker))
        fixture.store.faultEnabled = false
        fixture.recorder.setBeforeResponse { payload, _ in
            XCTAssertEqual(payload, fixture.pending.payload)
            XCTAssertEqual(try fixture.store.base.loadManifest(), faultedManifest)
            XCTAssertNotNil(try fixture.store.base.loadPendingTransition())
        }
        _ = await runtime.viewModel.syncRecentSleepSessions()
        XCTAssertNil(try fixture.store.loadPendingTransition())
        XCTAssertEqual(try fixture.store.loadManifest(), fixture.pending.manifest)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertNil(try fixture.outbox.directFinalizationRecordReady(receiverIdentity: binding))
        assertPosts(posts.recovery, phase: "foreground recovery")
        XCTAssertEqual(fixture.recorder.responseInspectionCount, posts.recovery - posts.foregroundFault)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        if point == .pendingSave {
            await runtime.automaticSyncRuntime.cancelAndWait()
            var freshReadAttempted = false
            let next = try await makeSleepStoreFaultRuntime(fixture, readAttempted: { _ in freshReadAttempted = true })
            await next.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
            await next.automaticSyncRuntime.cancelAndWait()
            XCTAssertTrue(freshReadAttempted, "Old-journal replay must retain the next fresh-read obligation.")
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
            assertPosts(posts.recovery, phase: "next fresh read")
        }
    }

    private func recordedSleepFailure(_ viewModel: HealthBridgeCompanionViewModel) -> AutomaticSyncDiagnosticFailure? {
        Mirror(reflecting: viewModel).children.first {
            $0.label == "backgroundAutomaticSyncFailure"
        }?.value as? AutomaticSyncDiagnosticFailure
    }

    private func makeSleepStoreFaultRuntime(
        _ fixture: SleepStoreFaultFixture,
        reopened: (outbox: FileOutbox, sleep: FileSleepSyncManifestStore)? = nil,
        beforeBootstrap: @MainActor (HealthBridgeCompanionViewModel) -> Void = { _ in },
        readAttempted: (@MainActor (String?) -> Void)? = nil
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        fixture.sessions.append(session)
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { "synthetic-issue64-installation" }
            ),
            outbox: reopened?.outbox ?? fixture.outbox, receiverClient: ReceiverClient(session: session),
            automaticSyncDiagnosticStore: fixture.diagnostics,
            sleepManifestStore: reopened.map { $0.sleep as any SleepSyncManifestStoring } ?? fixture.store,
            readAnchoredSleepChanges: { anchor, _, receivedAt in
                if let readAttempted {
                    readAttempted(anchor)
                } else {
                    XCTFail("Pending delivery failure must not reach a HealthKit query.")
                }
                throw CancellationError()
            },
            automaticSyncEligibleTypeCodesForTesting: ["sleep_analysis"],
            scheduleDirectBackgroundUploads: { .init() }
        )
        beforeBootstrap(viewModel)
        await viewModel.bootstrap()
        XCTAssertTrue(viewModel.canSyncSleep)
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Sleep store tests must use the injected reader.") },
            stopQuery: { _ in }, enableDelivery: { _, completion in completion(false, nil) },
            disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
    }

    private func runIssue96SuspensionFence(
        _ scenario: Issue96CodecCase,
        invalidation: Issue96CodecInvalidation,
        resumeAfterCancellation: Bool = false
    ) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture(
            nightCount: 3, childrenPerNight: 16,
            historyOrigin: Date(timeIntervalSince1970: 1_300_000_000),
            cursorless: scenario == .firstJournal || scenario == .trackedJournal
        )
        defer { fixture.cleanUp() }
        let driver = Issue96CodecInvalidationDriver(target: scenario.operation)
        defer { driver.releaseCodec() }
        let store = try FileSleepSyncManifestStore(
            fileURL: fixture.root.appendingPathComponent("sleep.json"),
            observeCodec: { driver.beforeCodec($0) }
        )
        var seeded: SleepSyncPendingTransition?
        if scenario == .pendingReplay || scenario == .completion {
            let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
                previousManifest: fixture.initialManifest,
                changes: HealthKitAnchoredSleepChanges(addedSamples: [], deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
                receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
                historyDepth: .allAvailable, historyStartDate: nil
            ))
            let pending = SleepSyncPendingTransition(
                payload: try HealthBridgeBatchEncoder().encode(transition.batch), manifest: transition.manifest,
                receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
                connectionGeneration: fixture.settings.receiverSettingsGenerationToken
            )
            try fixture.sleep.savePendingTransition(pending)
            seeded = pending
        }
        let state = Issue96SafetyState()
        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: store,
            admissionClosed: { driver.invalidationApplied() },
            terminalDrain: {
                do {
                    let committed = try fixture.sleep.loadManifest()
                    let pending = try fixture.sleep.loadPendingTransition()
                    let items = try fixture.outbox.pendingItems()
                    if scenario == .firstJournal {
                        state.resetBoundaryValid = committed == fixture.initialManifest && pending == nil && items.isEmpty
                    } else {
                        state.resetBoundaryValid = committed == fixture.initialManifest
                            && pending != nil && pending?.outboxItemID == nil && items.count == 1
                        if let pending, let item = items.first {
                            let payload = try Data(contentsOf: item.fileURL)
                            state.resetBoundaryValid = state.resetBoundaryValid
                                && payload == pending.payload
                        }
                    }
                } catch { state.resetBoundaryValid = false }
                return true
            }
        )
        let operation = Task { @MainActor in
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        }
        driver.start(waitForAdmissionClose: invalidation == .reset) {
            switch invalidation {
            case .cancel: operation.cancel()
            case .replace:
                try fixture.settings.save(receiverURLString: "http://127.0.0.1:8766/v1/batches",
                    bearerToken: "synthetic-codec-replacement", rotateBindingID: true)
            case .reset:
                state.reset = Task { @MainActor in await runtime.viewModel.clearPendingOutbox() }
            }
        }
        await operation.value
        driver.releaseCodec()
        let actionResult = await driver.join()
        await state.reset?.value
        let foreground = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await foreground?()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        try actionResult.get()
        XCTAssertTrue(driver.didInvalidateWhileHeld, "\(invalidation) must precede \(scenario) codec release.")
        XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
        let committed = try fixture.sleep.loadManifest()
        let pending = try fixture.sleep.loadPendingTransition()
        let items = try fixture.outbox.pendingItems()
        if invalidation == .reset {
            XCTAssertTrue(state.resetBoundaryValid, "No stale journal may appear before the real reset commit.")
            XCTAssertNil(committed)
            XCTAssertNil(pending)
            XCTAssertTrue(items.isEmpty)
        } else if scenario == .completion, invalidation == .cancel {
            let accepted = try XCTUnwrap(seeded)
            let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
            XCTAssertEqual(committed, accepted.manifest)
            XCTAssertNil(pending)
            XCTAssertTrue(try reopened.uploadablePendingItems(for: accepted.receiverBindingID).isEmpty)
            XCTAssertNil(try reopened.directFinalizationRecordReady(receiverIdentity: accepted.receiverBindingID))
            let retry = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep, outbox: reopened,
                requestProjectionReadAuthorization: { _ in throw CocoaError(.featureUnsupported) })
            await retry.viewModel.performManualSyncOpportunity { false }
            await retry.automaticSyncRuntime.cancelAndWait()
            await retry.viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertEqual(fixture.recorder.acceptedPayloads, [accepted.payload])
            XCTAssertEqual(fixture.recorder.payloads, [accepted.payload])
        } else {
            XCTAssertTrue(committed == fixture.initialManifest)
            switch scenario {
            case .firstJournal:
                XCTAssertNil(pending)
                XCTAssertTrue(items.isEmpty)
            case .trackedJournal:
                let retained = try XCTUnwrap(pending)
                XCTAssertNil(retained.outboxItemID)
                XCTAssertEqual(items.count, 1)
                XCTAssertTrue(try Data(contentsOf: XCTUnwrap(items.first).fileURL) == retained.payload)
            case .pendingReplay:
                XCTAssertTrue(pending == seeded)
                XCTAssertTrue(items.isEmpty)
            case .completion:
                let retained = try XCTUnwrap(pending)
                XCTAssertEqual(retained.id, seeded?.id)
                XCTAssertEqual(retained.payload, seeded?.payload)
                XCTAssertEqual(retained.manifest, seeded?.manifest)
                XCTAssertEqual(retained.connectionGeneration, seeded?.connectionGeneration)
                XCTAssertEqual(retained.receiverBindingID, seeded?.receiverBindingID)
                XCTAssertEqual(items.count, 1)
                let item = try XCTUnwrap(items.first)
                XCTAssertEqual(item.id, retained.outboxItemID)
                XCTAssertEqual(item.receiverIdentity, retained.receiverBindingID)
                XCTAssertEqual(try Data(contentsOf: item.fileURL), retained.payload)
            case .coldManifest: XCTFail("Cold construction is covered by the unchanged responsiveness regression.")
            }
        }
        if scenario == .completion {
            XCTAssertTrue(fixture.recorder.acceptedPayloads == seeded.map { [$0.payload] })
        } else {
            XCTAssertTrue(fixture.recorder.payloads.isEmpty)
        }
        if resumeAfterCancellation {
            let resumed = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
            await resumed.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
            await resumed.automaticSyncRuntime.cancelAndWait()
            await resumed.viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertNil(try fixture.sleep.loadPendingTransition())
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            XCTAssertEqual(try fixture.sleep.loadManifest()?.anchorCursorValue, fixture.nextAnchor)
            XCTAssertEqual(fixture.recorder.acceptedPayloads.count, 1)
            XCTAssertEqual(
                fixture.readAnchors.count, scenario == .firstJournal ? 2 : 1,
                "A retained journal replays; only a cancelled first write needs a fresh read."
            )
            XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        }
        #endif
    }

    private func runIssue96PendingPayloadRead(invalidateFIFO: Bool) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let barrier = DirectSleepPreparationBarrier()
        defer { barrier.releasePreparation() }
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: fixture.initialManifest,
            changes: HealthKitAnchoredSleepChanges(addedSamples: [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
            receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
            historyDepth: .allAvailable, historyStartDate: nil
        ))
        let pending = SleepSyncPendingTransition(
            payload: try HealthBridgeBatchEncoder().encode(transition.batch),
            manifest: transition.manifest,
            receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
            connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        )
        try fixture.sleep.savePendingTransition(pending)
        let item = try fixture.outbox.enqueue(
            pending.payload, receiverIdentity: pending.receiverBindingID
        )
        barrier.startDriver {
            if invalidateFIFO {
                _ = try fixture.outbox.enqueue(
                    Data("{\"schema_id\":\"synthetic.concurrent-upload\"}".utf8),
                    receiverIdentity: pending.receiverBindingID
                )
            }
        }

        let runtime = try await makeIssue96CodecRuntime(
            fixture, store: fixture.sleep,
            beforeBootstrap: { model in
                model.observeSleepOutboxPayloadReadForTesting = { barrier.blockPreparation() }
            }
        )
        try await barrier.joinDriver()
        runtime.automaticSyncRuntime.stopAdmission()
        await runtime.automaticSyncRuntime.cancelAndWait()

        XCTAssertTrue(barrier.observation().entered)
        XCTAssertTrue(barrier.observation().actionBeforeRelease)
        let retained = try XCTUnwrap(fixture.sleep.loadPendingTransition())
        XCTAssertEqual(retained.id, pending.id)
        XCTAssertEqual(retained.outboxItemID, invalidateFIFO ? nil : item.id)
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, invalidateFIFO ? 2 : 1)
        #endif
    }

    private func runIssue96CodecCase(
        _ scenario: Issue96CodecCase,
        blocking: Bool,
        receiverStatus: Int = 202
    ) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let cursorless = scenario == .firstJournal || scenario == .trackedJournal
        let nightCount = blocking ? 3_650 : 3
        // Keep full cursorless writes below the Direct budget.
        let childrenPerNight = blocking && cursorless ? 8 : 16
        let fixture = try DirectSleepPreparationFixture(
            nightCount: nightCount, childrenPerNight: childrenPerNight,
            historyOrigin: Date(timeIntervalSince1970: 1_300_000_000),
            cursorless: cursorless
        )
        defer { fixture.cleanUp() }
        let barrier = Issue96CodecBarrier(target: scenario.operation, blocking: blocking)
        defer { barrier.releaseCodec() }
        let audit = Issue96CodecAudit(
            root: fixture.root, committed: fixture.initialManifest, recorder: fixture.recorder)
        let store = try FileSleepSyncManifestStore(
            fileURL: fixture.root.appendingPathComponent("sleep.json"),
            observeCodec: { operation in
                audit.observe(operation)
                barrier.beforeCodec(operation)
            }
        )
        fixture.recorder.setResponseStatusCode(receiverStatus)
        fixture.recorder.setBeforeResponse { payload, _ in try audit.beforeACK(payload) }
        var seed: SleepSyncPendingTransition?
        if scenario == .pendingReplay || scenario == .completion {
            let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
                previousManifest: fixture.initialManifest,
                changes: HealthKitAnchoredSleepChanges(addedSamples: [], deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor, receivedAt: Date()),
                receiverSettingsGeneration: fixture.settings.receiverSettingsGenerationToken,
                historyDepth: .allAvailable, historyStartDate: nil
            ))
            let pending = SleepSyncPendingTransition(
                payload: try HealthBridgeBatchEncoder().encode(transition.batch),
                manifest: transition.manifest,
                receiverBindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
                connectionGeneration: fixture.settings.receiverSettingsGenerationToken
            )
            try fixture.sleep.savePendingTransition(pending)
            seed = pending
        }
        var runtime: HealthBridgeCompanionApplicationRuntime?
        do {
            if scenario == .coldManifest { barrier.arm() }
            let created = try await makeIssue96CodecRuntime(fixture, store: store)
            runtime = created
            if scenario != .coldManifest { barrier.arm() }
            await created.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        } catch {
            await finishIssue96CodecCase(runtime, barrier: barrier)
            throw error
        }
        await finishIssue96CodecCase(runtime, barrier: barrier)
        let observation = barrier.observation()
        XCTAssertTrue(observation.entered, "The real \(scenario) Sleep JSON codec must be reached.")
        XCTAssertFalse(observation.watchdogExpired, "The \(scenario) codec watchdog must not be needed.")
        if blocking {
            XCTAssertTrue(observation.driverObservedHeartbeatWhileHeld,
                "MainActor heartbeat must be observed by the independent driver BEFORE \(scenario) codec release.")
        }
        let active = try XCTUnwrap(runtime)
        XCTAssertFalse(active.viewModel.automaticSyncOwnerIsActive)
        XCTAssertNil(active.automaticSyncRuntime.foregroundCatchUpCompletion())
        let auditResult = audit.observation()
        let pending = try XCTUnwrap(
            receiverStatus == 202 ? auditResult.pendingBeforeACK : fixture.sleep.loadPendingTransition())
        if receiverStatus == 202 {
            XCTAssertEqual(try fixture.sleep.loadManifest(), pending.manifest)
            XCTAssertNil(try fixture.sleep.loadPendingTransition())
        } else {
            XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
            XCTAssertEqual(try fixture.sleep.loadPendingTransition(), pending)
        }
        XCTAssertTrue(pending.connectionGeneration == fixture.settings.receiverSettingsGenerationToken)
        XCTAssertTrue(pending.receiverBindingID == fixture.settings.receiverBindingID)
        XCTAssertNotNil(pending.outboxItemID)
        XCTAssertTrue(pending.manifest.anchorCursorValue == fixture.nextAnchor)
        XCTAssertTrue(pending.manifest.activeChildSamples == fixture.children)
        XCTAssertEqual(pending.manifest.activeChildSamples.count, nightCount * childrenPerNight)
        XCTAssertEqual(pending.manifest.publishedSessions.count, nightCount)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: pending.payload)
        XCTAssertTrue(batch.deletedRecords.isEmpty)
        if cursorless {
            XCTAssertNil(fixture.initialManifest.anchorCursorValue)
            XCTAssertTrue(fixture.readAnchors == [nil])
            XCTAssertEqual(batch.sleepSessions.count, nightCount)
        } else {
            XCTAssertTrue(batch.sleepSessions.isEmpty)
            XCTAssertTrue(pending.manifest.publishedSessions == fixture.initialManifest.publishedSessions)
            XCTAssertTrue(pending.manifest.nextRevisionSequence == fixture.initialManifest.nextRevisionSequence)
            switch scenario {
            case .coldManifest: XCTAssertTrue(fixture.readAnchors == [fixture.previousAnchor])
            case .pendingReplay:
                XCTAssertTrue(fixture.readAnchors.isEmpty)
                XCTAssertTrue(pending.id == seed?.id)
            case .completion:
                XCTAssertTrue(fixture.readAnchors.isEmpty)
                XCTAssertEqual(pending.id, seed?.id)
            case .firstJournal, .trackedJournal: break
            }
        }
        XCTAssertEqual(auditResult.failures, 0, "Durable journal/FIFO/ACK ordering audit must hold.")
        XCTAssertGreaterThan(auditResult.trackedWrites, 0)
        if cursorless || scenario == .coldManifest {
            XCTAssertEqual(auditResult.untrackedWrites, 1)
            XCTAssertEqual(auditResult.trackedWrites, 1)
        }
        let items = try fixture.outbox.pendingItems()
        if receiverStatus == 202 {
            XCTAssertTrue(items.isEmpty)
            let expectedPayloads = [pending.payload]
            XCTAssertTrue(fixture.recorder.acceptedPayloads == expectedPayloads)
            XCTAssertEqual(auditResult.preACKChecks, expectedPayloads.count)
        } else {
            XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
            XCTAssertEqual(items.count, 1)
            let item = try XCTUnwrap(items.first)
            XCTAssertTrue(item.id == pending.outboxItemID)
            XCTAssertTrue(item.receiverIdentity == pending.receiverBindingID)
            XCTAssertTrue(try Data(contentsOf: item.fileURL) == pending.payload)
            XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations() == fixture.generations)
        }
        #endif
    }

    private func finishIssue96CodecCase(
        _ runtime: HealthBridgeCompanionApplicationRuntime?,
        barrier: Issue96CodecBarrier
    ) async {
        barrier.releaseCodec()
        await barrier.join()
        if let runtime {
            let foreground = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await foreground?()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
        }
    }

    private func makeIssue96CodecRuntime(
        _ fixture: DirectSleepPreparationFixture,
        store: FileSleepSyncManifestStore,
        pairingStateStore: ReceiverPairingStateStore? = nil,
        outbox: FileOutbox? = nil,
        admissionClosed: @escaping @MainActor () -> Void = {},
        terminalDrain: @escaping @MainActor () async -> Bool = { true },
        readAnchoredSleepChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredSleepChanges)? = nil,
        readAnchoredQuantityChanges: (@MainActor (String, String?, Date?, Date) async throws -> HealthKitAnchoredQuantityChanges)? = nil,
        requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)? = nil,
        beforeBootstrap: @MainActor (HealthBridgeCompanionViewModel) -> Void = { _ in }
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let sleepReader = readAnchoredSleepChanges ?? { anchor, start, receivedAt in
            fixture.readAnchors.append(anchor)
            XCTAssertNil(start)
            return HealthKitAnchoredSleepChanges(
                addedSamples: anchor == nil ? fixture.children : [], deletedSamples: [],
                anchorCursorValue: fixture.nextAnchor, receivedAt: receivedAt
            )
        }
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: pairingStateStore ?? ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: outbox ?? fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json")),
            sleepManifestStore: store,
            readAnchoredSleepChanges: sleepReader,
            automaticSyncEligibleTypeCodesForTesting: readAnchoredQuantityChanges == nil ? ["sleep_analysis"] : ["sleep_analysis", "weight"],
            scheduleDirectBackgroundUploads: {
                fixture.directScheduleCount += 1
                return .init()
            },
            terminalBackgroundPayloadDrain: terminalDrain, platformBackgroundPayloadDrain: { true },
            readAnchoredQuantityChanges: readAnchoredQuantityChanges,
            requestProjectionReadAuthorization: requestProjectionReadAuthorization
        )
        beforeBootstrap(viewModel)
        await viewModel.bootstrap()
        await viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(viewModel.canSyncSleep, "Synthetic Direct bootstrap must be ready.")
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Unexpected real HealthKit query.") }, stopQuery: { _ in },
            enableDelivery: { _, completion in completion(false, nil) }, disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { open in if !open { admissionClosed() } }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
    }

    private func makeIssue96Runtime(
        _ fixture: DirectSleepPreparationFixture,
        barrier: DirectSleepPreparationBarrier
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        PayloadFenceURLProtocol.networkRecorder = fixture.recorder
        let viewModel = try makeViewModel(
            root: fixture.root, defaults: fixture.defaults, settingsStore: fixture.settings,
            pairingStateStore: ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore(),
                installationIDGenerator: { DirectSleepPreparationFixture.installationID }
            ),
            outbox: fixture.outbox, receiverClient: ReceiverClient(session: fixture.session),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: fixture.root.appendingPathComponent("diagnostics.json")),
            sleepManifestStore: fixture.sleep,
            sleepSyncPreparer: AnchoredSleepSyncPreparer(beforePreparation: { barrier.blockPreparation() }),
            readAnchoredSleepChanges: { anchor, start, receivedAt in
                fixture.readAnchors.append(anchor)
                XCTAssertEqual(anchor, fixture.previousAnchor)
                XCTAssertNil(start)
                return HealthKitAnchoredSleepChanges(
                    addedSamples: [], deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor, receivedAt: receivedAt
                )
            },
            automaticSyncEligibleTypeCodesForTesting: ["sleep_analysis"],
            scheduleDirectBackgroundUploads: { .init() },
            terminalBackgroundPayloadDrain: { true },
            platformBackgroundPayloadDrain: { true }
        )
        await viewModel.bootstrap()
        XCTAssertTrue(viewModel.canSyncSleep, viewModel.statusMessage)
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Issue96 tests must use only the injected synthetic sleep reader.") },
            stopQuery: { _ in }, enableDelivery: { _, completion in completion(false, nil) },
            disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator
        )
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
        #endif
    }

    private func assertIssue96PreparationWasAbandoned(
        _ fixture: DirectSleepPreparationFixture,
        runtime: HealthBridgeCompanionApplicationRuntime
    ) throws {
        XCTAssertEqual(fixture.readAnchors, [fixture.previousAnchor])
        XCTAssertEqual(try fixture.sleep.loadManifest(), fixture.initialManifest)
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), fixture.generations)
        XCTAssertTrue(fixture.recorder.payloads.isEmpty, "Abandoned preparation must not reach the transport.")
        XCTAssertFalse(runtime.viewModel.activityLogMessages.contains { $0.contains("Uploading ") },
            "Abandoned preparation must not publish an upload-start status.")
    }

    private func makeViewModel(
        root: URL,
        defaults: UserDefaults,
        settingsStore: ReceiverSettingsStore,
        pairingStateStore: ReceiverPairingStateStore,
        outbox: FileOutbox,
        receiverClient: ReceiverClient = ReceiverClient(),
        automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore(),
        sleepManifestStore: (any SleepSyncManifestStoring)? = nil,
        sleepSyncPreparer: AnchoredSleepSyncPreparer = AnchoredSleepSyncPreparer(),
        readAnchoredSleepChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredSleepChanges)? = nil,
        readAnchoredStepChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredStepChanges)? = nil,
        automaticSyncEligibleTypeCodesForTesting: [String]? = nil,
        readDailyActivityAggregates: (@MainActor (
            [String], Date, Date, Calendar
        ) async throws -> [HealthKitDailyActivityAggregate])? = nil,
        scheduleDirectBackgroundUploads: (@MainActor () async throws -> DirectUploadPublication)? = nil,
        cancelInheritedLegacyUploads: @escaping @MainActor () async -> BackgroundUploadCancellationResult = {
            BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true)
        },
        terminalBackgroundPayloadDrain: (@MainActor () async -> Bool)? = nil,
        terminalRecoveryDrainTimeoutNanoseconds: UInt64 = 5_000_000_000,
        platformBackgroundPayloadDrain: (@MainActor () async -> Bool)? = nil,
        readAnchoredQuantityChanges: (@MainActor (String, String?, Date?, Date) async throws -> HealthKitAnchoredQuantityChanges)? = nil,
        requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)? = nil
    ) throws -> HealthBridgeCompanionViewModel {
        let vm = HealthBridgeCompanionViewModel(
            receiverClient: receiverClient,
            settingsStore: settingsStore,
            pairingStateStore: pairingStateStore,
            backgroundSyncStore: BackgroundSyncSettingsStore(userDefaults: defaults),
            automaticSyncDiagnosticStore: automaticSyncDiagnosticStore,
            healthPermissionRequestStore: CompanionHealthPermissionRequestStore(
                userDefaults: defaults
            ),
            healthHistoryDepthStore: HealthHistoryDepthSelectionStore(userDefaults: defaults),
            historicalBackfillStateStore: HealthHistoricalBackfillStateStore(
                userDefaults: defaults
            ),
            quantityObservationStore: QuantityObservationStore(userDefaults: defaults),
            coreLaneUploadProofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            acceptedTransferStore: makeResetTestTransferStore(root: root, defaults: defaults),
            outbox: outbox,
            outboxDirectoryURL: outbox.directoryURL,
            cursorStore: try FileSyncCursorStore(
                fileURL: root.appendingPathComponent("cursors.json")
            ),
            cursorStoreFileURL: root.appendingPathComponent("cursors.json"),
            sleepManifestStore: try sleepManifestStore ?? FileSleepSyncManifestStore(
                fileURL: root.appendingPathComponent("sleep.json")
            ),
            sleepManifestFileURL: root.appendingPathComponent("sleep.json"),
            sleepResetEpochStore: SleepResetEpochStore(
                tokenStore: MemoryReceiverTokenStore(),
                epochFloorProvider: { 1 }
            ),
            sleepSyncPreparer: sleepSyncPreparer,
            mailboxKeyStore: MailboxKeyStore(
                service: "synthetic.reset-regression",
                keychain: MemoryMailboxKeychain()
            ),
            readAnchoredSleepChanges: readAnchoredSleepChanges,
            readAnchoredStepChanges: readAnchoredStepChanges,
            automaticSyncEligibleTypeCodesForTesting: automaticSyncEligibleTypeCodesForTesting,
            readDailyActivityAggregates: readDailyActivityAggregates,
            scheduleDirectBackgroundUploads: scheduleDirectBackgroundUploads,
            cancelInheritedLegacyUploads: cancelInheritedLegacyUploads,
            terminalBackgroundPayloadDrain: terminalBackgroundPayloadDrain,
            terminalRecoveryDrainTimeoutNanoseconds: terminalRecoveryDrainTimeoutNanoseconds,
            platformBackgroundPayloadDrain: platformBackgroundPayloadDrain,
            readAnchoredQuantityChanges: readAnchoredQuantityChanges,
            requestProjectionReadAuthorization: requestProjectionReadAuthorization
        )
        return vm
    }
}

// Historical settings-generation evidence. The current app is only the reader.
extension HealthBridgeCompanionResetAdmissionTests {
    func testReopenedHistoricalSleepMismatchDeniesWithoutMutation() async throws {
        for payloadPresent in [false, true].shuffled() {
            try await assertHistoricalSleepMismatchDenial(payloadPresent: payloadPresent)
        }
    }

    private func assertHistoricalSleepMismatchDenial(payloadPresent: Bool) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Requires HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST for synthetic app testing.")
        #else
        let seed = try DirectSleepPreparationFixture()
        defer { seed.cleanUp() }
        let seedSettingsSuite = "\(seed.suiteName).historicalSettings"
        let seedSettingsDefaults = try XCTUnwrap(UserDefaults(suiteName: seedSettingsSuite))
        defer { seedSettingsDefaults.removePersistentDomain(forName: seedSettingsSuite) }
        let tokens = MemoryReceiverTokenStore()
        let seedSettings = ReceiverSettingsStore(
            userDefaults: seedSettingsDefaults, tokenStore: tokens,
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true }
        )
        try seedSettings.save(
            receiverURLString: seed.settings.receiverURLString,
            bearerToken: try seed.settings.loadBearerToken()
        )
        let g1Token = try tokens.loadToken()
        let g1 = seedSettings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(seedSettings.receiverBindingID)
        XCTAssertEqual(g1, "g1")

        let date = Date(timeIntervalSince1970: 1_700_259_200)
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: seed.initialManifest,
            changes: HealthKitAnchoredSleepChanges(
                addedSamples: [], deletedSamples: [], anchorCursorValue: seed.nextAnchor, receivedAt: date
            ),
            receiverSettingsGeneration: g1, historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
        ))
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: DirectSleepPreparationFixture.installationID,
            cursorKind: SleepSyncBatchFactory.anchoredCursorKind, cursorValue: seed.nextAnchor
        )
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let item = try XCTUnwrap(try seed.outbox.enqueueSequence(
            [payload], receiverIdentity: binding, cursorCheckpoint: checkpoint,
            pendingGenerationRetirements: seed.generations
        ).first)
        let journal = SleepSyncPendingTransition(
            payload: payload, manifest: transition.manifest, receiverBindingID: binding,
            connectionGeneration: g1, outboxItemID: item.id
        )
        let intent = DirectSleepCleanupIntent(
            itemID: item.id, journalID: journal.id, receiverBindingID: binding, receiverGeneration: g1
        )
        try seed.sleep.savePendingTransition(journal)
        try seed.sleep.saveManifest(journal.manifest)
        let record = try seed.outbox.recordDirectSleepAcceptance(intent, onNewAcceptance: {})
        try FileSyncCursorStore(fileURL: seed.root.appendingPathComponent("cursors.json")).saveCursorValue(
            seed.previousAnchor, receiverBindingID: binding,
            sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind
        )

        var failedSaveProjection: HistoricalSleepProjection?
        for history in HistoricalSleepHistory.allCases {
            let label = "\(history), payloadPresent=\(payloadPresent)"
            let root = seed.root.appendingPathComponent(history.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for name in ["outbox", "sleep.json", "sleep.json.pending", "cursors.json"] {
                try FileManager.default.copyItem(
                    at: seed.root.appendingPathComponent(name), to: root.appendingPathComponent(name)
                )
            }
            let suite = "\(seed.suiteName).\(history.rawValue)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let background = BackgroundSyncSettingsStore(userDefaults: defaults)
            try background.setEnabledDurably(false)
            try background.markPendingObserverTypeCodes(["sleep_analysis"])
            let primary = MemoryReceiverTokenStore()
            try primary.saveToken(g1Token)
            let backup = MemoryReceiverTokenStore()
            let writer = ReceiverSettingsStore(
                userDefaults: defaults, tokenStore: primary, preCutoverBackupStore: backup, synchronize: { true }
            )
            let outboxURL = root.appendingPathComponent("outbox")
            let writerOutbox = try FileOutbox(directory: outboxURL)
            switch history {
            case .parentShapedFailedSave:
                // Model the parent's invalidate-before-empty-check ordering using the real barrier.
                // Do not call the current app's Save and attribute the old fault to it.
                do {
                    try await ReceiverConnectionTerminalBarrier().perform(
                        closeAdmission: {},
                        invalidateGeneration: { try writer.invalidateReceiverSettingsGeneration() },
                        cancelAndAwaitPairing: {}, cancelAndAwaitForegroundPayloads: {},
                        drainBackgroundPayloads: { true },
                        commit: { generation in
                            guard ReceiverConnectionTransitionPolicy.canBegin(
                                outboxIdentityAdmissionReady: true,
                                pendingItemCount: try writerOutbox.pendingItems().count,
                                clearIntentIsActive: writerOutbox.destructiveRecoveryIsRequested
                            ) else {
                                throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
                            }
                            try writer.save(
                                receiverURLString: "http://127.0.0.1:8766/v1/batches",
                                bearerToken: try seed.settings.loadBearerToken(),
                                expectedGeneration: generation
                            )
                        }
                    )
                    XCTFail("The parent-shaped Save must encounter a nonempty FIFO.")
                } catch ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox {}
            case .deliberateInvalidation:
                XCTAssertEqual(try writer.invalidateReceiverSettingsGeneration(), "g2")
            }

            let payloadURL = outboxURL.appendingPathComponent(item.fileURL.lastPathComponent)
            // Model loss of the payload *after* the fence, not a failed empty-FIFO Save.
            if !payloadPresent { try FileManager.default.removeItem(at: payloadURL) }
            let settings = ReceiverSettingsStore(
                userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                tokenStore: primary, preCutoverBackupStore: backup, synchronize: { true }
            )
            let outbox = try FileOutbox(directory: outboxURL)
            let sleep = try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json"))
            XCTAssertEqual(settings.receiverSettingsGenerationToken, "g2", label)
            XCTAssertEqual(settings.receiverBindingID, binding, label)
            XCTAssertEqual(settings.receiverURLString, seed.settings.receiverURLString, label)
            XCTAssertEqual(try settings.loadBearerToken(), try seed.settings.loadBearerToken(), label)
            XCTAssertEqual(try sleep.loadPendingTransition(), journal, label)
            XCTAssertEqual(try sleep.loadManifest(), journal.manifest, label)
            XCTAssertEqual(try outbox.pendingItems().map(\.id), payloadPresent ? [item.id] : [], label)
            XCTAssertEqual(try outbox.directSleepCleanupRecord(receiverBindingID: binding), record, label)
            XCTAssertEqual(try outbox.directSleepCleanupIntent(for: record), intent, label)
            XCTAssertTrue(try outbox.hasUncheckedDirectAcknowledgment(itemID: item.id, receiverBindingID: binding), label)
            XCTAssertEqual(try background.loadPendingObserverTypeCodeGenerations(), seed.generations, label)

            func projection() throws -> HistoricalSleepProjection {
                let paths = ["sleep.json", "sleep.json.pending", "cursors.json",
                             "outbox/.enqueue-transaction", "outbox/.fifo-sequence", "outbox/\(payloadURL.lastPathComponent)"]
                var files: [String: Data] = [:]
                for path in paths {
                    let url = root.appendingPathComponent(path)
                    if FileManager.default.fileExists(atPath: url.path) { files[path] = try Data(contentsOf: url) }
                }
                return try HistoricalSleepProjection(
                    settings: settings.currentConnectionRecordV2(), primary: primary.loadToken(),
                    backup: backup.loadToken(), observers: background.loadPendingObserverTypeCodeGenerations(),
                    files: files
                )
            }
            let before = try projection()
            switch history {
            case .parentShapedFailedSave:
                failedSaveProjection = before
            case .deliberateInvalidation:
                XCTAssertEqual(before, try XCTUnwrap(failedSaveProjection), "Reopened projections must be identical.")
            }

            let recorder = PayloadFenceNetworkRecorder()
            PayloadFenceURLProtocol.networkRecorder = recorder
            var authorizationRequests: [[String]] = []
            var healthReads = 0
            let viewModel = try makeViewModel(
                root: root, defaults: defaults, settingsStore: settings,
                pairingStateStore: ReceiverPairingStateStore(
                    pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                    cancellationStore: MemoryReceiverTokenStore(),
                    installationIDGenerator: { DirectSleepPreparationFixture.installationID }
                ),
                outbox: outbox, receiverClient: ReceiverClient(session: seed.session),
                automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: root.appendingPathComponent("diagnostics.json")),
                sleepManifestStore: sleep,
                readAnchoredSleepChanges: { _, _, _ in
                    healthReads += 1
                    throw HistoricalSleepProbeStop.unexpectedHealthWork
                },
                terminalBackgroundPayloadDrain: { true }, platformBackgroundPayloadDrain: { true },
                requestProjectionReadAuthorization: { types in
                    authorizationRequests.append(types)
                    // Stop after the stale-journal decision, before a new baseline can hide it.
                    throw HistoricalSleepProbeStop.unexpectedHealthWork
                }
            )
            await viewModel.bootstrap()
            await viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertEqual(try projection(), before, "Bootstrap admission changed evidence: \(label)")
            let delivered = await viewModel.syncRecentSleepSessions()
            await viewModel.waitForBootstrapAndForegroundWork()
            XCTAssertFalse(delivered, label)
            XCTAssertEqual(try projection(), before, "Sleep opportunity changed evidence: \(label)")
            XCTAssertEqual(authorizationRequests, [], label)
            XCTAssertEqual(healthReads, 0, label)
            XCTAssertEqual(recorder.invocationCount, 0, label)
        }
        #endif
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private enum HistoricalSleepHistory: String, CaseIterable {
        case parentShapedFailedSave
        case deliberateInvalidation
    }

    private enum HistoricalSleepProbeStop: Error {
        case unexpectedHealthWork
    }

    private struct HistoricalSleepProjection: Equatable {
        let settings: ReceiverConnectionRecordV2?
        let primary: String
        let backup: String
        let observers: [String: Int]
        let files: [String: Data]
    }
    #endif
}

func makeResetTestTransferStore(root: URL, defaults: UserDefaults) -> LastAcceptedTransferObservationStore {
    LastAcceptedTransferObservationStore(
        userDefaults: defaults, resetEpochURL: root.appendingPathComponent("accepted-transfer-reset-epoch")
    )
}

private final class OfflinePreflightTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var events: [String] { lock.withLock { recorded } }
    func record(_ event: String) { lock.withLock { recorded.append(event) } }
    func reset() { lock.withLock { recorded.removeAll() } }
}

private final class OfflinePreflightURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var trace: OfflinePreflightTrace?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.trace?.record("http.\(request.httpMethod ?? "UNKNOWN").\(request.url?.path ?? "UNKNOWN").failed")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

private enum Issue96CodecInvalidation { case cancel, replace, reset }

@MainActor
private final class Issue96SafetyState {
    var reset: Task<Void, Never>?
    var resetBoundaryValid = false
}

private final class Issue96CodecInvalidationDriver: @unchecked Sendable {
    private let target: FileSleepSyncManifestStore.CodecOperation
    private let lock = NSLock()
    private let entry = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let applied = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private var armed = false
    private var entered = false
    private var released = false
    private var invalidated = false
    private var action: Task<Void, Error>?

    init(target: FileSleepSyncManifestStore.CodecOperation) { self.target = target }

    func start(waitForAdmissionClose: Bool, action: @escaping @MainActor @Sendable () throws -> Void) {
        lock.withLock { armed = true }
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { releaseCodec(); driver.leave() }
            guard entry.wait(timeout: .now() + 90) == .success else { return }
            let task = Task { @MainActor [self] in
                do {
                    try action()
                    if !waitForAdmissionClose { invalidationApplied() }
                } catch {
                    releaseCodec()
                    throw error
                }
            }
            lock.withLock { self.action = task }
            _ = applied.wait(timeout: .now() + 10)
        }
    }

    func beforeCodec(_ operation: FileSleepSyncManifestStore.CodecOperation) {
        let selected = lock.withLock {
            guard armed, !entered, !released, operation == target else { return false }
            entered = true
            return true
        }
        guard selected else { return }
        entry.signal()
        if release.wait(timeout: .now() + 20) != .success { releaseCodec() }
    }

    func invalidationApplied() {
        lock.withLock { if entered && !released { invalidated = true } }
        applied.signal()
    }

    func releaseCodec() {
        let signal = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if signal { release.signal(); entry.signal() }
    }

    var didInvalidateWhileHeld: Bool { lock.withLock { invalidated } }

    func join() async -> Result<Void, Error> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { action }
        return await task?.result ?? .success(())
    }
}

private enum Issue96CodecCase: Equatable {
    case firstJournal, trackedJournal, coldManifest, pendingReplay, completion

    var operation: FileSleepSyncManifestStore.CodecOperation {
        switch self {
        case .firstJournal: .encodePending(tracked: false)
        case .trackedJournal: .encodePending(tracked: true)
        case .coldManifest: .decodeManifest
        case .pendingReplay: .decodePending
        case .completion: .encodeManifest
        }
    }
}

private final class Issue96CodecBarrier: @unchecked Sendable {
    private let target: FileSleepSyncManifestStore.CodecOperation
    private let blocking: Bool
    private let lock = NSLock()
    private let codecEntered = DispatchSemaphore(value: 0)
    private let codecRelease = DispatchSemaphore(value: 0)
    private let heartbeatDone = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private var armed = false
    private var entered = false
    private var held = false
    private var released = false
    private var heartbeatWhileHeld = false
    private var driverObserved = false
    private var watchdogExpired = false
    private var heartbeat: Task<Void, Never>?

    init(target: FileSleepSyncManifestStore.CodecOperation, blocking: Bool) {
        self.target = target
        self.blocking = blocking
    }

    func arm() {
        lock.withLock { armed = true }
        guard blocking else { return }
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { driver.leave() }
            let signaled = codecEntered.wait(timeout: .now() + 90) == .success
            let canProbe = lock.withLock { entered && held && !released }
            guard signaled, canProbe else {
                releaseCodec()
                if !signaled { lock.withLock { watchdogExpired = true } }
                return
            }
            let task = Task { @MainActor [self] in
                lock.withLock { heartbeatWhileHeld = held && !released }
                heartbeatDone.signal()
            }
            lock.withLock { heartbeat = task }
            let completed = heartbeatDone.wait(timeout: .now() + 2) == .success
            lock.withLock { driverObserved = completed && heartbeatWhileHeld && held && !released }
            releaseCodec()
        }
    }

    func beforeCodec(_ operation: FileSleepSyncManifestStore.CodecOperation) {
        let selected = lock.withLock {
            guard armed, !entered, !released, operation == target else { return false }
            entered = true
            held = blocking
            return true
        }
        guard selected, blocking else { return }
        codecEntered.signal()
        if codecRelease.wait(timeout: .now() + 15) != .success {
            releaseCodec()
            lock.withLock { watchdogExpired = true }
        }
        lock.withLock { held = false }
    }

    func releaseCodec() {
        let shouldSignal = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldSignal {
            codecRelease.signal()
            codecEntered.signal()
        }
    }

    func join() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { heartbeat }
        await task?.value
    }

    func observation() -> (entered: Bool, driverObservedHeartbeatWhileHeld: Bool, watchdogExpired: Bool) {
        lock.withLock { (entered, driverObserved, watchdogExpired) }
    }
}

private final class Issue96CodecAudit: @unchecked Sendable {
    private let root: URL
    private let lock = NSLock()
    private let expectedCommitted: SleepSyncManifest
    private let recorder: PayloadFenceNetworkRecorder
    private var failures = 0
    private var untrackedWrites = 0
    private var trackedWrites = 0
    private var preACKChecks = 0
    private var pendingBeforeACK: SleepSyncPendingTransition?

    init(root: URL, committed: SleepSyncManifest, recorder: PayloadFenceNetworkRecorder) {
        self.root = root
        self.expectedCommitted = committed
        self.recorder = recorder
    }

    private var manifestURL: URL { root.appendingPathComponent("sleep.json") }
    private var pendingURL: URL { manifestURL.appendingPathExtension("pending") }

    private func payloadFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("outbox"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
    }

    func observe(_ operation: FileSleepSyncManifestStore.CodecOperation) {
        do {
            switch operation {
            case .encodePending(tracked: false):
                let files = try payloadFiles()
                let valid = !FileManager.default.fileExists(atPath: pendingURL.path)
                    && files.isEmpty
                lock.withLock { untrackedWrites += 1; if !valid { failures += 1 } }
            case .encodePending(tracked: true):
                let previous = try JSONDecoder().decode(SleepSyncPendingTransition.self, from: Data(contentsOf: pendingURL))
                let files = try payloadFiles()
                let payloadMatches = try files.first.map { try Data(contentsOf: $0) == previous.payload } ?? false
                let valid = previous.outboxItemID == nil && files.count == 1
                    && payloadMatches
                lock.withLock { trackedWrites += 1; if !valid { failures += 1 } }
            case .encodeManifest:
                let previous = try JSONDecoder().decode(SleepSyncPendingTransition.self, from: Data(contentsOf: pendingURL))
                let files = try payloadFiles()
                let payloadMatches = try files.first.map { try Data(contentsOf: $0) == previous.payload } ?? false
                let valid = files.count == 1
                    && files.first?.deletingPathExtension().lastPathComponent == previous.outboxItemID
                    && payloadMatches && recorder.acceptedPayloads == [previous.payload]
                lock.withLock { if !valid || preACKChecks == 0 { failures += 1 } }
            case .decodeManifest, .decodePending: break
            }
        } catch {
            lock.withLock { failures += 1 }
        }
    }

    func beforeACK(_ payload: Data) throws {
        let committed = try JSONDecoder().decode(SleepSyncManifest.self, from: Data(contentsOf: manifestURL))
        let pending = try JSONDecoder().decode(SleepSyncPendingTransition.self, from: Data(contentsOf: pendingURL))
        let files = try payloadFiles()
        let itemIsFIFOHead = files.count == 1 && files.first?.deletingPathExtension().lastPathComponent == pending.outboxItemID
        let matches = pending.payload == payload && itemIsFIFOHead
        lock.withLock {
            preACKChecks += 1
            pendingBeforeACK = pending
            if !matches || committed != expectedCommitted { failures += 1 }
        }
    }

    func observation() -> (
        failures: Int, untrackedWrites: Int, trackedWrites: Int,
        preACKChecks: Int, pendingBeforeACK: SleepSyncPendingTransition?
    ) {
        lock.withLock { (failures, untrackedWrites, trackedWrites, preACKChecks, pendingBeforeACK) }
    }
}

#if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
private final class SleepPayloadUnlinkInterruption: FileManager, @unchecked Sendable {
    enum Fault: Error { case afterUnlink }
    private let payloadURL: URL
    private let lock = NSLock()
    private var faultCount = 0

    init(payloadURL: URL) {
        self.payloadURL = payloadURL
        super.init()
    }

    var interruptions: Int { lock.withLock { faultCount } }

    override func removeItem(at url: URL) throws {
        try super.removeItem(at: url)
        guard url == payloadURL else { return }
        lock.withLock { faultCount += 1 }
        throw Fault.afterUnlink
    }
}
#endif

#if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
private final class SleepJournalUnlinkInterruption: FileManager, @unchecked Sendable {
    private enum Fault: Error { case interrupted }
    private let journalURL: URL
    private let afterUnlink: Bool
    private let lock = NSLock()
    private var faultCount = 0
    private var faultEnabled = true

    init(journalURL: URL, afterUnlink: Bool) {
        self.journalURL = journalURL
        self.afterUnlink = afterUnlink
        super.init()
    }

    var interruptions: Int { lock.withLock { faultCount } }

    func stopInterrupting() {
        lock.withLock { faultEnabled = false }
    }

    override func removeItem(at url: URL) throws {
        guard url == journalURL else { return try super.removeItem(at: url) }
        let shouldInterrupt = lock.withLock {
            guard faultEnabled else { return false }
            faultCount += 1
            return true
        }
        guard shouldInterrupt else { return try super.removeItem(at: url) }
        if afterUnlink { try super.removeItem(at: url) }
        throw Fault.interrupted
    }
}
#endif

@MainActor
private final class DirectSleepPreparationFixture {
    static let installationID = "synthetic-issue96-installation"
    let root: URL
    let suiteName = "Synthetic.Issue96.SleepPreparation.\(UUID())"
    let defaults: UserDefaults
    let settings: ReceiverSettingsStore
    let background: BackgroundSyncSettingsStore
    let generations: [String: Int]
    let sleep: FileSleepSyncManifestStore
    let outbox: FileOutbox
    let initialManifest: SleepSyncManifest
    let children: [HealthKitSleepChildSample]
    let previousAnchor = "synthetic-issue96-previous-anchor"
    let nextAnchor = "synthetic-issue96-next-anchor"
    var platformDrainReady = true
    var directScheduleCount = 0
    var cancelledSchedulingCount = 0
    let recorder = PayloadFenceNetworkRecorder()
    let session: URLSession
    var readAnchors: [String?] = []

    init(
        nightCount: Int = 3,
        childrenPerNight: Int = 8,
        historyOrigin: Date = Date(timeIntervalSince1970: 1_700_000_000),
        cursorless: Bool = false
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Synthetic-Issue96-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = ReceiverSettingsStore(
            userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true }
        )
        try settings.save(receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-issue96-credential", rotateBindingID: true)
        background = BackgroundSyncSettingsStore(userDefaults: defaults)
        try background.setEnabledDurably(true)
        try background.markPendingObserverTypeCodes(["sleep_analysis"])
        generations = try background.loadPendingObserverTypeCodeGenerations()
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        sleep = try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json"))
        let reservation = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: settings.receiverSettingsGenerationToken,
            historyDepth: .allAvailable, historyStartDate: nil,
            sourceKey: "apple_health.phone.\(Self.installationID)", baselineResetEpoch: 1,
            identityNamespace: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000096"))
        )
        let date = historyOrigin
        let samples = try (0 ..< nightCount * childrenPerNight).map { index in
            let start = date.addingTimeInterval(Double(index / childrenPerNight) * 86_400 + Double(index % childrenPerNight) * 1_800)
            return HealthKitSleepChildSample(
                uuid: try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))),
                stage: index.isMultiple(of: 2) ? "core" : "deep", start: start,
                end: start.addingTimeInterval(1_800)
            )
        }
        children = samples
        if cursorless {
            initialManifest = reservation
        } else {
            initialManifest = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
                previousManifest: reservation,
                changes: HealthKitAnchoredSleepChanges(addedSamples: samples, deletedSamples: [],
                    anchorCursorValue: previousAnchor, receivedAt: date.addingTimeInterval(Double(nightCount) * 86_400)),
                receiverSettingsGeneration: settings.receiverSettingsGenerationToken,
                historyDepth: .allAvailable, historyStartDate: nil, generatedAt: date
            )).manifest
        }
        try sleep.saveManifest(initialManifest)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    func cleanUp() {
        session.invalidateAndCancel()
        PayloadFenceURLProtocol.networkRecorder = nil
        defaults.removePersistentDomain(forName: suiteName)
        XCTAssertNoThrow(try FileManager.default.removeItem(at: root))
    }
}

// The independent driver can release preparation even if a regression blocks MainActor.
// Every mutable field is protected by the lock; the optional action is joined on MainActor.
private final class DirectSleepPreparationBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let actionDone = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private var didEnter = false
    private var observedEntry = false
    private var released = false
    private var actionBeforeRelease = false
    private var actionTask: Task<Void, any Error>?

    func blockPreparation() {
        let isFirst = lock.withLock {
            guard !didEnter else { return false }
            didEnter = true
            return true
        }
        guard isFirst else { return }

        entered.signal()
        if release.wait(timeout: .now() + 15) != .success {
            releasePreparation()
        }
    }

    func startDriver(action: @escaping @MainActor @Sendable () throws -> Void = {}) {
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { driver.leave() }
            let observed = entered.wait(timeout: .now() + 5) == .success
            lock.withLock { observedEntry = observed }
            if observed {
                let task = Task { @MainActor [self] in
                    defer { actionDone.signal() }
                    try action()
                    lock.withLock { actionBeforeRelease = !released }
                }
                lock.withLock { actionTask = task }
                _ = actionDone.wait(timeout: .now() + 5)
            }
            releasePreparation()
        }
    }

    func releasePreparation() {
        let shouldRelease = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldRelease { release.signal() }
    }

    func joinDriver() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { actionTask }
        try await task?.value
    }

    func observation() -> (entered: Bool, actionBeforeRelease: Bool) {
        lock.withLock { (observedEntry, actionBeforeRelease) }
    }
}

private final class FaultingSleepManifestStore: SleepSyncManifestStoring, @unchecked Sendable {
    @MainActor var onPendingLoad: (() -> Void)?
    @MainActor var pauseManifest: (() async -> Void)?
    let base: FileSleepSyncManifestStore
    let point: SleepStoreFaultFixture.Point
    var faultEnabled = false
    var faultCount = 0
    var failure: Error = CocoaError(.fileWriteUnknown, userInfo: [
        NSLocalizedDescriptionKey: SleepStoreFaultFixture.privateMarker,
        NSFilePathErrorKey: "/synthetic/" + SleepStoreFaultFixture.privateMarker,
        NSUnderlyingErrorKey: NSError(domain: "synthetic.private", code: 1, userInfo: [
            NSLocalizedDescriptionKey: SleepStoreFaultFixture.privateMarker
        ]),
    ])

    init(base: FileSleepSyncManifestStore, point: SleepStoreFaultFixture.Point) {
        self.base = base
        self.point = point
    }

    private func fail(_ point: SleepStoreFaultFixture.Point) throws {
        if faultEnabled && self.point == point {
            faultCount += 1
            throw failure
        }
    }

    func loadManifest() throws -> SleepSyncManifest? { try base.loadManifest() }
    func loadPendingTransition() throws -> SleepSyncPendingTransition? { try base.loadPendingTransition() }
    func retireHeaderForDisconnect() throws { try base.retireHeaderForDisconnect() }
    var recoveryMayBeNeeded: Bool { base.recoveryMayBeNeeded }
    func revisionForSync() throws -> SleepSyncStorageRevision { try base.revisionForSync() }
    @MainActor
    func loadHeaderForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncHeader? {
        await pauseManifest?()
        return try await base.loadHeaderForSync(validate: validate)
    }

    @MainActor
    func loadManifestForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncManifest? {
        await pauseManifest?()
        return try await base.loadManifestForSync(validate: validate)
    }

    @MainActor
    func loadPendingForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncPendingTransition? {
        let pending = try await base.loadPendingForSync(validate: validate)
        onPendingLoad?()
        return pending
    }

    @MainActor
    func saveManifestForSync(_ manifest: SleepSyncManifest, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        try fail(.manifestSave)
        return try await base.saveManifestForSync(manifest, validate: validate)
    }

    @MainActor
    func savePendingForSync(_ transition: SleepSyncPendingTransition, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        try fail(.pendingSave)
        if transition.rejectedMinimumResetEpoch != nil { try fail(.rejectionPendingSave) }
        return try await base.savePendingForSync(transition, validate: validate)
    }

    @MainActor
    func clearPendingForSync(id: String, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        try fail(.pendingClear)
        return try await base.clearPendingForSync(id: id, validate: validate)
    }
    func saveManifest(_ manifest: SleepSyncManifest) throws {
        try fail(.manifestSave)
        try base.saveManifest(manifest)
    }
    func savePendingTransition(_ transition: SleepSyncPendingTransition) throws {
        try fail(.pendingSave)
        if transition.rejectedMinimumResetEpoch != nil {
            try fail(.rejectionPendingSave)
        }
        try base.savePendingTransition(transition)
    }
    func clearPendingTransition(id: String) throws {
        try fail(.pendingClear)
        try base.clearPendingTransition(id: id)
    }
    func resetSynchronizationState() throws {
        try fail(.rejectionReset)
        try base.resetSynchronizationState()
    }
}

private final class SleepStoreFaultFixture: @unchecked Sendable {
    enum Point { case pendingSave, manifestSave, pendingClear, rejectionPendingSave, rejectionReset }
    static let privateMarker = "synthetic-private-error-marker"
    let root: URL
    let suiteName: String
    let defaults: UserDefaults
    let settings: ReceiverSettingsStore
    let background: BackgroundSyncSettingsStore
    let generations: [String: Int]
    let diagnostics: AutomaticSyncDiagnosticStore
    let outbox: FileOutbox
    let store: FaultingSleepManifestStore
    let reservation: SleepSyncManifest
    let pending: SleepSyncPendingTransition
    let recorder = PayloadFenceNetworkRecorder()
    var sessions: [URLSession] = []

    init(point: Point, withReadableBaseline: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Synthetic-Issue64-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suiteName = "Synthetic.Issue64.SleepStore.\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = ReceiverSettingsStore(userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true })
        try settings.save(receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-issue64-credential", rotateBindingID: true)
        background = BackgroundSyncSettingsStore(userDefaults: defaults)
        try background.setEnabledDurably(true)
        try background.markPendingObserverTypeCodes(["sleep_analysis"])
        generations = try background.loadPendingObserverTypeCodeGenerations()
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        diagnostics = AutomaticSyncDiagnosticStore(fileURL: root.appendingPathComponent("diagnostics.json"))
        outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        outbox.automaticSyncDiagnosticStore = diagnostics
        let base = try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json"))
        store = FaultingSleepManifestStore(base: base, point: point)
        reservation = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: settings.receiverSettingsGenerationToken,
            historyDepth: HealthHistoryDepthSelectionStore(userDefaults: defaults).historyDepth, historyStartDate: nil,
            sourceKey: "apple_health.phone.synthetic-issue64-installation", baselineResetEpoch: 1)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let addedSamples = withReadableBaseline ? [HealthKitSleepChildSample(
            uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000064")),
            stage: "core", start: date.addingTimeInterval(-3600), end: date
        )] : []
        let transition = try XCTUnwrap(SleepSyncBatchFactory.makeAnchoredSleepTransition(
            previousManifest: reservation,
            changes: HealthKitAnchoredSleepChanges(addedSamples: addedSamples, deletedSamples: [],
                anchorCursorValue: "synthetic-issue64-anchor", receivedAt: date),
            receiverSettingsGeneration: settings.receiverSettingsGenerationToken,
            historyDepth: reservation.historyDepth, historyStartDate: nil, generatedAt: date))
        let payload = try HealthBridgeBatchEncoder().encode(transition.batch)
        let binding = try XCTUnwrap(settings.receiverBindingID)
        var itemID: String?
        if point != .pendingSave {
            let item = try outbox.enqueue(payload, receiverIdentity: binding)
            itemID = item.id
        }
        pending = SleepSyncPendingTransition(payload: payload, manifest: transition.manifest,
            receiverBindingID: binding, connectionGeneration: settings.receiverSettingsGenerationToken,
            outboxItemID: itemID)
        try base.saveManifest(reservation)
        try base.savePendingTransition(pending)
    }

    func cleanUp() {
        sessions.forEach { $0.invalidateAndCancel() }
        PayloadFenceURLProtocol.networkRecorder = nil
        defaults.removePersistentDomain(forName: suiteName)
        XCTAssertNoThrow(try FileManager.default.removeItem(at: root))
    }
}

@MainActor
private final class AutomaticStepsFaultFixture {
    enum ReadFailure: Error { case injected }

    let root: URL
    let suiteName = "AutomaticStepsFaultTests.\(UUID().uuidString)"
    let tokenStore = MemoryReceiverTokenStore()
    let backupStore = MemoryReceiverTokenStore()
    let pairingPendingStore = MemoryReceiverTokenStore()
    let installationStore = MemoryReceiverTokenStore()
    let pairingCancellationStore = MemoryReceiverTokenStore()
    let recorder = PayloadFenceNetworkRecorder()
    let previousAnchor: String
    let currentAnchor: String
    private(set) var receiverBindingID = ""
    var sessions: [URLSession] = []
    var failRawRead = false
    var oversizedRawSteps = false
    var databaseLocked = false
    var beforeRawRead: (@MainActor () async -> Void)?
    var acceptBackgroundHandoff = false
    var startedIDs: [String] = []
    var beforeQuantityRead: (@MainActor () throws -> Void)?
    var failStepsDailyRead = false
    var emptyStepsDailyRead = false
    var captureObservationOrder = false
    var deleteRawSample = false
    var completedStepsValue: Double = 4_321
    var completedBasalEnergyValue: Double = 345
    private(set) var declinedBackgroundSchedules = 0
    var beforeBackgroundSchedule: (@MainActor () async -> Void)?
    private(set) var rawAnchors: [String] = []
    private(set) var rawReadStarts: [Date?] = []
    var quantityReadAnchors: [String?] = []
    private(set) var dailyRequests: [[String]] = []
    private(set) var readEvents: [String] = []
    private(set) var completedStepsDay: HealthKitDailyActivityAggregate?
    private(set) var dailyWindowStarts: [Date] = []
    private(set) var ordersBeforeRead: [Issue63OutboxOrderSnapshot?] = []
    var ownersStarted = 0
    var ownersFinished = 0
    var platformDrains = 0
    var sampleStart: Date
    var projectRawSampleDay = false

    init(sampleStart: Date = Date().addingTimeInterval(-120), hasInitialAnchor: Bool = true) throws {
        self.sampleStart = sampleStart
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutomaticStepsFaultTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        previousAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 41))
        currentAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 42))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = makeSettingsStore(defaults: defaults)
        try settings.save(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-steps-fault-credential",
            rotateBindingID: true
        )
        receiverBindingID = try XCTUnwrap(settings.receiverBindingID)
        try BackgroundSyncSettingsStore(userDefaults: defaults).setEnabledDurably(true)
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        if hasInitialAnchor {
            try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json")).saveCursorValue(
                previousAnchor,
                receiverBindingID: receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            )
            CoreLaneUploadProofStore(userDefaults: defaults).markUploadedRecords(
                lane: .steps, receiverBindingID: receiverBindingID
            )
        }
    }

    func makeSettingsStore(defaults: UserDefaults) -> ReceiverSettingsStore {
        ReceiverSettingsStore(
            userDefaults: defaults, tokenStore: tokenStore,
            preCutoverBackupStore: backupStore, synchronize: { true }
        )
    }

    func pending() throws -> [String: Int] {
        try BackgroundSyncSettingsStore(userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)))
            .loadPendingObserverTypeCodeGenerations()
    }

    func admit(_ types: [String]) throws -> [String: Int] {
        let store = BackgroundSyncSettingsStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        try store.markPendingObserverTypeCodes(types)
        let admitted = try store.loadPendingObserverTypeCodeGenerations()
        XCTAssertEqual(admitted.keys.sorted(), types.sorted())
        return admitted
    }

    func stepCursor(kind: String = StepCountSyncBatchFactory.anchoredCursorKind) throws -> String? {
        try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json")).cursorValue(
            receiverBindingID: receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: kind
        )
    }

    func acceptedSamples(kind: String) throws -> [HealthBridgeSample] {
        try recorder.acceptedPayloads.flatMap {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0).samples
        }.filter { $0.metadata["sample_kind"] == kind }
    }

    func inspectBeforeACK(eligible: [String], admitted: [String: Int], acceptedBefore: Int, opportunity: Int) {
        let root = root
        let suiteName = suiteName
        let binding = receiverBindingID
        let rawCursor = opportunity == 1 ? previousAnchor : currentAnchor
        let dailyCursor = currentAnchor
        recorder.setBeforeResponse { payload, acceptedCount in
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
            let pending = try BackgroundSyncSettingsStore(
                userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName))
            ).loadPendingObserverTypeCodeGenerations()
            if acceptedCount == acceptedBefore {
                XCTAssertEqual(pending.keys.sorted(), eligible.sorted())
            }
            let outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
            XCTAssertTrue(try outbox.pendingItems().contains { try Data(contentsOf: $0.fileURL) == payload })
            for sample in batch.samples {
                let generation = try XCTUnwrap(pending[sample.typeCode], "Generation must remain pending before ACK.")
                if let original = admitted[sample.typeCode] { XCTAssertEqual(generation, original) }
                let isDaily = sample.metadata["sample_kind"] == "daily_aggregate"
                XCTAssertEqual(try outbox.hasPendingGenerationRetirement(
                    typeCode: sample.typeCode, generation: generation
                ), isDaily, "Only daily coverage can carry the retirement marker.")
                if sample.typeCode == "steps" {
                    let cursor = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json")).cursorValue(
                        receiverBindingID: binding,
                        sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                        cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
                    )
                    XCTAssertEqual(cursor, isDaily ? dailyCursor : rawCursor,
                        "Raw cursor advances only after its ACK; daily delivery preserves it.")
                }
            }
        }
    }

    func readRaw(anchor: String?, start: Date?, receivedAt: Date) throws -> HealthKitAnchoredStepChanges {
        try captureOrderBeforeRead()
        readEvents.append("steps.raw")
        if projectRawSampleDay, rawReadStarts.isEmpty {
            // Use the raw query's clock once, near the end of the last completed local day.
            sampleStart = Calendar.current.startOfDay(for: receivedAt).addingTimeInterval(-120)
            XCTAssertLessThanOrEqual(try XCTUnwrap(start), sampleStart)
        }
        rawReadStarts.append(start)
        if let anchor {
            rawAnchors.append(anchor)
            XCTAssertTrue([previousAnchor, currentAnchor].contains(anchor))
            XCTAssertNil(start)
        } else {
            XCTAssertNotNil(start)
        }
        if databaseLocked { throw HKError(.errorDatabaseInaccessible) }
        if failRawRead {
            readEvents.append("steps.raw.failed")
            throw ReadFailure.injected
        }
        readEvents.append("steps.raw.succeeded")
        if oversizedRawSteps {
            let provenance = HealthKitSampleProvenance(sourceName: String(repeating: "x", count: 2_500_000))
            return HealthKitAnchoredStepChanges(
                stepSamples: (0..<2).map { _ in
                    .init(uuid: UUID(), start: sampleStart, end: sampleStart.addingTimeInterval(60),
                          count: 17, provenance: provenance)
                },
                deletedStepSamples: [], anchorCursorValue: currentAnchor,
                windowStart: sampleStart, windowEnd: receivedAt
            )
        }
        let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000058"))
        if deleteRawSample {
            return HealthKitAnchoredStepChanges(
                stepSamples: [], deletedStepSamples: [.init(uuid: id, deletedAt: receivedAt)],
                anchorCursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 43)),
                windowStart: sampleStart, windowEnd: receivedAt
            )
        }
        return HealthKitAnchoredStepChanges(
            stepSamples: anchor == currentAnchor ? [] : [HealthKitStepSampleSummary(
                uuid: id,
                start: sampleStart, end: sampleStart.addingTimeInterval(60), count: 17
            )],
            deletedStepSamples: [], anchorCursorValue: currentAnchor,
            windowStart: sampleStart, windowEnd: receivedAt
        )
    }

    func readDaily(types: [String], start: Date, end: Date, calendar: Calendar) throws -> [HealthKitDailyActivityAggregate] {
        try captureOrderBeforeRead()
        readEvents.append("\(types.joined(separator: ",")).daily")
        dailyRequests.append(types)
        dailyWindowStarts.append(start)
        XCTAssertFalse(types.isEmpty)
        XCTAssertTrue(Set(types).isSubset(of: ["steps", "basal_energy", "energy"]))
        XCTAssertEqual(calendar.timeZone, Calendar.current.timeZone)
        if failStepsDailyRead, types.contains("steps") { throw ReadFailure.injected }
        if emptyStepsDailyRead, types.contains("steps") { return [] }
        readEvents.append("\(types.joined(separator: ",")).daily.succeeded")
        let today = calendar.startOfDay(for: end)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
        let completedDay = projectRawSampleDay
            ? try XCTUnwrap(calendar.dateInterval(of: .day, for: sampleStart))
            : DateInterval(start: yesterday, end: today)
        XCTAssertLessThanOrEqual(start, completedDay.start)
        XCTAssertLessThanOrEqual(completedDay.end, today)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return types.flatMap { type in
            let completed = HealthKitDailyActivityAggregate(
                typeCode: type, dayStart: completedDay.start, dayEnd: completedDay.end,
                value: type == "steps" ? completedStepsValue : completedBasalEnergyValue,
                calendarDay: formatter.string(from: completedDay.start),
                timeZoneIdentifier: calendar.timeZone.identifier
            )
            if type == "steps" { completedStepsDay = completed }
            return [completed, HealthKitDailyActivityAggregate(
                typeCode: type, dayStart: today, dayEnd: tomorrow, value: 99,
                isComplete: false, calendarDay: formatter.string(from: today),
                timeZoneIdentifier: calendar.timeZone.identifier
            )]
        }
    }

    func declineBackgroundScheduling() -> DirectUploadPublication {
        declinedBackgroundSchedules += 1
        return .init()
    }

    private func captureOrderBeforeRead() throws {
        guard captureObservationOrder else { return }
        let manifest = root.appendingPathComponent("outbox/.fifo-sequence")
        let snapshot: Issue63OutboxOrderSnapshot?
        if FileManager.default.fileExists(atPath: manifest.path) {
            snapshot = try JSONDecoder().decode(Issue63OutboxOrderSnapshot.self, from: Data(contentsOf: manifest))
        } else {
            snapshot = nil
        }
        ordersBeforeRead.append(snapshot)
    }

    func cleanUp() {
        sessions.forEach { $0.invalidateAndCancel() }
        PayloadFenceURLProtocol.networkRecorder = nil
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

private struct Issue63OutboxOrderSnapshot: Decodable {
    let nextSequence: UInt64
    let observationNamespace: String?
}

private enum Issue63FixtureError: Error { case isolatedHostRequired }

private struct Issue63ObservationWire: Decodable {
    let namespace: String
    let sequence: UInt64
    let typeCode: String
    let rawIntervals: [Issue63RawIntervalWire]
    let statisticsWindow: HealthBridgeTimeWindow?

    enum CodingKeys: String, CodingKey {
        case namespace, sequence
        case typeCode = "type_code"
        case rawIntervals = "raw_intervals"
        case statisticsWindow = "statistics_window"
    }
}

private struct Issue63RawIntervalWire: Decodable {
    let clientRecordID: String
    let startTime: String
    let endTime: String

    enum CodingKeys: String, CodingKey {
        case clientRecordID = "client_record_id"
        case startTime = "start_time"
        case endTime = "end_time"
    }
}

private struct ResetObservation {
    let queuedItemCount: Int
    let clearIntentIsActive: Bool
}

private final class HeldFirstProtocolResponse: @unchecked Sendable {
    let held = XCTestExpectation(description: "First real HTTP response is held")
    private let lock = NSLock()
    private var used = false
    private var resume: (@Sendable () -> Void)?

    func holdFirst(_ resume: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        guard !used else {
            lock.unlock()
            return false
        }
        used = true
        self.resume = resume
        lock.unlock()
        held.fulfill()
        return true
    }

    @discardableResult
    func release() -> Bool {
        lock.lock()
        used = true
        let resume = self.resume
        self.resume = nil
        lock.unlock()
        resume?()
        return resume != nil
    }
}

private final class ResponseBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    private var released = false

    func hold(_ resume: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return false }
        waiting.append(resume)
        return true
    }

    @discardableResult
    func resumeOne() -> Bool {
        let callback = lock.withLock { waiting.popLast() }
        callback?()
        return callback != nil
    }

    func release() {
        lock.lock()
        released = true
        let callbacks = waiting
        waiting.removeAll()
        lock.unlock()
        callbacks.forEach { $0() }
    }
}

private final class PayloadFenceNetworkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var pairingCompletionValue: Data?
    var pairingCompletion: Data? {
        get { lock.withLock { pairingCompletionValue } }
        set { lock.withLock { pairingCompletionValue = newValue } }
    }
    private var count = 0
    private var recordedPayloads: [Data] = []
    private var successfulPayloads: [Data] = []
    private var failedStepsSampleKinds: Set<String> = []
    private var failedCursorKinds: Set<String> = []
    private var beforeResponse: (@Sendable (Data, Int) throws -> Void)?
    private var inspectionCount = 0
    private var forcedResponseStatusCode: Int?
    private var capabilitySupport: Bool?
    private var capabilityRequests = 0
    private var timeoutPending = false

    func timeOutNextCapability() { lock.withLock { timeoutPending = true } }

    func consumeCapabilityTimeout() -> Bool {
        lock.withLock {
            defer { timeoutPending = false }
            return timeoutPending
        }
    }
    private var heldCapabilityHandler: (@Sendable () -> Void)?
    private var heldResponseHandler: (@Sendable (Data?, @escaping @Sendable () -> Void) -> Bool)?

    func setHeldResponseHandler(
        forPayload expectedPayload: Data? = nil,
        _ handler: @escaping @Sendable (@escaping @Sendable () -> Void) -> Bool
    ) {
        lock.lock()
        heldResponseHandler = { payload, resume in
            (expectedPayload == nil || payload == expectedPayload) && handler(resume)
        }
        lock.unlock()
    }

    func holdResponseIfRequested(payload: Data?, resume: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        let handler = heldResponseHandler
        lock.unlock()
        return handler?(payload, resume) ?? false
    }

    func setFailedCursorKinds(_ kinds: Set<String>) {
        lock.lock()
        failedCursorKinds = kinds
        lock.unlock()
    }

    func setResponseStatusCode(_ statusCode: Int) {
        lock.lock()
        forcedResponseStatusCode = statusCode
        lock.unlock()
    }

    func setCapabilitySupport(_ supported: Bool) {
        lock.lock()
        capabilitySupport = supported
        lock.unlock()
    }

    func setHeldCapabilityHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        heldCapabilityHandler = handler
        lock.unlock()
    }

    var capabilityRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return capabilityRequests
    }

    func holdCapabilityResponseIfRequested() -> Bool {
        lock.lock()
        capabilityRequests += 1
        let handler = heldCapabilityHandler
        lock.unlock()
        guard let handler else { return false }
        handler()
        return true
    }

    var capabilityResponseBody: Data? {
        lock.lock()
        let supported = capabilitySupport
        lock.unlock()
        guard let supported else { return nil }
        return Data("""
        {"schema_id":"health_bridge.receiver_capabilities.v1","batch_schema_id":"health_bridge.batch.v1","nutrition_supported":\(supported)}
        """.utf8)
    }

    func setBeforeResponse(_ inspect: @escaping @Sendable (Data, Int) throws -> Void) {
        lock.lock()
        beforeResponse = inspect
        lock.unlock()
    }

    var responseInspectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return inspectionCount
    }

    func inspectBeforeResponse(_ payload: Data) throws {
        lock.lock()
        let inspect = beforeResponse
        let acceptedCount = successfulPayloads.count
        if inspect != nil { inspectionCount += 1 }
        lock.unlock()
        try inspect?(payload, acceptedCount)
    }

    func setFailedStepsSampleKinds(_ kinds: Set<String>) {
        lock.lock()
        failedStepsSampleKinds = kinds
        lock.unlock()
    }

    func responseStatusCode(for payload: Data?) -> Int {
        lock.lock()
        let failedKinds = failedStepsSampleKinds
        let failedCursors = failedCursorKinds
        let forcedStatus = forcedResponseStatusCode
        lock.unlock()
        if let forcedStatus { return forcedStatus == 202 && payload == nil ? 200 : forcedStatus }
        guard !failedKinds.isEmpty || !failedCursors.isEmpty else { return payload == nil ? 200 : 202 }
        guard let payload,
              let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload) else {
            return 500
        }
        if batch.sync.cursors.contains(where: { failedCursors.contains($0.cursorKind) }) { return 500 }
        return batch.samples.contains {
            $0.typeCode == "steps" && failedKinds.contains($0.metadata["sample_kind"] ?? "")
        } ? 500 : 202
    }

    var acceptedPayloads: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return successfulPayloads
    }

    func recordAcceptedPayload(_ payload: Data) {
        lock.lock()
        successfulPayloads.append(payload)
        lock.unlock()
    }

    var payloads: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return recordedPayloads
    }

    func recordPayload(_ payload: Data) {
        lock.lock()
        recordedPayloads.append(payload)
        lock.unlock()
    }

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func recordInvocation() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class BootstrapInvocationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func recordInvocation() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class PayloadFenceURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var networkRecorder: PayloadFenceNetworkRecorder?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.networkRecorder?.recordInvocation()
        if request.url?.path == "/v1/pairing/redeem", let completion = Self.networkRecorder?.pairingCompletion {
            completeLoading(with: nil, pairingCompletion: completion)
            return
        }
        var payload: Data?
        if let body = request.httpBody {
            payload = body
            Self.networkRecorder?.recordPayload(body)
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else {
                    client?.urlProtocol(self, didFailWithError: stream.streamError ?? URLError(.cannotDecodeContentData))
                    return
                }
                if count == 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            payload = body
            Self.networkRecorder?.recordPayload(body)
        }
        let responsePayload = payload
        if request.url?.path == "/v1/capabilities",
           Self.networkRecorder?.holdCapabilityResponseIfRequested() == true { return }
        if request.url?.path == "/v1/capabilities", Self.networkRecorder?.consumeCapabilityTimeout() == true {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        if Self.networkRecorder?.holdResponseIfRequested(
            payload: responsePayload,
            resume: { self.completeLoading(with: responsePayload) }
        ) == true { return }
        completeLoading(with: payload)
    }

    private func completeLoading(with requestBody: Data?, pairingCompletion: Data? = nil) {
        let payload = request.url?.path.hasSuffix("/v1/batches") == true ? requestBody : nil
        let statusCode = Self.networkRecorder?.responseStatusCode(for: payload) ?? (payload == nil ? 200 : 202)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: statusCode,
                  httpVersion: nil,
                  headerFields: url.path == "/v1/capabilities"
                    ? ["Content-Type": "application/json", "Cache-Control": "no-store"]
                    : ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if statusCode == 202, let payload {
            do {
                try Self.networkRecorder?.inspectBeforeResponse(payload)
            } catch {
                XCTFail("Pre-ACK inspection failed.")
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = statusCode == 409
            ? #"{"error":"sleep_baseline_reset_epoch_conflict","minimum_reset_epoch":2}"#
            : statusCode == 200 ? #"{"status":"ok"}"# : #"{"status":"synthetic_failure"}"#
        let capabilityBody = statusCode == 200 && url.path == "/v1/capabilities"
            ? Self.networkRecorder?.capabilityResponseBody : nil
        if statusCode == 202, let payload {
            guard let receipt = try? BatchResponseFixture.receipt(for: payload) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
                return
            }
            client?.urlProtocol(self, didLoad: receipt)
        } else {
            client?.urlProtocol(self, didLoad: pairingCompletion ?? capabilityBody ?? Data(body.utf8))
        }
        if statusCode == 202, let payload { Self.networkRecorder?.recordAcceptedPayload(payload) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class BlockingBootstrapCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private let onStart: () -> Void
    private let onCancel: () -> Void
    private let releaseOnCancellation: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(
        releaseOnCancellation: Bool = true,
        onStart: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.releaseOnCancellation = releaseOnCancellation
        self.onStart = onStart
        self.onCancel = onCancel
    }

    func wait() async -> BackgroundUploadCancellationResult {
        onStart()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                let shouldResume = released
                if !shouldResume {
                    self.continuation = continuation
                }
                lock.unlock()
                if shouldResume {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.onCancel()
            if self.releaseOnCancellation {
                self.release()
            }
        }
        return BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true)
    }

    func release() {
        lock.lock()
        released = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

final class MemoryReceiverTokenStore: ReceiverTokenStoring {
    var loads = 0
    private var token = ""
    var rejectNextEmptySave = false
    var locked = false
    var failNextLoad = false
    var failSecondLoad = false
    var invalidData = false

    func loadToken() throws -> String {
        loads += 1
        if failNextLoad {
            failNextLoad = false
            throw CocoaError(.fileReadNoPermission)
        }
        if failSecondLoad {
            failSecondLoad = false
            failNextLoad = true
        }
        if invalidData { throw KeychainReceiverTokenStoreError.invalidData }
        if locked { throw CocoaError(.fileReadNoPermission) }
        return token
    }

    func saveToken(_ token: String) throws {
        if token.isEmpty, rejectNextEmptySave {
            rejectNextEmptySave = false
            throw ExchangeFailure.pendingCleanupUnavailable
        }
        invalidData = false
        self.token = token
    }
}

final class MemoryMailboxKeychain: MailboxKeychainClient {
    private var items: [String: Data] = [:]
    private var trustItems: [String: Data] = [:]

    func withExclusiveAccess<T>(service: String, _ body: () throws -> T) throws -> T {
        try body()
    }

    func data(service: String, account: String) throws -> Data? {
        items["\(service)\u{0}\(account)"]
    }

    func store(_ data: Data, service: String, account: String) throws {
        items["\(service)\u{0}\(account)"] = data
    }

    func remove(service: String, account: String) throws {
        items.removeValue(forKey: "\(service)\u{0}\(account)")
    }

    func trustData(service: String, record: MailboxTrustRecord) throws -> Data? {
        trustItems["\(service)\u{0}\(record.rawValue)"]
    }

    func storeTrust(_ data: Data, service: String, record: MailboxTrustRecord) throws {
        trustItems["\(service)\u{0}\(record.rawValue)"] = data
    }

    func removeTrust(service: String, record: MailboxTrustRecord) throws {
        trustItems.removeValue(forKey: "\(service)\u{0}\(record.rawValue)")
    }
}

private final class DroppedRecoveryDefaults: UserDefaults {
    private(set) var attempts = 0
    private var dropSync = false
    var failEveryMarkerSync = false

    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == "healthBridge.backgroundSync.missedObserver", value != nil {
            attempts += 1
            if failEveryMarkerSync {
                // A visible defaults value is not proof of a successful sync.
                dropSync = true
            } else if attempts == 1 {
                dropSync = true
                return
            }
        }
        super.set(value, forKey: defaultName)
    }

    override func synchronize() -> Bool {
        if dropSync {
            dropSync = false
            return false
        }
        return super.synchronize()
    }
}

private final class RejectingStartMarkerDefaults: UserDefaults {
    var reject = false
    var rejectedOutcome = "accepted"
    private(set) var succeededAtRejection: Bool?
    var onGenerationRead: (() -> Void)?

    override func object(forKey defaultName: String) -> Any? {
        if defaultName == "healthBridge.backgroundSync.retiredObserverGenerations" { onGenerationRead?() }
        return super.object(forKey: defaultName)
    }

    override func synchronize() -> Bool {
        if reject, string(forKey: "healthBridge.backgroundSync.lastOutcome") == rejectedOutcome {
            succeededAtRejection = bool(forKey: "healthBridge.backgroundSync.lastSucceeded")
            reject = false
            return false
        }
        return super.synchronize()
    }
}

private final class OwnerRemovalFault: FileManager, @unchecked Sendable {
    var deferUnlink = false
    var releaseAfterNextFailure = false
    private(set) var unlinkDeferred = false

    override func removeItem(at url: URL) throws {
        if deferUnlink {
            unlinkDeferred = true
            if releaseAfterNextFailure { deferUnlink = false }
            throw CocoaError(.fileWriteUnknown)
        }
        try super.removeItem(at: url)
    }

    private var survivors: Int?
    private(set) var verificationFailed = false

    func arm(_ store: FileBackgroundUploadTaskOwnershipStore, survivors: Int, onFault: (() throws -> Void)? = nil) {
        self.survivors = survivors
        store.beforeRemovalVerification = { [weak self] in
            self?.verificationFailed = true
            try onFault?()
            throw CocoaError(.fileReadUnknown)
        }
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if let survivors, let state = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: path))
        ) as? [String: Any], (state["records"] as? [Any])?.count == survivors {
            self.survivors = nil
            throw CocoaError(.fileWriteUnknown)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

private final class PackedSealFault: FileManager, @unchecked Sendable {
    var failAfterPublication: Bool?
    var minimumPublished = 1

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        let url = URL(fileURLWithPath: path)
        if let published = failAfterPublication,
           url.lastPathComponent == (published ? ".fifo-sequence" : ".enqueue-transaction"),
           !published || (try? contentsOfDirectory(atPath: url.deletingLastPathComponent().path).filter {
               $0.hasSuffix(".json")
           }.count) == minimumPublished {
            failAfterPublication = nil
            throw CocoaError(.fileWriteUnknown)
        }
        return try super.attributesOfItem(atPath: path)
    }
}

private struct Issue63ProducerStream: Codable {
    let version: Int
    let payloads: [String]
    let stageEnds: [Int]
    let replayedPayloadIndex: Int
}

@MainActor
private final class Issue63StreamFixture {
    let base: AutomaticStepsFaultFixture
    var authorize: (([String]) -> Void)?
    var dailyStatistics: ((String) -> Void)?
    var sleepStore: FaultingSleepManifestStore?
    var deleted = false
    var quantityReads = 0
    var deleteQuantities = false
    var beforeQuantity: ((String) async throws -> Void)?
    var beforeSleep: (() throws -> Void)?
    var beforeWorkout: (() async throws -> Void)?
    var resetDrain: (@MainActor () async -> Bool)?
    var preparedOutbox: FileOutbox?
    var advancingEnergy = false
    var quantityCount = 1
    var beforePublication: (() async -> Void)?
    var schedule: (() throws -> DirectUploadPublication)?
    var advancingSteps = false
    var rawTurns = 0
    var readOrder: [String] = []
    var inactiveTypes: Set<String> = []
    var inactiveReads: [String] = []

    init() throws {
        base = try AutomaticStepsFaultFixture()
        let today = Calendar.current.startOfDay(for: Date())
        base.sampleStart = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today)).addingTimeInterval(3_600)
        base.completedStepsValue = 6
    }

    func raw(anchor: String?, start: Date?, now: Date) throws -> HealthKitAnchoredStepChanges {
        if advancingSteps {
            rawTurns += 1
            return HealthKitAnchoredStepChanges(
                stepSamples: [.init(uuid: UUID(), start: base.sampleStart, end: base.sampleStart.addingTimeInterval(60), count: 17)],
                deletedStepSamples: [], anchorCursorValue: try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 100 + rawTurns)),
                windowStart: base.sampleStart, windowEnd: now
            )
        }
        if !deleted { return try base.readRaw(anchor: anchor, start: start, receivedAt: now) }
        let next = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 43))
        return HealthKitAnchoredStepChanges(
            stepSamples: [],
            deletedStepSamples: anchor == next ? [] : [HealthKitDeletedStepSample(
                uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000058")), deletedAt: now
            )],
            anchorCursorValue: next, windowStart: base.sampleStart, windowEnd: now
        )
    }

    func quantity(type: String, anchor: String?, start: Date?, now: Date) throws -> HealthKitAnchoredQuantityChanges {
        quantityReads += 1
        readOrder.append(type)
        let next = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: deleteQuantities || advancingEnergy ? 100 + quantityReads : 99))
        return HealthKitAnchoredQuantityChanges(
            typeCode: type,
            samples: deleteQuantities || inactiveTypes.contains(type) || anchor == next ? [] : (0..<quantityCount).map { _ in
                HealthKitQuantitySampleSummary(
                    uuid: UUID(), typeCode: type, start: base.sampleStart, end: base.sampleStart, value: 70
                )
            }, deletedSamples: deleteQuantities && anchor != next
                ? [.init(uuid: UUID(), typeCode: type, deletedAt: now)] : [],
            anchorCursorValue: next,
            windowStart: start ?? base.sampleStart, windowEnd: now
        )
    }
}

extension HealthBridgeCompanionResetAdmissionTests {
    func testIssue63ExportProducerCorrectionStream() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        var runtime: HealthBridgeCompanionApplicationRuntime? = try await makeIssue63StreamRuntime(fixture, foreground: true)
        _ = try fixture.base.admit(["steps"])
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        XCTAssertEqual(try fixture.base.acceptedSamples(kind: "daily_aggregate").map(\.value), [6])
        let firstEnd = fixture.base.recorder.acceptedPayloads.count
        let originalDailyIndex = try XCTUnwrap(fixture.base.recorder.acceptedPayloads.firstIndex { data in
            (try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: data))?.samples.contains {
                $0.metadata["sample_kind"] == "daily_aggregate"
            } == true
        })

        fixture.deleted = true
        fixture.base.emptyStepsDailyRead = true
        let pending = try fixture.base.admit(["steps"])
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        XCTAssertEqual(try fixture.base.pending(), pending)
        let deletedEnd = fixture.base.recorder.acceptedPayloads.count
        XCTAssertGreaterThan(deletedEnd, firstEnd)
        await runtime?.automaticSyncRuntime.cancelAndWait()
        runtime = nil

        fixture.base.emptyStepsDailyRead = false
        fixture.base.completedStepsValue = 0
        _ = try fixture.base.admit(["steps"])
        runtime = try await makeIssue63StreamRuntime(fixture, foreground: true)
        await runtime?.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps"]))
        XCTAssertEqual(try fixture.base.acceptedSamples(kind: "daily_aggregate").map(\.value), [6, 0])
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        await runtime?.automaticSyncRuntime.cancelAndWait()

        var payloads = fixture.base.recorder.acceptedPayloads.map { String(decoding: $0, as: UTF8.self) }
        let recollectedEnd = payloads.count
        payloads.append(payloads[originalDailyIndex])
        let export = Issue63ProducerStream(version: 1, payloads: payloads,
            stageEnds: [firstEnd, deletedEnd, recollectedEnd, payloads.count], replayedPayloadIndex: originalDailyIndex)
        let attachment = XCTAttachment(data: try JSONEncoder().encode(export), uniformTypeIdentifier: "public.json")
        attachment.name = "issue63-producer-stream-v1.json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func acceptDirectFiles(_ base: AutomaticStepsFaultFixture, in queue: FileOutbox, only: String? = nil,
                                   pending: BackgroundSyncSettingsStore? = nil) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: queue, cursorStore: try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json")),
            proofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            pendingGenerationStore: pending ?? BackgroundSyncSettingsStore(userDefaults: defaults)
        )
        for item in try queue.pendingItems() where only == nil || item.id == only {
            let payload = try Data(contentsOf: item.fileURL)
            XCTAssertTrue(try BatchResponseFixture.completion(posted: payload).isAcceptedResponse)
            _ = try finalizer.recordDirectReceiverAcceptance(itemID: item.id, receiverBindingID: base.receiverBindingID)
        }
    }

    private func checkNewRawAfterFailedRepair() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        fixture.advancingSteps = true
        base.failStepsDailyRead = true
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        fixture.schedule = { .init(resumed: Set(try queue.pendingItems().map(\.id))) }
        let runtime = try await makeIssue63StreamRuntime(fixture, foreground: false)
        let pending = try base.admit(["steps"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        try acceptDirectFiles(base, in: queue)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(base.dailyRequests, [["steps"]])
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertEqual(try base.pending(), pending)
        await runtime.automaticSyncRuntime.cancelAndWait()

        let resumed = try await makeIssue63StreamRuntime(fixture, foreground: false)
        let newer = try base.admit(["steps"])
        await resumed.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        XCTAssertEqual(fixture.rawTurns, 2, "A failed repair cannot spend the next generation's raw turn.")
        XCTAssertEqual(try queue.pendingItems().count, 1)
        XCTAssertEqual(try base.pending(), newer)
        try acceptDirectFiles(base, in: queue)
        XCTAssertEqual(try base.pending(), newer)
        base.failStepsDailyRead = false
        await resumed.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertTrue(try queue.hasPendingGenerationRetirements(newer))
        try acceptDirectFiles(base, in: queue)
        XCTAssertTrue(try base.pending().isEmpty)
        await resumed.automaticSyncRuntime.cancelAndWait()
    }

    func testDailyTurnsRotateAcrossOverdueStepsAndEnergyAfterACKs() async throws {
        try await checkNewRawAfterFailedRepair()
        try await checkDailyRotation(failingBasal: false)
        try await checkDailyRotation(failingBasal: true)
    }

    private func checkDailyRotation(failingBasal: Bool) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let store = BackgroundSyncSettingsStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: base.suiteName)),
            observerDirtinessStore: FileBackgroundObserverDirtinessStore(fileURL: base.root.appendingPathComponent("pending")))
        let lanes = failingBasal ? ["steps", "basal_energy", "energy"] : ["steps", "energy"]
        var failures = 0
        fixture.beforeQuantity = { type in
            if type == "basal_energy" {
                failures += 1
                throw AutomaticStepsFaultFixture.ReadFailure.injected
            }
        }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: lanes, foreground: false, pendingStore: store)
        application.viewModel.directApplicationState = { (false, 20) }
        fixture.advancingSteps = true
        fixture.advancingEnergy = true
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        fixture.schedule = { .init(resumed: Set(try queue.pendingItems().map(\.id))) }

        try store.markPendingObserverTypeCodes(lanes)
        for _ in 0..<6 {
            let count = base.dailyRequests.count
            await application.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(base.dailyRequests.count - count, Set(base.dailyRequests.dropFirst(count)).count)
            try store.markPendingObserverTypeCodes(lanes)
            let newer = try store.loadPendingObserverTypeCodeGenerations()
            try acceptDirectFiles(base, in: queue, pending: store)
            XCTAssertEqual(try store.loadPendingObserverTypeCodeGenerations(), newer)
        }
        XCTAssertEqual(failures, failingBasal ? 6 : 0)
        for lane in ["steps", "energy"] {
            XCTAssertGreaterThanOrEqual(base.dailyRequests.filter { $0 == [lane] }.count, 2, lane)
        }
        XCTAssertGreaterThanOrEqual(fixture.rawTurns, 2)
        XCTAssertGreaterThanOrEqual(fixture.quantityReads, 2)
    }

    func testSceneExitBeforeLaunchSubmissionLeavesRunningGrantAlone() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate", "weight"], foreground: false)
        application.viewModel.directApplicationState = { (true, 20) }
        let store = application.viewModel.automaticSyncSettingsStore
        store.noteSuccessfulCheck(for: ["weight"])
        _ = try fixture.base.admit(["heart_rate"])
        let reading = expectation(description: "Grant entered")
        let release = ObserverGate()
        fixture.beforeQuantity = { lane in
            if lane == "heart_rate" { reading.fulfill(); await release.wait() }
            XCTAssertFalse(Task.isCancelled)
        }
        let grant = Task { await application.automaticSyncRuntime.handleDirectProcessing() }
        await fulfillment(of: [reading], timeout: 5)
        try store.markPendingObserverTypeCodes(["weight"])
        application.runForegroundCatchUpIfNeeded()
        XCTAssertNotNil(application.automaticSyncRuntime.foregroundCatchUpCompletion())
        application.noteSceneLeftActive()
        release.signal()
        let completed = await grant.value
        XCTAssertTrue(completed)
        await application.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertEqual(try fixture.base.pending()["weight"], 1)
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func testRejectedDisconnectSuppressesIdleContinuationFromFailedCallback() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false, realUploads: true)
        let live = try LiveUploads(base)
        application.viewModel.directApplicationState = { (true, 20) }
        application.viewModel.observeBackgroundUploads(live.uploader)
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        let first = try live.enqueue("weight")
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { barrier.release() }
        base.recorder.setResponseStatusCode(422)
        let publication = try await live.schedule(barrier)
        XCTAssertEqual(publication.resumed, [first.id])
        await waitForJournal(live, settled: false)
        let sibling = try live.enqueue("height")
        _ = try base.admit(["heart_rate"])
        guard case .rejected(_, 2, true) = await application.viewModel.disconnectReceiver() else {
            return XCTFail("The sibling must prevent disconnect")
        }
        base.recorder.setResponseStatusCode(202)
        barrier.release()
        await waitForJournal(live, settled: true)
        await application.automaticSyncRuntime.waitForForegroundCatchUp()
        await application.viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(fixture.readOrder.isEmpty)
        XCTAssertEqual(try live.queue.pendingItems(), [first, sibling])
        XCTAssertEqual(base.recorder.payloads.count, 1)
        XCTAssertTrue(live.uploader.automaticContinuationAdmissionIsOpen)
    }

    func testOwnershipOpenSharesOneResultWithoutBlockingDelegateState() async throws {
        let uploader = BackgroundURLSessionOutboxUploader()
        let opening = expectation(description: "Opening the ownership file")
        opening.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        uploader.beforeOwnershipStoreOpen = {
            opening.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 8), .success)
        }
        let first = Task.detached { uploader.ownershipStoreForTesting }
        await fulfillment(of: [opening], timeout: 4)
        let second = Task.detached { uploader.ownershipStoreForTesting }
        let responsive = expectation(description: "Delegate can capture disconnect generation during file I/O")
        DispatchQueue.global().async {
            XCTAssertNotNil(uploader.refillGeneration)
            responsive.fulfill()
        }
        await fulfillment(of: [responsive], timeout: 2)
        release.signal()
        let opened = await first.value
        let shared = await second.value
        XCTAssertNotNil(opened)
        XCTAssertTrue(opened === shared)
    }
    #endif

    private var independentQuantities: [String] {
        ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate", "body_mass_index",
         "blood_glucose", "heart_rate_variability_sdnn", "oxygen_saturation", "height"]
    }

    private func checkProvenNutritionUnderFullGrants(multiFileSibling: Bool) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let nutrition = "dietary_protein"
        let busy = multiFileSibling ? ["heart_rate"] : Array(independentQuantities.prefix(8))
        let types = [nutrition] + busy
        fixture.advancingEnergy = true
        if multiFileSibling {
            fixture.beforeQuantity = { [weak fixture] type in
                fixture?.quantityCount = type == "heart_rate" ? 3_501 : 1
            }
        }
        base.recorder.setCapabilitySupport(true)
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        fixture.schedule = { .init(resumed: Set(try queue.pendingItems().map(\.id))) }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        runtime.viewModel.directApplicationState = { (false, 30) }
        let cursors = try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json"))
        try cursors.savePackedAnchors(types.map { type in
            .init(receiverIdentity: base.receiverBindingID, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                  cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type),
                  cursorValue: base.previousAnchor, hasRawRecords: true)
        })
        let store = runtime.viewModel.automaticSyncSettingsStore
        try store.markPendingObserverTypeCodes([nutrition])
        for grant in 0..<2 {
            try store.markPendingObserverTypeCodes(busy)
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            let items = try queue.pendingItems()
            if multiFileSibling {
                // The limit controls starting another query. A started sequence must seal in full.
                let batches = try items.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL)) }
                let heart = batches.filter { $0.healthTypes.first?.typeCode == "heart_rate" }
                XCTAssertEqual(heart.count, 8)
                XCTAssertEqual(heart.reduce(0) { $0 + $1.samples.count }, 3_501)
                if grant == 0 {
                    XCTAssertEqual(fixture.readOrder.first, nutrition)
                    XCTAssertTrue(try queue.hasPendingGenerationRetirements([nutrition: 1]))
                }
            } else {
                XCTAssertEqual(items.count, 8)
            }
            try acceptDirectFiles(base, in: queue)
        }
        XCTAssertEqual(fixture.readOrder.filter { $0 == nutrition }.count, 1)
        XCTAssertEqual(Set(fixture.readOrder), Set(types))
        XCTAssertNil(try base.pending()[nutrition])
        XCTAssertEqual(base.recorder.capabilityRequestCount, 1)

        if multiFileSibling {
            // The earlier raw ACK proves activity, never current receiver support.
            fixture.beforeQuantity = nil
            fixture.quantityCount = 1
            fixture.readOrder.removeAll()
            base.recorder.setCapabilitySupport(false)
            let pending = try base.admit(types)
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(base.recorder.capabilityRequestCount, 2)
            XCTAssertEqual(fixture.readOrder, busy)
            try acceptDirectFiles(base, in: queue)
            XCTAssertEqual(try base.pending(), pending.filter { $0.key == nutrition })
        }
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testLimitedPassLeavesNinthFilePendingAndAdmitsEight() async throws {
        try await checkProvenNutritionUnderFullGrants(multiFileSibling: true)
        try await checkProvenNutritionUnderFullGrants(multiFileSibling: false)
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: independentQuantities, foreground: false)
        application.viewModel.directApplicationState = { (false, 20) }
        _ = try fixture.base.admit(independentQuantities)
        await application.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        XCTAssertEqual(fixture.readOrder.count, 8)
        XCTAssertEqual(try queue.pendingItems().count, 8)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
    }

    func testProvenRepairsPrecedeUnprovenDiscoveryWithoutPermutingRawTurns() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let projections = ["basal_energy", "energy", "exercise_time"]
        let fresh = ["weight", "heart_rate"]
        let application = try await makeIssue63StreamRuntime(fixture, eligible: projections + fresh, foreground: false)
        application.viewModel.directApplicationState = { (false, 20) }
        let store = application.viewModel.automaticSyncSettingsStore
        _ = try fixture.base.admit(projections)
        await application.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "energy"))
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        try acceptDirectFiles(fixture.base, in: queue)
        var events: [String] = []
        fixture.beforeQuantity = { events.append($0) }
        fixture.dailyStatistics = { _ in events.append("daily") }
        try store.markPendingObserverTypeCodes(fresh)
        await application.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(events, Array(repeating: "daily", count: projections.count) + fresh.sorted())
        XCTAssertTrue(Set(try fixture.base.pending().keys).isSuperset(of: projections))
    }

    func testActiveLaunchDrainsBeyondOneWindowAndStopsAtSceneExit() async throws {
        for leave in [false, true] {
            let fixture = try Issue63StreamFixture()
            defer { fixture.base.cleanUp() }
            fixture.deleteQuantities = true
            let application = try await makeIssue63StreamRuntime(fixture, eligible: independentQuantities, foreground: false)
            application.viewModel.directApplicationState = { (true, .infinity) }
            _ = try fixture.base.admit(independentQuantities)
            if leave { fixture.beforeQuantity = { [weak application] _ in application?.noteSceneLeftActive() } }
            await application.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
            XCTAssertEqual(fixture.readOrder.count, leave ? 1 : independentQuantities.count)
            XCTAssertEqual(try fixture.base.pending().count, leave ? independentQuantities.count : 0)
        }
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func testActiveSettlementRechecksReadyLaneBesideRejectedFile() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["weight", "heart_rate"], foreground: false)
        let live = try LiveUploads(fixture.base)
        let held = try live.enqueue("weight")
        try live.queue.recordDirectFailure(itemID: held.id, generation: live.generation, status: 422)
        _ = try fixture.base.admit(["weight", "heart_rate"])
        let owner = try live.enqueue("height")
        let task = try live.coldTask(owner)
        defer { task.cancel() }
        application.viewModel.directApplicationState = { (true, .infinity) }
        live.uploader.setAutomaticContinuationAdmissionOpen(true)
        application.viewModel.observeBackgroundUploads(live.uploader)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        let record = try XCTUnwrap(live.owners.records().first)
        XCTAssertTrue(try live.owners.releaseAbsentOwner(record))
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        live.uploader.flightChanged?(live.uploader.refillGeneration)
        await application.automaticSyncRuntime.waitForForegroundCatchUp()
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertEqual(try fixture.base.pending(), ["weight": 1])
        XCTAssertNotNil(try live.queue.pendingItem(id: held.id))
    }

    func testOwnershipStoreRetriesAfterColdDirectoryFailure() throws {
        let files = FileManager.default
        let directory = try XCTUnwrap(files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("HealthBridgeCompanion")
        let backup = directory.appendingPathExtension(UUID().uuidString)
        let exists = files.fileExists(atPath: directory.path)
        if exists { try files.moveItem(at: directory, to: backup) }
        defer {
            try? files.removeItem(at: directory)
            if exists { try? files.moveItem(at: backup, to: directory) }
        }
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: directory)
        let uploader = BackgroundURLSessionOutboxUploader()
        XCTAssertThrowsError(try uploader.heldReceiptIDs(binding: "synthetic"))
        try files.removeItem(at: directory)
        XCTAssertEqual(try uploader.heldReceiptIDs(binding: "synthetic"), [])
    }
    #endif

    func testSystemGrantsSurviveDeniedAssertionAndProbePastBackoff() async throws {
        for processing in [true, false] {
            for backoff in [true, false] {
                let fixture = try Issue63StreamFixture()
                defer { fixture.base.cleanUp() }
                let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate", "weight"], foreground: false)
                let vm = application.viewModel
                vm.directApplicationState = { (false, 15) }
                let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
                    scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
                    beginBackgroundOwner: { _ in
                        guard backoff else { return nil }
                        return {}
                    }, healthDataAvailable: { false }
                ))
                vm.installAutomaticSyncRuntime(runtime)
                _ = try fixture.base.admit(["heart_rate"])
                if backoff {
                    for _ in 0..<2 { vm.automaticSyncSettingsStore.noteReadFailure(for: ["heart_rate"]) }
                    XCTAssertNotNil(vm.directProcessingSnapshot().nextDue)
                }
                if processing { _ = await runtime.handleDirectProcessing() }
                else { await runtime.handleBackgroundRefresh() }
                XCTAssertEqual(fixture.readOrder, backoff ? ["weight"] : ["heart_rate", "weight"])
            }
        }
    }

    func testGrantCancellationRechecksCoalescedLaunchOnSceneExit() async throws {
        for leave in [true, false] {
            let fixture = try Issue63StreamFixture()
            defer { fixture.base.cleanUp() }
            let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate", "weight"], foreground: false)
            let vm = application.viewModel
            vm.directApplicationState = { (true, 20) }
            let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
                scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
                beginBackgroundOwner: { _ in nil }, healthDataAvailable: { false }
            ))
            vm.installAutomaticSyncRuntime(runtime)
            vm.automaticSyncSettingsStore.noteSuccessfulCheck(for: ["weight"])
            _ = try fixture.base.admit(["heart_rate"])
            let first = ObserverGate(), joined = ObserverGate(), release = ObserverGate()
            let (events, finish) = AsyncStream<Void>.makeStream()
            let second = expectation(description: "Processing and launch share a read")
            fixture.beforeQuantity = { lane in
                if lane == "heart_rate" { first.signal(); await release.wait() }
                else {
                    second.fulfill()
                    var iterator = events.makeAsyncIterator()
                    _ = await iterator.next()
                    XCTAssertEqual(Task.isCancelled, leave)
                }
            }
            let owner = Task { await runtime.runAutomaticSync(reason: .launchCatchUp) }
            await first.wait()
            try vm.automaticSyncSettingsStore.markPendingObserverTypeCodes(["weight"])
            let grant = Task { @MainActor in
                joined.signal()
                return await runtime.handleDirectProcessing()
            }
            await joined.wait()
            let launch = Task { @MainActor in
                release.signal()
                await runtime.runAutomaticSync(reason: .launchCatchUp)
            }
            await fulfillment(of: [second], timeout: 5)
            if leave { runtime.noteSceneLeftActive() }
            grant.cancel()
            _ = await grant.value
            finish.finish()
            await launch.value
            await owner.value
            XCTAssertEqual(fixture.readOrder, ["heart_rate", "weight"])
        }
    }

    func testBusyGrantSettlesBeforeCoalescedObserverDrain() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate", "weight"], foreground: false)
        let vm = application.viewModel
        vm.directApplicationState = { (false, 15) }
        vm.automaticSyncSettingsStore.noteSuccessfulCheck(for: ["weight"])
        _ = try fixture.base.admit(["heart_rate"])
        let entered = expectation(description: "Grant reading")
        let trailing = expectation(description: "Observer reading")
        let settled = expectation(description: "Grant settled")
        let first = ObserverGate()
        let second = ObserverGate()
        fixture.beforeQuantity = { lane in
            if lane == "heart_rate" { entered.fulfill(); await first.wait() }
            else { trailing.fulfill(); await second.wait() }
        }
        let runtime = application.automaticSyncRuntime
        let grant = Task { @MainActor in
            _ = await runtime.handleDirectProcessing()
            settled.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        var completions = 0
        for _ in 0..<2 {
            _ = await runtime.observe("weight", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
                                      completion: BackgroundObserverAcknowledgement { completions += 1 })
        }
        XCTAssertEqual(completions, 2)
        first.signal()
        await fulfillment(of: [settled, trailing], timeout: 3)
        second.signal()
        await grant.value
        await runtime.cancelAndWait()
        XCTAssertEqual(fixture.readOrder, ["heart_rate", "weight"])
    }

    func testLimitedEnergyAlternatesRawAndDailyAcrossRelaunchAndNewObservers() async throws {
        for type in ["energy", "basal_energy"] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            fixture.advancingEnergy = true
            var kinds: [String] = []
            for turn in 0..<4 {
                let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
                let pending = try base.admit([type])
                await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: type))
                let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
                let item = try XCTUnwrap(queue.pendingItems().first, runtime.viewModel.statusMessage)
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL))
                kinds.append(try XCTUnwrap(batch.samples.first?.metadata["sample_kind"]))
                XCTAssertEqual(try base.pending(), pending)
                let newer = turn == 1 ? try base.admit([type]) : pending
                try acceptDirectFiles(base, in: queue)
                XCTAssertEqual(try base.pending(), newer)
                await runtime.automaticSyncRuntime.cancelAndWait()
            }
            XCTAssertEqual(kinds, ["raw_quantity", "daily_aggregate", "raw_quantity", "daily_aggregate"])
            XCTAssertEqual(base.dailyRequests, [[type], [type]])
        }
    }

    func testSceneExitInsideSleepPreservesEarlierQuantityAndSleepTransition() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let types = ["heart_rate", "sleep_analysis", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let vm = runtime.viewModel
        vm.directApplicationState = { (true, 30) }
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        let pending = try base.admit(types)
        var entered = false
        fixture.beforeSleep = {
            entered = true
            XCTAssertEqual(try queue.pendingItems().count, 1)
            vm.noteSceneLeftActive()
        }
        defer { fixture.beforeSleep = nil }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertTrue(entered)
        let sleep = try FileSleepSyncManifestStore(fileURL: base.root.appendingPathComponent("sleep.json"))
        let item = try XCTUnwrap(sleep.loadPendingTransition()?.outboxItemID)
        XCTAssertNotNil(try queue.pendingItem(id: item))
        XCTAssertEqual(try queue.pendingItems().count, 2)
        XCTAssertEqual(fixture.readOrder, ["heart_rate"], "No new lane starts after leaving active.")
        XCTAssertEqual(try base.pending(), pending)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
    }

    @MainActor
    private final class ObserverGate {
        private var signalled = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            if !signalled { await withCheckedContinuation { waiter = $0 } }
        }

        func signal() {
            signalled = true
            waiter?.resume()
            waiter = nil
        }
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private func checkDeadlineDuringQuantityRead(locked: Bool) async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let lanes = ["heart_rate", "weight"]
        let application = try await makeIssue63StreamRuntime(fixture, eligible: lanes, foreground: false)
        let vm = application.viewModel
        vm.directApplicationState = { (false, 15) }
        var fire: (@MainActor () -> Void)?
        var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false })
        var now = 100.0
        platform.monotonic = { now }
        platform.scheduleDeadline = { delay, expire in
            XCTAssertEqual(delay, 4.5)
            fire = expire
            return Task {}
        }
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
        vm.installAutomaticSyncRuntime(runtime)
        _ = try fixture.base.admit(lanes)
        var attempts: [String] = []
        fixture.beforeQuantity = { type in
            attempts.append(type)
            now += 4.5
            try XCTUnwrap(fire)()
            if locked { throw HKError(.errorDatabaseInaccessible) }
        }
        var completions = 0
        for wake in 1...2 {
            _ = await runtime.observe("heart_rate", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
                completion: BackgroundObserverAcknowledgement { completions += 1 })
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while vm.automaticSyncOwnerIsActive && ContinuousClock.now < limit { await Task.yield() }
            XCTAssertFalse(vm.automaticSyncOwnerIsActive)
            XCTAssertEqual(completions, wake)
            XCTAssertEqual(try fixture.base.pending(), ["heart_rate": wake + 1, "weight": 1])
        }
        XCTAssertEqual(attempts, ["heart_rate", locked ? "heart_rate" : "weight"])
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
    }

    private func checkExpiredAdmissionRequestsFallback() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = application.viewModel
        vm.directApplicationState = { (false, 10) }
        var ends = 0
        var completions = 0
        var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in { ends += 1 } }, healthDataAvailable: { false })
        platform.monotonic = { 100 }
        platform.scheduleDeadline = { _, _ in XCTFail("Deadline already elapsed"); return Task {} }
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
        vm.installAutomaticSyncRuntime(runtime)
        let fallback = expectation(description: "Expired callback gets one deferred refresh")
        BackgroundRefreshScheduler.simulateColdLaunch()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in
            XCTAssertEqual(completions, 1)
            fallback.fulfill()
        }
        defer {
            runtime.stopAdmission()
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
        }
        _ = await runtime.observe("heart_rate", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
            enteredAt: 90, completion: BackgroundObserverAcknowledgement { completions += 1 })
        await fulfillment(of: [fallback], timeout: 2)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(try fixture.base.pending(), ["heart_rate": 1])
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(ends, 1)
        XCTAssertTrue(fixture.readOrder.isEmpty)
    }

    private func checkUnconfirmedAdmissionWithholdsAcknowledgement() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let defaults = try XCTUnwrap(DroppedRecoveryDefaults(suiteName: fixture.base.suiteName))
        let application = try await makeIssue63StreamRuntime(
            fixture, eligible: ["heart_rate"], foreground: false, runDefaults: defaults, cold: true
        )
        let vm = application.viewModel
        let coordinator = HealthKitBackgroundDeliveryCoordinator(healthDataAvailable: { true },
            executeQuery: { _ in }, stopQuery: { _ in }, enableDelivery: { _, _ in }, disableDelivery: { _ in })
        var ends = 0
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in { ends += 1 } }, healthDataAvailable: { true }, backgroundDeliveryCoordinator: coordinator
        ))
        vm.installAutomaticSyncRuntime(runtime)
        runtime.prepareForBackgroundLaunch()
        let enter = try XCTUnwrap(coordinator.willDeliverForTesting)
        let deliver = try XCTUnwrap(coordinator.deliverForTesting)
        let scope = vm.automaticSyncConnectionGeneration
        defaults.set("unreadable", forKey: "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations")
        defaults.failEveryMarkerSync = true
        var completions = 0
        _ = await runtime.observe("heart_rate", id: UUID(), scope: scope,
            completion: BackgroundObserverAcknowledgement { completions += 1 })
        XCTAssertEqual(completions, 0)
        let id = UUID()
        let entry = ProcessInfo.processInfo.systemUptime
        let completion = enter(id, entry, BackgroundObserverAcknowledgement { completions += 1 })
        await deliver("heart_rate", id, Date(), entry, false, completion)
        runtime.stopAdmission()
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(ends, 2)
        XCTAssertGreaterThanOrEqual(defaults.attempts, 4)
        XCTAssertTrue(vm.needsObserverRecovery(scope: scope))
        XCTAssertTrue(fixture.readOrder.isEmpty)
    }

    private func checkWatchdogBeforeMainActorAdmission() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let defaults = try XCTUnwrap(DroppedRecoveryDefaults(suiteName: fixture.base.suiteName))
        let application = try await makeIssue63StreamRuntime(
            fixture, eligible: ["heart_rate"], foreground: false, runDefaults: defaults
        )
        let vm = application.viewModel
        let coordinator = HealthKitBackgroundDeliveryCoordinator(healthDataAvailable: { true },
            executeQuery: { _ in }, stopQuery: { _ in }, enableDelivery: { _, done in done(true, nil) },
            disableDelivery: { _ in })
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in {} }, healthDataAvailable: { true }, backgroundDeliveryCoordinator: coordinator
        ))
        vm.installAutomaticSyncRuntime(runtime)
        runtime.prepareForBackgroundLaunch()
        defer { runtime.stopAdmission() }
        let enter = try XCTUnwrap(coordinator.willDeliverForTesting)
        let scope = vm.automaticSyncConnectionGeneration
        let suite = fixture.base.suiteName
        let finished = DispatchSemaphore(value: 0)
        let now = ProcessInfo.processInfo.systemUptime
        let first = enter(UUID(), now - 4.2, BackgroundObserverAcknowledgement {})
        let late = enter(UUID(), now, BackgroundObserverAcknowledgement {
            defer { finished.signal() }
            guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("No defaults") }
            let reopened = BackgroundSyncSettingsStore(userDefaults: defaults)
            XCTAssertTrue(reopened.needsObserverRecovery(scope: scope))
            XCTAssertFalse(reopened.needsObserverRecovery(scope: scope + "-other"))
        })
        // Deliberately prevent MainActor admission until the shared deadline.
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(defaults.attempts, 2, "One burst marker, including the failed first write")
        first.call()
        late.call()
        XCTAssertEqual(finished.wait(timeout: .now()), .timedOut)
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        try vm.automaticSyncSettingsStore.recoverMissedObserver(scope: scope, eligible: ["heart_rate"])
        XCTAssertEqual(try fixture.base.pending(), ["heart_rate": 1])
    }

    private func checkConcurrentObserverAdmissionsShareOnePass() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let live = try LiveUploads(fixture.base)
        fixture.preparedOutbox = live.queue
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = application.viewModel
        vm.directApplicationState = { (false, 15) }
        var deadlines = 0
        var submissions = 0
        var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false })
        platform.scheduleDeadline = { _, _ in deadlines += 1; return Task {} }
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
        vm.installAutomaticSyncRuntime(runtime)
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
        let initial = diagnostics.counter(for: .trigger)?.count ?? 0
        BackgroundRefreshScheduler.simulateColdLaunch()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in submissions += 1 }
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submissions += 1 }
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
        }
        var reads = 0
        live.queue.observeManifestRead = { _ in reads += 1 }
        var completions = [Int](repeating: 0, count: 21)
        fixture.beforePublication = {
            XCTAssertEqual(completions, Array(repeating: 1, count: 21))
            XCTAssertEqual(submissions, 0)
        }
        let tasks = completions.indices.map { index in
            Task { @MainActor in
                _ = await runtime.observe("heart_rate", id: UUID(), scope: live.generation,
                    completion: BackgroundObserverAcknowledgement { completions[index] += 1 })
            }
        }
        for task in tasks { await task.value }
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while vm.automaticSyncOwnerIsActive && ContinuousClock.now < limit { await Task.yield() }
        XCTAssertFalse(vm.automaticSyncOwnerIsActive)
        fixture.beforePublication = nil
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(completions, Array(repeating: 1, count: 21))
        XCTAssertEqual(deadlines, 1)
        XCTAssertEqual((diagnostics.counter(for: .trigger)?.count ?? 0) - initial, 1)
        XCTAssertEqual(try fixture.base.pending()["heart_rate"], 21)
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertLessThanOrEqual(submissions, 1)
        XCTAssertLessThan(reads, 10)
    }

    private func checkProtectedGrantAndInaccessibleReadPreserveTurn() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let types = ["heart_rate", "weight"]
        let application = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let vm = application.viewModel
        let runtime = application.automaticSyncRuntime
        vm.directApplicationState = { (false, 15) }
        var unlocked = false
        vm.protectedDataAvailable = { unlocked }
        var completed = 0
        var attempted = [String]()
        fixture.beforeQuantity = { type in
            attempted.append(type)
            throw HKError(.errorDatabaseInaccessible)
        }
        _ = try fixture.base.admit(types)
        _ = await runtime.observe("heart_rate", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
            completion: BackgroundObserverAcknowledgement { completed += 1 })
        await runtime.handleBackgroundRefresh()
        _ = await runtime.handleDirectProcessing()
        XCTAssertEqual(completed, 1)
        XCTAssertTrue(attempted.isEmpty)
        let store = vm.automaticSyncSettingsStore
        let order = store.automaticSyncTypeCodesInContinuationOrder(types)
        unlocked = true
        _ = await runtime.handleDirectProcessing()
        XCTAssertEqual(attempted, Array(order.prefix(1)))
        XCTAssertEqual(store.automaticSyncTypeCodesInContinuationOrder(types), order)
        XCTAssertEqual(try fixture.base.pending().count, 2)
        fixture.beforeQuantity = nil
        _ = await runtime.handleDirectProcessing()
        XCTAssertEqual(fixture.readOrder.first, order.first)
    }

    private func checkDirectPickup(admissions: Int) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let live = try LiveUploads(base)
        fixture.preparedOutbox = live.queue
        let application = try await makeIssue63StreamRuntime(fixture, foreground: false, realUploads: true)
        let vm = application.viewModel
        vm.observeBackgroundUploads(live.uploader)
        vm.directApplicationState = { (false, 15) }
        _ = try base.admit(["steps"])
        var reads = 0
        var loads = 0
        var measured = false
        live.queue.observeManifestRead = { _ in reads += 1 }
        live.queue.observeSeal = {
            reads = 0
            loads = base.tokenStore.loads
            for _ in 0..<admissions {
                _ = vm.admitAutomaticSyncObserver(typeCode: "steps", diagnosticRunID: UUID())
            }
        }
        defer { live.queue.observeSeal = nil; live.uploader.beforeResume = nil }
        live.uploader.beforeResume = {
            if !measured {
                measured = true
                XCTAssertLessThan(reads, 10)
                XCTAssertLessThan(base.tokenStore.loads - loads, 10)
            }
            throw CancellationError()
        }
        await application.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertTrue(measured)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
    }

    private func checkDirectPickupRejectsRevokedOwner() async throws {
        enum Change: CaseIterable { case binding, reset, revoked, revision }
        for change in Change.allCases {
            let base = try AutomaticStepsFaultFixture()
            defer { base.cleanUp() }
            let live = try LiveUploads(base)
            let item = try live.enqueue("heart_rate")
            var allowed = true
            var crossed = false
            live.uploader.afterEnumeration = {
                await Task.yield()
                crossed = true
                switch change {
                case .binding:
                    try live.settings.save(receiverURLString: live.settings.receiverURLString,
                                           bearerToken: "synthetic-replacement", rotateBindingID: true)
                case .reset: try FileOutbox.beginTerminalResetRequest(directory: live.queue.directoryURL)
                case .revoked: allowed = false
                case .revision:
                    let url = live.queue.directoryURL.appendingPathComponent(".fifo-sequence")
                    try Data(contentsOf: url).write(to: url, options: .atomic)
                }
            }
            defer { live.uploader.afterEnumeration = nil }
            live.uploader.beforeResume = { XCTFail("Stale publication"); throw CancellationError() }
            _ = try? await live.uploader.schedulePendingUploads(
                outbox: live.queue, receiverURL: XCTUnwrap(URL(string: live.settings.receiverURLString)),
                bearerToken: live.settings.loadBearerToken(), receiverGeneration: live.generation,
                receiverBindingID: live.binding, isUploadAllowed: { allowed })
            XCTAssertTrue(crossed)
            XCTAssertTrue(try live.owners.records().isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: item.fileURL.path))
        }
    }
    #endif

    func testObserverSettlementBeforeTrailingReadAndDeadlineRace() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        try await checkDeadlineDuringQuantityRead(locked: false)
        try await checkDeadlineDuringQuantityRead(locked: true)
        try await checkExpiredAdmissionRequestsFallback()
        try await checkWatchdogBeforeMainActorAdmission()
        try await checkConcurrentObserverAdmissionsShareOnePass()
        #endif
        for expires in [false, true] {
            let fixture = try Issue63StreamFixture()
            defer { fixture.base.cleanUp() }
            let app = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate", "weight"], foreground: false)
            let vm = app.viewModel
            let scope = vm.automaticSyncConnectionGeneration
            vm.directApplicationState = { (false, 8) }
            var starts = 0
            var ends = 0
            var retries = 0
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            BackgroundRefreshScheduler.noteRequestConsumed()
            BackgroundRefreshScheduler.submitRefreshForTesting = { _ in retries += 1 }
            defer {
                BackgroundRefreshScheduler.submitRefreshForTesting = nil
                BackgroundRefreshScheduler.noteRequestConsumed()
            }
            #endif
            var completed: [String] = []
            var fire: (@MainActor () -> Void)?
            var now = 100.0
            var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in retries += 1 }, cancelRefresh: {},
                setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in
                    starts += 1
                    return {
                        XCTAssertEqual(completed.sorted(), ["heart_rate", "weight"])
                        ends += 1
                    }
                }, healthDataAvailable: { false })
            let followerAdmission = ObserverGate()
            platform.monotonic = {
                if !completed.isEmpty { return now }
                if starts > 0, (try? fixture.base.pending()["weight"]) != nil { followerAdmission.signal() }
                return now
            }
            platform.scheduleDeadline = { delay, callback in
                XCTAssertEqual(delay, 4.5)
                fire = callback
                return Task {}
            }
            let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
            vm.installAutomaticSyncRuntime(runtime)
            let entered = ObserverGate()
            let release = ObserverGate()
            let following = ObserverGate()
            let resume = ObserverGate()
            let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
            var published = Set<String>()
            fixture.schedule = {
                let new = Set(try queue.pendingItems().map(\.id)).subtracting(published)
                published.formUnion(new)
                return .init(resumed: new)
            }
            fixture.beforeQuantity = { lane in
                if lane == "heart_rate" {
                    entered.signal()
                    await release.wait()
                } else {
                    following.signal()
                    await resume.wait()
                }
            }
            func observe(_ type: String) async {
                let completion = BackgroundObserverAcknowledgement { completed.append(type) }
                await AutomaticSyncObserverEventLifecycle.process(startedAt: Date(), admissionHandler: {
                    await runtime.observe(type, id: UUID(), scope: scope, completion: completion)
                }, eventHandler: { nil }, acknowledge: completion.call, persistDiagnostic: { _, _ in })
            }
            let first = Task { @MainActor in await observe("heart_rate") }
            await entered.wait()
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(try fixture.base.pending(), ["heart_rate": 1])
            XCTAssertTrue(completed.isEmpty)
            let follower = Task { @MainActor in await observe("weight") }
            await followerAdmission.wait()
            if expires {
                now += 7
                fire?()
                XCTAssertEqual(completed.sorted(), ["heart_rate", "weight"], "Expiry must acknowledge inside the handler")
                fire?()
                await first.value
                await follower.value
                XCTAssertEqual(ends, 1)
                XCTAssertEqual(retries, 0)
                XCTAssertEqual(try fixture.base.pending().count, 2)
                release.signal()
            } else {
                release.signal()
                await following.wait()
                await first.value
                XCTAssertEqual(completed, ["heart_rate"])
                XCTAssertEqual(published.count, 1)
                XCTAssertEqual(ends, 0)
                resume.signal()
                await follower.value
            }
            await runtime.cancelAndWait()
            fire?()
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(ends, 1)
            XCTAssertEqual(completed.sorted(), ["heart_rate", "weight"])
            XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
        }
    }

    func testObserverUnavailableInvalidAndStaleAdmission() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let app = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = app.viewModel
        let scope = vm.automaticSyncConnectionGeneration
        var starts = 0
        var retries = 0
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        BackgroundRefreshScheduler.noteRequestConsumed()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in
            retries += 1
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.noteRequestConsumed()
        }
        #endif
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            scheduleRefresh: { _ in retries += 1 }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in starts += 1; return nil }, healthDataAvailable: { false }
        ))
        vm.installAutomaticSyncRuntime(runtime)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.base.suiteName))
        let key = "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations"
        defaults.set("unreadable", forKey: key)
        guard case .complete = await runtime.observe("heart_rate", id: UUID(), scope: scope, completion: BackgroundObserverAcknowledgement {}) else {
            return XCTFail("Failed persistence must not claim admission")
        }
        XCTAssertTrue(vm.automaticSyncSettingsStore.needsObserverRecovery(scope: scope))
        XCTAssertEqual(vm.directProcessingWork, .unavailable)
        defaults.removeObject(forKey: key)
        guard case .continueProcessing = await runtime.observe("heart_rate", id: UUID(), scope: scope, completion: BackgroundObserverAcknowledgement {}) else {
            return XCTFail("Expected durable admission")
        }
        await runtime.cancelAndWait()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(retries, 0)
        let pending = try fixture.base.pending()
        XCTAssertEqual(pending, ["heart_rate": 1])
        _ = await runtime.observe("weight", id: UUID(), scope: scope + "-old", completion: BackgroundObserverAcknowledgement {})
        runtime.stopAdmission()
        _ = await runtime.observe("weight", id: UUID(), scope: scope, completion: BackgroundObserverAcknowledgement {})
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(try fixture.base.pending(), pending)
        XCTAssertTrue(fixture.readOrder.isEmpty)
    }

    func testObserverErrorDuringManifestReadAndStaleDeliveryAfterStop() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let sleep = FaultingSleepManifestStore(
            base: try FileSleepSyncManifestStore(fileURL: base.root.appendingPathComponent("sleep.json")), point: .pendingSave
        )
        fixture.sleepStore = sleep
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = application.viewModel
        let coordinator = HealthKitBackgroundDeliveryCoordinator(healthDataAvailable: { true },
            executeQuery: { _ in }, stopQuery: { _ in }, enableDelivery: { _, done in done(false, nil) }, disableDelivery: { _ in })
        let platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in {} }, healthDataAvailable: { true }, backgroundDeliveryCoordinator: coordinator)
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
        vm.installAutomaticSyncRuntime(runtime)
        let paused = ObserverGate()
        let release = ObserverGate()
        sleep.pauseManifest = { paused.signal(); await release.wait() }
        runtime.activateIfReady(scheduleOutbox: false)
        let deliver = try XCTUnwrap(coordinator.deliverForTesting)
        await paused.wait()
        XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
        let before = try base.pending()["heart_rate"] ?? 0
        var completions = 0
        await deliver("heart_rate", UUID(), Date(), ProcessInfo.processInfo.systemUptime, true,
                      BackgroundObserverAcknowledgement { completions += 1 })
        XCTAssertEqual(completions, 1)
        XCTAssertGreaterThan(try base.pending()["heart_rate"] ?? 0, before)
        release.signal()
        await runtime.waitForForegroundCatchUp()
        runtime.stopAdmission()
        await runtime.cancelAndWait()
        let pending = try base.pending()
        await deliver("weight", UUID(), Date(), ProcessInfo.processInfo.systemUptime, false,
                      BackgroundObserverAcknowledgement { completions += 1 })
        XCTAssertEqual(completions, 2)
        XCTAssertEqual(try base.pending(), pending)
        #endif
    }

    func testObserverFollowerNeverWaitsForForegroundHTTP() async throws {
        for manual in [true, false] {
            let fixture = try Issue63StreamFixture()
            defer { fixture.base.cleanUp() }
            let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: true)
            let vm = application.viewModel
            vm.directApplicationState = { (true, 30) }
            var deadline: (@MainActor () -> Void)?
            var ends = 0
            var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
                beginBackgroundOwner: { _ in { ends += 1 } }, healthDataAvailable: { false })
            platform.scheduleDeadline = { _, fire in deadline = fire; return Task {} }
            let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
            vm.installAutomaticSyncRuntime(runtime)
            let held = HeldFirstProtocolResponse()
            defer { held.release() }
            fixture.base.recorder.setHeldResponseHandler { held.holdFirst($0) }
            _ = try fixture.base.admit(["heart_rate"])
            let owner = Task { @MainActor in
                if manual { await runtime.runManualSync() }
                else { await runtime.runAutomaticSync(reason: .launchCatchUp) }
            }
            await fulfillment(of: [held.held], timeout: 5)
            var completions = 0
            _ = await runtime.observe("weight", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
                                      completion: BackgroundObserverAcknowledgement { completions += 1 })
            XCTAssertEqual(completions, 1)
            deadline?()
            XCTAssertEqual(ends, 0)
            XCTAssertTrue(vm.automaticSyncOwnerIsActive)
            XCTAssertNotNil(try fixture.base.pending()["weight"])
            XCTAssertTrue(held.release())
            await owner.value
            XCTAssertEqual(ends, 1)
            XCTAssertFalse(fixture.base.recorder.acceptedPayloads.isEmpty)
        }
    }

    func testAdmissionFailureAcknowledgesBeforeAnyFallbackLookup() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.pendingForTesting = nil
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
            fixture.base.cleanUp()
        }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false, cold: true)
        let vm = application.viewModel
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.base.suiteName))
        defaults.set("bad", forKey: "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations")
        var events: [String] = []
        var deadline: (@MainActor () -> Void)?
        var expire: AutomaticSyncEngine.CancelOwner?
        var platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { callback in
                expire = callback
                events.append("begin")
                return { events.append("end") }
            }, healthDataAvailable: { false })
        platform.scheduleDeadline = { _, fire in deadline = fire; return Task {} }
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: platform)
        vm.installAutomaticSyncRuntime(runtime)
        BackgroundRefreshScheduler.simulateColdLaunch()
        BackgroundRefreshScheduler.pendingForTesting = { _ in events.append("lookup"); return (nil, false) }
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in events.append("submit") }
        let scope = vm.automaticSyncConnectionGeneration
        _ = await runtime.observe("heart_rate", id: UUID(), scope: scope,
            completion: BackgroundObserverAcknowledgement { events.append("complete") })
        deadline?()
        expire?()
        runtime.stopAdmission()
        XCTAssertEqual(events, ["begin", "complete", "end"])
        XCTAssertTrue(vm.automaticSyncSettingsStore.needsObserverRecovery(scope: scope))
        #endif
    }

    func testObserverPersistsRecoveryAfterFirstSyncFails() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        try await checkUnconfirmedAdmissionWithholdsAcknowledgement()
        let fixture = try Issue63StreamFixture()
        let defaults = try XCTUnwrap(DroppedRecoveryDefaults(suiteName: fixture.base.suiteName))
        let application = try await makeIssue63StreamRuntime(
            fixture, eligible: ["heart_rate"], foreground: false, runDefaults: defaults, cold: true
        )
        application.viewModel.directApplicationState = { (false, 8) }
        let scope = application.viewModel.automaticSyncConnectionGeneration
        let key = "healthBridge.backgroundSync.pendingObserverTypeCodeGenerations"
        defaults.set("unreadable", forKey: key)
        var submissions = 0
        BackgroundRefreshScheduler.noteRequestConsumed()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in submissions += 1 }
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
            fixture.base.cleanUp()
        }
        _ = await application.automaticSyncRuntime.observe("heart_rate", id: UUID(), scope: scope,
            completion: BackgroundObserverAcknowledgement { XCTAssertEqual(defaults.attempts, 2) })
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 0)
        defaults.removeObject(forKey: key)
        let fresh = try XCTUnwrap(UserDefaults(suiteName: fixture.base.suiteName))
        let reopened = BackgroundSyncSettingsStore(userDefaults: fresh)
        XCTAssertTrue(reopened.needsObserverRecovery(scope: scope))
        try reopened.recoverMissedObserver(scope: scope, eligible: ["heart_rate"])
        XCTAssertNotNil(try reopened.loadPendingObserverTypeCodeGenerations()["heart_rate"])
        #endif
    }

    func testGrantsFinishWithOtherColdLookupStillSuspended() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        for (refresh, cancel) in [(true, true), (false, true), (true, false), (false, false)] {
            let fixture = try Issue63StreamFixture()
            let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false, cold: true)
            let vm = application.viewModel
            vm.directApplicationState = { (false, 15) }
            let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
                cancelRefresh: {}, setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
            ))
            vm.installAutomaticSyncRuntime(runtime)
            let held = ObserverGate()
            let release = ObserverGate()
            var suspended = false
            BackgroundRefreshScheduler.simulateColdLaunch()
            BackgroundRefreshScheduler.pendingForTesting = { identifier in
                if identifier.hasSuffix(".direct-processing") == refresh && !suspended {
                    suspended = true
                    held.signal()
                    await release.wait()
                }
                return (nil, false)
            }
            BackgroundRefreshScheduler.submitRefreshForTesting = { _ in }
            BackgroundRefreshScheduler.submitProcessingForTesting = { _ in }
            defer {
                BackgroundRefreshScheduler.pendingForTesting = nil
                BackgroundRefreshScheduler.submitRefreshForTesting = nil
                BackgroundRefreshScheduler.submitProcessingForTesting = nil
                BackgroundRefreshScheduler.simulateColdLaunch()
                fixture.base.cleanUp()
            }
            _ = await runtime.observe("heart_rate", id: UUID(), scope: vm.automaticSyncConnectionGeneration,
                                      completion: BackgroundObserverAcknowledgement {})
            BackgroundRefreshScheduler.scheduleNextRefreshIfNeeded(viewModel: vm)
            await held.wait()
            let finished = expectation(description: "Grant returns before the unrelated lookup")
            let grant = Task { @MainActor in
                if refresh { await runtime.handleBackgroundRefresh() }
                else { _ = await runtime.handleDirectProcessing() }
                finished.fulfill()
            }
            if cancel { grant.cancel() }
            await fulfillment(of: [finished], timeout: 5)
            release.signal()
            await grant.value
            await BackgroundRefreshScheduler.finishSubmissions()
        }
        #endif
    }

    func testCurrentObserverSurvivesStoragePreparation() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false, cold: true)
        let vm = application.viewModel
        let scope = vm.automaticSyncConnectionGeneration
        XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
        XCTAssertTrue(vm.automaticSyncObserverIsCurrent(expectedConnectionGeneration: scope))
        XCTAssertFalse(vm.automaticSyncObserverIsCurrent(expectedConnectionGeneration: scope + "-old"))
        _ = await application.automaticSyncRuntime.observe("heart_rate", id: UUID(), scope: scope, completion: BackgroundObserverAcknowledgement {})
        XCTAssertEqual(try fixture.base.pending(), ["heart_rate": 1])
        XCTAssertTrue(fixture.readOrder.isEmpty)
        await application.automaticSyncRuntime.cancelAndWait()
    }

    func testHoldKeepsOtherLaneDeadlineThroughEarlyGrants() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            BackgroundRefreshScheduler.noteRequestConsumed()
            fixture.base.cleanUp()
        }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = application.viewModel
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        vm.directRetryNow = { now }
        let live = try LiveUploads(fixture.base)
        let rejected = try live.enqueue("weight")
        try live.queue.recordDirectFailure(itemID: rejected.id, generation: live.generation, status: 422, now: now)
        _ = try fixture.base.admit(["heart_rate"])
        for _ in 0..<2 { vm.automaticSyncSettingsStore.noteReadFailure(for: ["heart_rate"], now: now) }
        let snapshot = vm.directProcessingSnapshot()
        XCTAssertEqual(snapshot.work, .pending)
        XCTAssertEqual(snapshot.nextDue, now.addingTimeInterval(300))
        XCTAssertFalse(snapshot.needsNetwork)
        var submits = 0
        var refreshes = 0
        BackgroundRefreshScheduler.submitProcessingForTesting = {
            XCTAssertFalse($0.requiresNetworkConnectivity)
            submits += 1
        }
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in
            refreshes += 1
        }
        BackgroundRefreshScheduler.noteRequestConsumed()
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            cancelRefresh: {}, setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
        ))
        vm.installAutomaticSyncRuntime(runtime)
        _ = await runtime.handleDirectProcessing()
        await runtime.handleBackgroundRefresh()
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submits, 1)
        XCTAssertEqual(refreshes, 0)
        XCTAssertTrue(fixture.readOrder.isEmpty)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
        #endif
    }

    func testWarmProcessingRevalidatesLegacySleepEvidenceWithoutFiles() async throws {
        let fixture = try DirectSleepPreparationFixture()
        defer { fixture.cleanUp() }
        let runtime = try await makeIssue96CodecRuntime(fixture, store: fixture.sleep)
        let vm = runtime.viewModel
        let (item, pending) = try Self.stageSleepForConnectionTransition(
            settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
            previous: fixture.initialManifest, generations: fixture.generations
        )
        _ = try fixture.outbox.recordDirectUploadAccepted(itemID: item.id, receiverIdentity: pending.receiverBindingID)
        try fixture.sleep.saveManifest(pending.manifest)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(vm.directProcessingSnapshot().work, .pending)
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertNil(try fixture.sleep.loadPendingTransition())
        XCTAssertNil(try fixture.outbox.acceptedFinalizationHold())
        XCTAssertTrue(fixture.recorder.payloads.isEmpty)
    }

    func testHandoffStageRequiresExactResumedMembership() async throws {
        let fixture = try Issue63StreamFixture()
        let key = AutomaticSyncDiagnosticStore.timingPreference
        let old = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            UserDefaults.standard.set(old, forKey: key)
            fixture.base.cleanUp()
        }
        let types = ["heart_rate", "weight"]
        let application = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let diagnostics = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
        application.viewModel.directApplicationState = { (false, 15) }
        _ = try fixture.base.admit(types)
        let publishing = ObserverGate()
        let release = ObserverGate()
        fixture.beforePublication = { publishing.signal(); await release.wait() }
        var owned = Set<String>()
        fixture.schedule = {
            let items = try queue.pendingItems()
            guard let head = items.first else { return .init() }
            if owned.insert(head.id).inserted { return .init(resumed: [head.id]) }
            return .init(failures: [try XCTUnwrap(items.last?.id): CocoaError(.fileWriteUnknown)])
        }
        let run = Task { await application.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh) }
        await publishing.wait()
        XCTAssertEqual(diagnostics.measurement(.seal, type: "heart_rate")?.count, 1)
        XCTAssertNil(diagnostics.measurement(.handoff, type: "heart_rate"))
        release.signal()
        await run.value
        XCTAssertEqual(try queue.pendingItems().count, 2)
        let seal = try XCTUnwrap(diagnostics.measurement(.seal, type: "heart_rate"))
        let handoff = try XCTUnwrap(diagnostics.measurement(.handoff, type: "heart_rate"))
        XCTAssertLessThanOrEqual(seal.latest, handoff.latest)
        XCTAssertEqual(seal.count, 1)
        XCTAssertEqual(handoff.count, 1)
        XCTAssertEqual(diagnostics.measurement(.seal, type: "weight")?.count, 1)
        XCTAssertNil(diagnostics.measurement(.handoff, type: "weight"))
    }

    func testForegroundOwnerSurvivesWhenAssertionIsDenied() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let application = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: true)
        let vm = application.viewModel
        vm.directApplicationState = { (true, 8) }
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
            beginBackgroundOwner: { _ in nil }, healthDataAvailable: { false }
        ))
        vm.installAutomaticSyncRuntime(runtime)
        _ = try fixture.base.admit(["heart_rate"])
        await runtime.runAutomaticSync(reason: .launchCatchUp)
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertEqual(fixture.base.recorder.payloads.count, 1)
    }

    func testDirtyGrantBackoffAndRefreshEntryRearm() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let app = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = app.viewModel
        vm.directApplicationState = { (false, 15) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        vm.directRetryNow = { now }
        var events: [String] = []
        let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(
            scheduleRefresh: { _ in events.append("submit") }, cancelRefresh: {}, consumeRefresh: { events.append("consume") },
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
        ))
        vm.installAutomaticSyncRuntime(runtime)
        let store = vm.automaticSyncSettingsStore
        _ = try fixture.base.admit(["heart_rate"])
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        var scheduled: [Date] = []
        BackgroundRefreshScheduler.noteRequestConsumed()
        BackgroundRefreshScheduler.submitRefreshForTesting = { request in
            if let date = request.earliestBeginDate { scheduled.append(date) }
        }
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.noteRequestConsumed()
        }
        for offset in [0.0, 10.0] {
            BackgroundRefreshScheduler.scheduleNextRefreshIfNeeded(viewModel: vm, now: now.addingTimeInterval(offset))
            await BackgroundRefreshScheduler.finishSubmissions()
        }
        XCTAssertEqual(scheduled, [now.addingTimeInterval(HealthBridgeBackgroundSync.defaultMinimumInterval)])
        #endif
        for _ in 0..<2 { store.noteReadFailure(for: ["heart_rate"], now: now) }
        XCTAssertEqual(vm.directProcessingSnapshot().nextDue, now.addingTimeInterval(300))
        _ = await runtime.handleDirectProcessing()
        XCTAssertTrue(fixture.readOrder.isEmpty)
        now.addTimeInterval(300)
        events.removeAll()
        fixture.beforeQuantity = { _ in events.append("read") }
        await runtime.handleBackgroundRefresh()
        XCTAssertEqual(Array(events.prefix(2)), ["consume", "submit"])
        XCTAssertEqual(events.filter { $0 == "read" }.count, 1)
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
    }

    func testDirtyOnlyGrantReopensAndReadsWithoutNetwork() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.noteRequestConsumed()
            fixture.base.cleanUp()
        }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false)
        let vm = runtime.viewModel
        vm.directApplicationState = { (false, 8) }
        _ = try fixture.base.admit(["heart_rate"])
        XCTAssertEqual(vm.directProcessingWork, .pending)
        var refreshes = 0
        BackgroundRefreshScheduler.noteRequestConsumed()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in refreshes += 1 }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: vm)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(refreshes, 1)
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertEqual(fixture.readOrder, ["heart_rate"])
        XCTAssertEqual(try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox")).pendingItems().count, 1)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
        #endif
    }

    func testLimitedBudgetStopsBeforeRotatingNextLane() async throws {
        for chunks in [true, false] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let types = ["heart_rate", "weight"]
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
            let vm = runtime.viewModel
            var time = 30.0
            vm.directApplicationState = { (false, time) }
            let pending = try base.admit(types)
            let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
            fixture.quantityCount = chunks ? 3501 : 1
            fixture.beforeQuantity = { type in
                if type == "heart_rate", !chunks { time = 0 }
            }
            var started = Set<String>()
            fixture.schedule = {
                let ids = Set(try queue.pendingItems().prefix(1).map(\.id)).subtracting(started)
                started.formUnion(ids)
                return .init(resumed: ids)
            }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(fixture.readOrder, ["heart_rate"])
            XCTAssertEqual(try queue.pendingItems().count, chunks ? 8 : 1)
            XCTAssertEqual(started.count, 1)
            XCTAssertEqual(try base.pending(), pending)
            try acceptDirectFiles(base, in: queue)
            fixture.quantityCount = 1
            time = 30
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertEqual(fixture.readOrder, types)
        }
    }

    func testNutritionOnlyLimitedWakeUsesFreshSupportWithBudget() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let type = "dietary_protein"
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
        let pending = try base.admit([type])
        let vm = runtime.viewModel
        vm.directApplicationState = { (false, 0) }
        for _ in 0..<3 { await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh) }
        XCTAssertEqual(base.recorder.capabilityRequestCount, 0)
        XCTAssertEqual(try base.pending(), pending)
        vm.directApplicationState = { (false, 30) }
        base.recorder.setCapabilitySupport(false)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(base.recorder.capabilityRequestCount, 1)
        XCTAssertTrue(fixture.readOrder.isEmpty)
        base.recorder.setCapabilitySupport(true)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(base.recorder.capabilityRequestCount, 2)
        XCTAssertEqual(fixture.readOrder, [type])
        XCTAssertEqual(try base.pending(), pending)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        XCTAssertEqual(try queue.pendingItems().count, 1)
        try acceptDirectFiles(base, in: queue)
        XCTAssertTrue(try base.pending().isEmpty)
    }

    func testBackgroundReadsAreDurableBeforeNextQuery() async throws {
        for (prefix, cancel) in [(["heart_rate", "heart_rate_variability_sdnn"], true),
                                 (["steps", "heart_rate"], true), (["heart_rate"], false)] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let types = prefix + ["weight"]
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
            let vm = runtime.viewModel
            let directory = base.root.appendingPathComponent("outbox")
            let store = vm.automaticSyncSettingsStore
            for type in types { try store.markPendingObserverTypeCodes([type]) }
            let generations = try base.pending()
            var owned = Set<String>()
            fixture.schedule = {
                let ids = Set(try FileOutbox(directory: directory).pendingItems().map(\.id))
                let new = ids.subtracting(owned)
                owned.formUnion(new)
                return .init(resumed: new)
            }
            let entered = expectation(description: "Next lane suspended")
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            fixture.beforeQuantity = { type in
                guard type == "weight" else { return }
                entered.fulfill()
                await barrier.wait()
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                throw AutomaticStepsFaultFixture.ReadFailure.injected
            }
            let pass = Task { await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types)) }
            await fulfillment(of: [entered], timeout: 3)
            defer { barrier.release() }
            let files = try FileOutbox(directory: directory).pendingItems()
            let lanes = try files.flatMap {
                try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: $0.fileURL)).healthTypes.map(\.typeCode)
            }
            XCTAssertEqual(Set(lanes), Set(prefix))
            XCTAssertEqual(Set(files.map(\.id)), owned)
            let holds = try FileOutbox(directory: directory).pendingCursorCheckpoints()
            XCTAssertGreaterThanOrEqual(holds.count, prefix.count)
            for checkpoint in holds {
                XCTAssertFalse(try base.stepCursor(kind: checkpoint.cursorKind) == checkpoint.cursorValue)
            }
            barrier.release()
            await pass.value
            XCTAssertEqual(try FileOutbox(directory: directory).pendingItems(), files)
            XCTAssertEqual(try base.pending(), generations)
            XCTAssertEqual(try base.stepCursor(), base.previousAnchor)
            XCTAssertTrue(base.recorder.payloads.isEmpty)
        }
    }

    func testBackgroundSingleLaneControlsRequireAcceptance() async throws {
        for type in ["heart_rate", "heart_rate_variability_sdnn", "energy", "basal_energy",
                     "distance_walking_running", "sleep_analysis", "steps", "workout"] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [type], foreground: false)
            let vm = runtime.viewModel
            let generations = try base.admit([type])
            let directory = base.root.appendingPathComponent("outbox")
            var owned: String?
            fixture.schedule = {
                guard owned == nil, let head = try FileOutbox(directory: directory).pendingItems().first else { return .init() }
                owned = head.id
                return .init(resumed: [head.id])
            }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: type))
            let reopened = try FileOutbox(directory: directory)
            let head = try XCTUnwrap(reopened.pendingItems().first, "\(type) \(vm.statusMessage)")
            XCTAssertEqual(owned, head.id, type)
            XCTAssertTrue(base.recorder.payloads.isEmpty, type)
            XCTAssertEqual(try base.pending(), generations, type)
            XCTAssertEqual(try base.stepCursor(), base.previousAnchor)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
            let settings = base.makeSettingsStore(defaults: defaults)
            let descriptor = DirectUploadCompletionDescriptor(itemID: head.id,
                receiverGeneration: settings.receiverSettingsGenerationToken, receiverBindingID: base.receiverBindingID)
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: reopened, cursorStore: try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json")),
                proofStore: CoreLaneUploadProofStore(userDefaults: defaults), pendingGenerationStore: vm.automaticSyncSettingsStore
            )
            let payload = try Data(contentsOf: head.fileURL)
            for status in [500, 202] {
                let outcome = try await DirectUploadFinalizer.finishForSync(
                    descriptor: descriptor, completion: BatchResponseFixture.completion(status: status, posted: payload),
                    currentReceiverGeneration: descriptor.receiverGeneration, currentReceiverBindingID: base.receiverBindingID,
                    validate: {}, recoverSleepBaseline: { _, _ in XCTFail() }, retire: { _, _ in
                        try await finalizer.recordDirectReceiverAcceptanceForSync(
                            descriptor: descriptor, sleepStore: FileSleepSyncManifestStore(fileURL: base.root.appendingPathComponent("sleep.json")),
                            validate: {}
                        )
                    }
                )
                XCTAssertEqual(outcome, status == 202 ? .retired : .retained, type)
                XCTAssertEqual(try reopened.pendingItem(id: head.id) == nil, status == 202, type)
                let owesDaily = HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(type)
                XCTAssertEqual(try base.pending(), status == 202 && !owesDaily ? [:] : generations, type)
            }
        }
    }

    func testBackgroundHandoffPrecedesNextReadAtEveryBudget() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        for admissions in [0, 21] { try await checkDirectPickup(admissions: admissions) }
        #endif
        for remaining in [30.0, 8, 3.1, 3, 2, 0, -1] {
            let fixture = try Issue63StreamFixture()
            let base = fixture.base
            defer { base.cleanUp() }
            let types = ["heart_rate", "weight"]
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: false)
            let vm = runtime.viewModel
            let transition = remaining < 0
            vm.directApplicationState = { (transition, transition ? 30 : remaining) }
            _ = try base.admit(types)
            let directory = base.root.appendingPathComponent("outbox")
            var owned = Set<String>()
            fixture.schedule = {
                let files = try FileOutbox(directory: directory).pendingItems()
                let added = Set(files.map(\.id)).subtracting(owned)
                owned.formUnion(added)
                return .init(resumed: added)
            }
            fixture.beforeQuantity = { type in
                guard type == "weight" else { return }
                if transition {
                    XCTAssertTrue(try FileOutbox(directory: directory).pendingItems().isEmpty)
                    vm.noteSceneLeftActive()
                    XCTAssertEqual(try FileOutbox(directory: directory).pendingItems().count, 1)
                } else {
                    XCTAssertEqual(owned.count, 1, "\(remaining)")
                }
            }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: transition ? .launchCatchUp : .observerBatch(typeCodes: types))
            XCTAssertEqual(owned.count, remaining == 0 ? 0 : 2, "\(remaining)")
            if remaining == 0 { XCTAssertEqual(try base.pending().count, 2) }
            XCTAssertTrue(base.recorder.payloads.isEmpty)
            fixture.beforeQuantity = nil
        }
    }

    func testResetCancelsHeldInlineTransferBeforeDiagnosticReplacementFinishes() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        defaults.set(true, forKey: AutomaticSyncDiagnosticStore.timingPreference)
        let files = DiagnosticFiles()
        let store = AutomaticSyncDiagnosticStore(
            fileURL: base.root.appendingPathComponent("diagnostics.json"), fileManager: files, preferences: defaults
        )
        let runtime = try await makeIssue63StreamRuntime(
            fixture, eligible: ["heart_rate"], foreground: false, diagnostics: store
        )
        let started = expectation(description: "Inline launch upload held")
        base.recorder.setHeldResponseHandler { _ in started.fulfill(); return true }
        _ = try base.admit(["heart_rate"])
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        let pass = Task { await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp) }
        defer { pass.cancel(); files.release.signal() }
        await fulfillment(of: [started], timeout: 5)
        _ = await store.loadPresentation(timings: true)
        let item = try XCTUnwrap(queue.pendingItems().first)
        let id = try XCTUnwrap(UUID(uuidString: String(item.id.suffix(36))))
        XCTAssertTrue(store.latestRecord?.causalChain?.lanes.contains { $0.pendingItems.contains(id) } == true)
        let prior = try Data(contentsOf: store.fileURL)
        files.stallReplacement = true
        store.measure(.grant, types: ["heart_rate"], now: Date())
        await fulfillment(of: [files.entered], timeout: 5)
        let replacement = try Data(contentsOf: store.fileURL)
        XCTAssertNotEqual(replacement, prior)
        let writes = files.counts.writes

        await runtime.viewModel.clearPendingOutbox()
        let next = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
        runtime.automaticSyncRuntime.stopAdmission()
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertTrue(base.recorder.acceptedPayloads.isEmpty)
        XCTAssertEqual(files.counts.writes, writes)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), replacement)
        files.release.signal()
        await pass.value
        await runtime.automaticSyncRuntime.cancelAndWait()
        await next?()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        _ = await store.loadPresentation(timings: true)
        XCTAssertFalse(store.history.contains { record in
            record.causalChain?.lanes.contains { $0.pendingItems.contains(id) && $0.timing?.stage == .callback } == true
        })
    }

    func testLeavingForegroundJoinsFrozenInlineTransferBeforeHandoff() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        let started = expectation(description: "Active inline request held")
        let deadlineStarted = expectation(description: "Inline request has a deadline")
        let (stream, stop) = AsyncStream<Void>.makeStream()
        defer { stop.finish() }
        let stopped = BootstrapInvocationRecorder()
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["heart_rate"], foreground: false) { deadline in
            defer { stopped.recordInvocation() }
            XCTAssertLessThanOrEqual(deadline, ContinuousClock.now.advanced(by: .seconds(25)))
            deadlineStarted.fulfill()
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
        base.recorder.setHeldResponseHandler { _ in started.fulfill(); return true }
        let generations = try base.admit(["heart_rate"])
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        var handedOff: [String] = []
        fixture.schedule = {
            XCTAssertEqual(stopped.invocationCount, 1, "Join inline cancellation before resuming a file task")
            let id = try XCTUnwrap(queue.pendingItems().first).id
            handedOff.append(id)
            return .init(resumed: [id])
        }
        let pass = Task { await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp) }
        await fulfillment(of: [started, deadlineStarted], timeout: 3)
        XCTAssertTrue(handedOff.isEmpty)
        runtime.noteSceneLeftActive()
        await pass.value
        let head = try XCTUnwrap(queue.pendingItems().first)
        XCTAssertEqual(handedOff, [head.id])
        XCTAssertEqual(try base.pending(), generations)
        XCTAssertEqual(base.recorder.payloads.count, 1)
        XCTAssertTrue(base.recorder.acceptedPayloads.isEmpty)
    }

    private func exerciseInactiveQuantityFences() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let types = ["distance_cycling", "distance_downhill_snow_sports", "distance_swimming", "hydration",
                     "inhaler_usage", "nike_fuel", "number_of_alcoholic_beverages", "number_of_times_fallen",
                     "push_count", "swimming_stroke_count"]
        fixture.inactiveTypes = Set(types)
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        _ = try fixture.base.admit(types)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        XCTAssertEqual(fixture.quantityReads, types.count)
        XCTAssertTrue(fixture.inactiveReads.isEmpty)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        try runtime.viewModel.automaticSyncSettingsStore.markPendingObserverTypeCodes(["hydration"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "hydration"))
        XCTAssertEqual(fixture.quantityReads, types.count + 1)
        XCTAssertTrue(fixture.inactiveReads.isEmpty)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    private func exercisePackedChangesAndTimeout() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let types = ["heart_rate", "weight", "respiratory_rate", "hydration", "distance_cycling",
                     "distance_swimming", "inhaler_usage", "nike_fuel", "push_count", "swimming_stroke_count"]
        fixture.inactiveTypes = Set(types.dropFirst(3))
        let (starts, events) = AsyncStream<Void>.makeStream()
        defer { events.finish() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        let generations = try fixture.base.admit(types)
        let directory = fixture.base.root.appendingPathComponent("outbox")
        fixture.base.recorder.setResponseStatusCode(500)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        let queue = try FileOutbox(directory: directory)
        let files = try queue.pendingItems()
        XCTAssertEqual(files.count, 1)
        let payloads = try files.map { try Data(contentsOf: $0.fileURL) }
        let batches = try payloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(batches.map { $0.healthTypes.count }.sorted(), [3])
        let changed = payloads[try XCTUnwrap(batches.firstIndex { !$0.samples.isEmpty })]
        XCTAssertEqual(fixture.base.recorder.payloads.first, changed)
        XCTAssertEqual(Set(fixture.base.recorder.payloads), Set(payloads))
        let holds = try queue.pendingCursorCheckpoints()
        XCTAssertGreaterThanOrEqual(holds.count, 3)
        XCTAssertEqual(try fixture.base.pending(), generations.filter { !fixture.inactiveTypes.contains($0.key) })
        fixture.base.recorder.setResponseStatusCode(202)
        await runtime.automaticSyncRuntime.cancelAndWait()
        let timeout = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true) { _ in
            var iterator = starts.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
        fixture.base.recorder.setHeldResponseHandler { _ in events.yield(()); return true }
        timeout.viewModel.directRetryNow = { Date().addingTimeInterval(60) }
        await timeout.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(fixture.base.recorder.payloads.count, 2)
        XCTAssertEqual(try XCTUnwrap(fixture.base.recorder.payloads.last), changed)
        let reopened = try FileOutbox(directory: directory)
        XCTAssertEqual(try reopened.pendingCursorCheckpoints(), holds)
        XCTAssertEqual(try reopened.pendingItems().map { try Data(contentsOf: $0.fileURL) }, payloads)
        XCTAssertEqual(try fixture.base.pending(), generations.filter { !fixture.inactiveTypes.contains($0.key) })
        fixture.base.recorder.setHeldResponseHandler { _ in false }
        await timeout.automaticSyncRuntime.cancelAndWait()
        let settings = fixture.base.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: fixture.base.suiteName)))
        let original = settings.receiverSettingsGenerationToken
        XCTAssertNotEqual(try settings.invalidateReceiverSettingsGeneration(expectedGeneration: original), original)
        XCTAssertEqual(settings.receiverBindingID, fixture.base.receiverBindingID)
        let retry = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        let finished = await retry.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertTrue(finished)
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads, payloads)
        XCTAssertTrue(try reopened.pendingItems().isEmpty)
        XCTAssertTrue(try reopened.pendingCursorCheckpoints().isEmpty)
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        await retry.automaticSyncRuntime.cancelAndWait()
    }

    func testProcessingGrantSettlesWithCoalescedManualOpportunity() async throws {
        for succeeds in [true, false] {
            let fixture = try NutritionFixture()
            defer { fixture.cleanup() }
            let store = BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
            try store.setEnabledDurably(true)
            CompanionHealthPermissionRequestStore(userDefaults: fixture.defaults).recordCompletedRequest(
                runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes)
            )
            fixture.values = [:]
            let anchor = fixture.anchor
            let vm = try await fixture.makeViewModel(
                backgroundSyncStore: store, eligibleTypeCodes: [],
                readAnchoredStepChanges: { _, start, now in
                    .init(stepSamples: [], deletedStepSamples: [], anchorCursorValue: anchor, windowStart: start ?? now, windowEnd: now)
                },
                readAnchoredWorkoutChanges: { _, start, now in
                    .init(workouts: [], deletedWorkouts: [], anchorCursorValue: anchor, windowStart: start ?? now, windowEnd: now)
                },
                readWorkoutHistory: { _, _ in [] },
                readAnchoredSleepChanges: { _, _, now in
                    .init(addedSamples: [], deletedSamples: [], anchorCursorValue: anchor, receivedAt: now)
                }
            )
            let runtime = AutomaticSyncRuntime(viewModel: vm, platform: .init(beginBackgroundOwner: { _ in {} }))
            let item = try fixture.enqueueMixed()
            fixture.receiver.status = 500
            let first = NutritionCodecProbe(blocking: true)
            defer { first.release() }
            fixture.receiver.responseProbe = first
            let owner = Task { await runtime.runAutomaticSync(reason: .launchCatchUp) }
            await fulfillment(of: [first.entered], timeout: 30)
            fixture.receiver.status = succeeds ? 202 : 500

            // Join the held owner in order on the main actor. The manual
            // opportunity is already trailing when processing attaches.
            let grant = Task { @MainActor in
                Task { @MainActor in first.release() }
                return await runtime.handleDirectProcessing()
            }
            await runtime.runAutomaticSync(reason: .manualSync)
            let result = await grant.value
            await owner.value
            XCTAssertFalse(first.watchdogExpired)
            XCTAssertEqual(fixture.receiver.routes.filter { $0 == "GET /health" }.count, 1)
            XCTAssertEqual(try fixture.outbox.pendingItem(id: item.id) == nil, succeeds)
            XCTAssertEqual(result, succeeds, vm.statusMessage)
        }
    }

    func testDirectProcessingKeepsSettledDrainWhenTrailingObserverExpires() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let payload = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        _ = try queue.enqueue(payload, receiverIdentity: fixture.base.receiverBindingID)
        let first = expectation(description: "Processing upload in flight")
        let responses = ResponseBarrier()
        defer { responses.release() }
        fixture.base.recorder.setHeldResponseHandler { resume in
            guard responses.hold(resume) else { return false }
            first.fulfill()
            return true
        }
        let processing = Task { await runtime.automaticSyncRuntime.handleDirectProcessing() }
        await fulfillment(of: [first], timeout: 30)
        let trailing = try queue.enqueue(payload, receiverIdentity: fixture.base.receiverBindingID)
        fixture.base.recorder.setHeldResponseHandler { _ in
            processing.cancel()
            // A settled grant cannot expire the successor. Expire that
            // observer's owner explicitly while its POST is still blocked.
            Task { @MainActor in await runtime.automaticSyncRuntime.cancelAndWait() }
            return true
        }
        // The observer joins this owner before the main actor releases its first POST.
        Task { @MainActor in responses.release() }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        let result = await processing.value
        XCTAssertTrue(result)
        XCTAssertTrue(processing.isCancelled)
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads, [payload])
        XCTAssertEqual(try queue.pendingItems(), [trailing])
        XCTAssertEqual(runtime.viewModel.automaticSyncSettingsStore.lastRun?.outcome, .interrupted)
    }

    func testDirectProcessingRecoversPackedACKWithoutResendingAfterAnchorSaveFailure() async throws {
        let fixture = try Issue63StreamFixture()
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        defer {
            fixture.base.cleanUp()
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        }
        var submitted = 0
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submitted += 1 }
        let types = ["heart_rate", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        _ = try fixture.base.admit(types)
        let cursors = fixture.base.root.appendingPathComponent("cursors.json")
        let backup = fixture.base.root.appendingPathComponent("cursors.backup")
        fixture.base.recorder.setBeforeResponse { _, _ in
            try FileManager.default.moveItem(at: cursors, to: backup)
            try FileManager.default.createDirectory(at: cursors, withIntermediateDirectories: false)
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertEqual(try queue.pendingCursorCheckpoints().count, 2)
        XCTAssertTrue(runtime.viewModel.hasQueuedDirectUploads)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submitted, 1)
        try FileManager.default.removeItem(at: cursors)
        try FileManager.default.moveItem(at: backup, to: cursors)
        let recovered = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertTrue(recovered)
        XCTAssertFalse(runtime.viewModel.hasQueuedDirectUploads)
        XCTAssertTrue(try queue.pendingCursorCheckpoints().isEmpty)
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        XCTAssertEqual(fixture.base.recorder.payloads.count, 1)
        #endif
    }

    func testDirectProcessingReportsRejectedStartMarkerAndRearms() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.base.cleanUp()
        }
        let defaults = try XCTUnwrap(RejectingStartMarkerDefaults(suiteName: fixture.base.suiteName))
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true, runDefaults: defaults)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let item = try queue.enqueue(HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make()),
                                     receiverIdentity: fixture.base.receiverBindingID)
        var scheduled = 0
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in scheduled += 1 }
        defaults.reject = true
        let succeeded = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertFalse(succeeded)
        XCTAssertTrue(runtime.viewModel.hasTransientPrivateStorageFailure)
        XCTAssertFalse(runtime.viewModel.statusIsError)
        XCTAssertEqual(fixture.base.recorder.invocationCount, 0)
        XCTAssertEqual(try queue.pendingItems(), [item])
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(scheduled, 1)
        #endif
    }

    func testLockedConnectionRearmsOneRevalidationUntilStorageUnlocks() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.base.cleanUp()
        }
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let item = try queue.enqueue(bytes, receiverIdentity: fixture.base.receiverBindingID)
        var submissions = 0
        BackgroundRefreshScheduler.submitProcessingForTesting = { request in
            XCTAssertNotNil(request.earliestBeginDate)
            submissions += 1
        }
        fixture.base.pairingPendingStore.locked = true
        fixture.base.tokenStore.locked = true
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true, cold: true)
        let locked = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertFalse(locked)
        let snapshot = runtime.viewModel.directProcessingSnapshot()
        XCTAssertEqual(snapshot.work, .unavailable)
        XCTAssertNil(snapshot.generation)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertTrue(fixture.base.recorder.payloads.isEmpty)
        XCTAssertEqual(try queue.pendingItems(), [item])
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: runtime.viewModel)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
        fixture.base.tokenStore.locked = false
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .unavailable)
        fixture.base.pairingPendingStore.locked = false
        let recovered = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertTrue(recovered)
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads, [bytes])
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
        #endif
    }

    func testUnknownCapabilityRearmsAndRecoversRemainderBehindRejectedWorkout() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.base.cleanUp()
        }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let binding = fixture.base.receiverBindingID
        let source = HealthBridgeAppleHealthSource.phone
        _ = try queue.enqueue(NutritionOrderingTests.workoutBatch(energy: 10, includesNutrition: true, source: source),
                              receiverIdentity: binding)
        let newer = try NutritionOrderingTests.workoutBatch(energy: 20, includesNutrition: false, source: source)
        let workout = try queue.enqueue(newer, receiverIdentity: binding)
        let recorder = fixture.base.recorder
        recorder.timeOutNextCapability()
        recorder.setHeldResponseHandler(forPayload: newer) { [weak recorder] _ in
            recorder?.setResponseStatusCode(422)
            return false
        }
        var submissions = 0
        BackgroundRefreshScheduler.submitProcessingForTesting = { request in
            XCTAssertNotNil(request.earliestBeginDate)
            submissions += 1
        }
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertEqual(recorder.capabilityRequestCount, 1)
        XCTAssertEqual(recorder.acceptedPayloads.count, 1)
        XCTAssertEqual(recorder.payloads.last, newer)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .pending)
        recorder.setResponseStatusCode(202)
        recorder.setCapabilitySupport(true)
        _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertEqual(recorder.capabilityRequestCount, 2)
        let batches = try recorder.acceptedPayloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(batches.flatMap(\.workouts).map(\.energyKcal), [10])
        XCTAssertEqual(batches.flatMap(\.samples).map(\.typeCode), ["dietary_protein"])
        XCTAssertEqual(try queue.pendingItems(), [workout])
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .held(.rejected))
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
        #endif
    }

    private func checkOversizedStepsHeadDrainsIndependentWorkout(_ row: AppTestRow) async throws {
        let fixture = try Issue63StreamFixture()
        row.onCleanup { fixture.base.cleanUp() }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true)
        row.joinOnCleanup(runtime)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let binding = fixture.base.receiverBindingID
        let generation = runtime.viewModel.automaticSyncConnectionGeneration
        let now = Date()
        let raw = StepCountSyncBatchFactory.makeAnchoredStepBatch(
            stepSamples: [.init(uuid: UUID(), start: now, end: now, count: 1,
                                provenance: .init(sourceName: String(repeating: "x", count: 5_000_000)))],
            deletedStepSamples: [], anchorCursorValue: fixture.base.currentAnchor,
            windowStart: now, windowEnd: now
        )
        let head = try XCTUnwrap(queue.enqueueSequence(
            [Data([1])], receiverIdentity: binding,
            cursorCheckpoint: .init(receiverIdentity: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                                    cursorKind: StepCountSyncBatchFactory.anchoredCursorKind,
                                    cursorValue: fixture.base.currentAnchor)
        ).first)
        try HealthBridgeBatchEncoder().encode(raw).write(to: head.fileURL, options: .atomic)
        let workout = try NutritionOrderingTests.workoutBatch(
            energy: 20, includesNutrition: false, source: HealthBridgeAppleHealthSource.phone
        )
        let ledger = try DirectUploadLedger(
            batches: [JSONDecoder().decode(HealthBridgeBatchV1.self, from: workout)],
            generation: generation, generations: [:], checkpoints: []
        )
        _ = try queue.enqueueSequence([workout], receiverIdentity: binding, direct: ledger)
        for _ in 0..<2 { _ = await runtime.automaticSyncRuntime.handleDirectProcessing() }
        XCTAssertTrue(fixture.base.recorder.acceptedPayloads == [workout])
        XCTAssertEqual(try queue.pendingItems().map(\.id), [head.id])
        XCTAssertTrue(try fixture.base.stepCursor() == fixture.base.previousAnchor)
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .held(.oversized))
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertEqual(runtime.viewModel.displayStatusMessage, BatchSizeError.oversizedPendingUpload.localizedDescription)
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private func checkStagedSizeHoldAfterColdWorkoutACK(_ row: AppTestRow) async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        row.onCleanup {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            base.cleanUp()
        }
        let binding = base.receiverBindingID
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let workoutKind = WorkoutSyncBatchFactory.anchoredCursorKind
        let now = Date()
        let start = now.addingTimeInterval(-600)
        let batch = WorkoutSyncBatchFactory.makeAnchoredWorkoutBatch(
            workouts: [.init(uuid: UUID(), workoutType: "running", start: start, end: now,
                             durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil)],
            deletedWorkouts: [], anchorCursorValue: base.currentAnchor, windowStart: start, windowEnd: now
        )
        let checkpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: binding, sourceKey: source, cursorKind: workoutKind, cursorValue: base.currentAnchor
        )
        let writer = try FileOutbox(directory: base.root.appendingPathComponent("writer"))
        let head = try XCTUnwrap(writer.enqueueSequence(
            [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, cursorCheckpoint: checkpoint
        ).first)
        try writer.stageEnqueueSequenceForTesting([Data([1])], receiverIdentity: binding, stagedPayloadCount: 1)
        let staged = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: writer.directoryURL, includingPropertiesForKeys: nil
        ).first { $0.pathExtension == "staged" })
        let steps = StepCountSyncBatchFactory.makeAnchoredStepBatch(
            stepSamples: [.init(uuid: UUID(), start: start, end: now, count: 1,
                                provenance: .init(sourceName: String(repeating: "x", count: 5_000_000)))],
            deletedStepSamples: [], anchorCursorValue: base.currentAnchor, windowStart: start, windowEnd: now
        )
        try HealthBridgeBatchEncoder().encode(steps).write(to: staged, options: .atomic)
        // Snapshot the exact crash boundary before ACK cleanup or cursor commit.
        let directory = base.root.appendingPathComponent("outbox")
        _ = try writer.recordDirectUploadAcceptance(
            itemID: head.id, receiverIdentity: binding, sleepChecked: true
        ) {
            do { try FileManager.default.copyItem(at: writer.directoryURL, to: directory) }
            catch { XCTFail("Could not snapshot the durable receipt") }
        }
        XCTAssertNil(try base.stepCursor(kind: workoutKind))
        var submissions = 0
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submissions += 1 }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true, cold: true)
        row.joinOnCleanup(runtime)
        let vm = runtime.viewModel
        await vm.bootstrap()
        // Bootstrap can admit catch-up. Join it before disconnect can clear its task handle.
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertTrue(try base.stepCursor(kind: workoutKind) == base.currentAnchor)
        XCTAssertTrue(try base.stepCursor() == base.previousAnchor)
        let queue = try FileOutbox(directory: directory)
        XCTAssertTrue(try queue.pendingCursorCheckpoints().isEmpty)
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        XCTAssertThrowsError(try queue.enqueue(Data([2]), receiverIdentity: binding))
        XCTAssertEqual(vm.pendingOutboxCount, 1)
        for _ in 0..<2 {
            XCTAssertEqual(vm.directProcessingWork, .held(.oversized))
            let finished = await runtime.automaticSyncRuntime.handleDirectProcessing()
            XCTAssertFalse(finished)
        }
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 0)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
        XCTAssertEqual(vm.displayStatusMessage, BatchSizeError.oversizedPendingUpload.localizedDescription)
        guard case .rejected(_, let count, let preserved) = await vm.disconnectReceiver() else {
            return XCTFail("The held transaction must prevent a connection change")
        }
        XCTAssertTrue(preserved)
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(staged.lastPathComponent).path))
    }
    #endif

    func testPermanentOnlyQueueRequestsCorrectionWithoutRepeatedProcessing() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        enum Queue: CaseIterable { case staged, oversized, rejected }
        try await AppTestRow.run(Queue.allCases) { queue, row in
            switch queue {
            case .staged: try await self.checkStagedSizeHoldAfterColdWorkoutACK(row)
            case .oversized: try await self.checkOversizedStepsHeadDrainsIndependentWorkout(row)
            case .rejected: try await self.checkRejectedQueue(row)
            }
        }
        #endif
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private func checkRejectedQueue(_ row: AppTestRow) async throws {
        let fixture = try Issue63StreamFixture()
        row.onCleanup {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.base.cleanUp()
        }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true)
        row.joinOnCleanup(runtime)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let item = try queue.enqueue(bytes, receiverIdentity: fixture.base.receiverBindingID)
        var submissions = 0
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submissions += 1 }
        fixture.base.recorder.setResponseStatusCode(422)
        for _ in 0..<2 {
            let completed = await runtime.automaticSyncRuntime.handleDirectProcessing()
            XCTAssertFalse(completed)
        }
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .held(.rejected))
        XCTAssertTrue(runtime.viewModel.statusIsError)
        let vm = runtime.viewModel
        XCTAssertEqual(vm.syncPresentation.phase, .needsAttention)
        XCTAssertEqual(vm.displayStatusMessage, "The receiver rejected queued uploads. Correct the receiver issue, then tap Sync Now.")
        vm.noteDirectHold(.credentials)
        XCTAssertEqual(vm.displayStatusMessage, "Receiver authorization failed. Check the connection, then tap Sync Now.")
        vm.noteDirectHold(.legacyLedger)
        XCTAssertEqual(vm.displayStatusMessage, FileOutboxCompatibilityError.unverifiedDirectLedger.localizedDescription)
        vm.statusMessage += " private-error-marker"
        XCTAssertFalse(vm.displayStatusMessage.contains("private-error-marker"))
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        XCTAssertEqual(try queue.pendingItems(), [item])
        XCTAssertEqual(fixture.base.recorder.payloads, [bytes])
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 0)
        try queue.markUploaded(item)
        _ = try queue.enqueue(bytes, receiverIdentity: fixture.base.receiverBindingID)
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: runtime.viewModel)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
    }
    #endif

    func testSealedSleepRequiresOriginalGenerationBeforePostAndReplay() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        for repaired in [false, true] {
            let fixture = try SleepStoreFaultFixture(point: .pendingSave, withReadableBaseline: true)
            defer { fixture.cleanUp() }
            let original = fixture.pending.connectionGeneration
            let binding = fixture.pending.receiverBindingID
            let bytes = fixture.pending.payload
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
            let ledger = try DirectUploadLedger(batches: [batch], generation: original,
                                                generations: fixture.generations, checkpoints: [])
            let item = try XCTUnwrap(fixture.outbox.enqueueSequence(
                [bytes], receiverIdentity: binding, pendingGenerationRetirements: fixture.generations, direct: ledger
            ).first)
            let pending = fixture.pending.assigningOutboxItemID(item.id)
            try fixture.store.base.savePendingTransition(pending)
            if repaired { try fixture.settings.invalidateReceiverSettingsGeneration(expectedGeneration: original) }
            let generation = fixture.settings.receiverSettingsGenerationToken
            XCTAssertEqual(fixture.settings.receiverBindingID, binding)
            let queue = try FileOutbox(directory: fixture.outbox.directoryURL)
            let sleep = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
            let runtime = try await makeSleepStoreFaultRuntime(fixture, reopened: (queue, sleep))
            fixture.recorder.setResponseStatusCode(202)
            // This control exercises the inline 202 and durable Sleep receipt.
            runtime.viewModel.directExecutionContext = { _, _ in .activeForeground }
            let finished = await runtime.automaticSyncRuntime.handleDirectProcessing()
            if repaired {
                XCTAssertFalse(finished)
                XCTAssertEqual(runtime.viewModel.directProcessingWork, .held(.sleepGeneration))
                XCTAssertThrowsError(try queue.payloadForDirectLease(item, generation: generation))
                // Replaying a delayed 202 from the old generation must neither
                // publish progress nor give the new connection a Sleep lease.
                let owners = try FileBackgroundUploadTaskOwnershipStore(fileURL: fixture.root.appendingPathComponent("tasks"))
                try owners.begin(.init(taskID: 321, itemID: item.id, receiverGeneration: original, receiverBindingID: binding,
                                       completion: try BatchResponseFixture.completion()))
                let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: fixture.settings, taskOwnershipStore: owners)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [PayloadFenceURLProtocol.self]
                uploader.testConfiguration = configuration
                let leased = try await uploader.schedulePendingUploads(
                    outbox: queue, receiverURL: XCTUnwrap(URL(string: fixture.settings.receiverURLString)),
                    bearerToken: fixture.settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding
                )
                XCTAssertEqual(leased.resumed.count, 0)
                XCTAssertTrue(try owners.records().isEmpty)
                XCTAssertTrue(fixture.recorder.payloads.isEmpty)
                XCTAssertEqual(try Data(contentsOf: item.fileURL), bytes)
            } else {
                XCTAssertTrue(finished)
                XCTAssertEqual(fixture.recorder.payloads, [bytes])
            }
            XCTAssertEqual(try FileOutbox(directory: queue.directoryURL).pendingItems(), repaired ? [item] : [])
            XCTAssertEqual(try sleep.loadPendingTransition(), repaired ? pending : nil)
            XCTAssertEqual(try sleep.loadManifest(), repaired ? fixture.reservation : pending.manifest)
            XCTAssertEqual(try fixture.background.loadPendingObserverTypeCodeGenerations(), repaired ? fixture.generations : [:])
        }
        #endif
    }

    func testSleepConflictRecoveryPreservesEarlierInlineServerFailure() async throws {
        try await exerciseSleepConflictAfterServerFailure(changeDraft: false)
        try await exerciseSleepConflictAfterServerFailure(changeDraft: true)
    }

    private func exerciseSleepConflictAfterServerFailure(changeDraft: Bool) async throws {
        let fixture = try SleepStoreFaultFixture(point: .pendingSave, withReadableBaseline: true)
        defer { fixture.cleanUp() }
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let now = Date()
        let heart = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
            changes: .init(typeCode: "heart_rate", samples: [
                .init(uuid: UUID(), typeCode: "heart_rate", start: now, end: now, value: 1)
            ], deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
        ).first)
        func enqueue(_ data: Data) throws -> FileOutboxItem {
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: data)
            let ledger = try DirectUploadLedger(batches: [batch], generation: generation, generations: [:], checkpoints: [])
            return try XCTUnwrap(fixture.outbox.enqueueSequence([data], receiverIdentity: binding, direct: ledger).first)
        }
        let first = try enqueue(HealthBridgeBatchEncoder().encode(heart))
        let sleep = try enqueue(fixture.pending.payload)
        try fixture.store.base.savePendingTransition(fixture.pending.assigningOutboxItemID(sleep.id))
        let runtime = try await makeSleepStoreFaultRuntime(fixture)
        let recorder = fixture.recorder
        let responses = ResponseBarrier()
        defer { responses.release() }
        let second = expectation(description: "Sleep response held after HTTP 500")
        recorder.setHeldResponseHandler { [weak recorder] resume in
            let initial = recorder?.payloads.count == 1
            recorder?.setResponseStatusCode(initial ? 500 : 409)
            guard !initial, responses.hold(resume) else { return false }
            second.fulfill()
            return true
        }
        // Exercise the ordered inline 500/409 response sequence.
        runtime.viewModel.directExecutionContext = { _, _ in .activeForeground }
        let processing = Task { await runtime.automaticSyncRuntime.handleDirectProcessing() }
        await fulfillment(of: [second], timeout: 30)
        if changeDraft { runtime.viewModel.receiverURLString = "https://draft.invalid/v1/batches" }
        responses.release()
        let succeeded = await processing.value
        XCTAssertFalse(succeeded)
        XCTAssertFalse(processing.isCancelled)
        XCTAssertEqual(recorder.payloads.count, 2)
        XCTAssertEqual(try fixture.outbox.pendingItems(), changeDraft ? [first, sleep] : [first])
        XCTAssertEqual(try fixture.store.loadPendingTransition() != nil, changeDraft)
        XCTAssertEqual(fixture.diagnostics.latestRecord?.failure?.stage, .transport)
        XCTAssertEqual(fixture.diagnostics.latestRecord?.runOutcome, changeDraft ? .interrupted : .failed)
        if changeDraft { XCTAssertTrue(runtime.viewModel.backgroundSyncStatus.contains("cancelled or expired")) }
        XCTAssertTrue(runtime.viewModel.statusIsError)
    }

    func testConfirmedResetDrainsLiveAndAbsentOwnersDespiteCorruptFIFO() async throws {
        for damaged in [false, true] { try await exerciseConfirmedReset(damagedConnection: damaged) }
    }

    private func exerciseConfirmedReset(damagedConnection: Bool) async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let settings = fixture.makeSettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName)))
        let generation = settings.receiverSettingsGenerationToken
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let removal = OwnerRemovalFault()
        let ownership = try FileBackgroundUploadTaskOwnershipStore(
            fileURL: fixture.root.appendingPathComponent("tasks"), fileManager: removal
        )
        let uploader = BackgroundURLSessionOutboxUploader(receiverSettingsStore: settings, taskOwnershipStore: ownership)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        uploader.testConfiguration = configuration
        let runtime = try await makeStepsFaultRuntime(
            fixture, inlineControl: true, eligibleTypeCodes: [], automaticSyncPlatform: .init(
                scheduleRefresh: { _ in }, cancelRefresh: {}, setUploadAdmission: { _ in },
                beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
            ), platformBackgroundPayloadDrain: { await uploader.cancelPendingUploads().fullyFinalized }
        )
        let queue = try FileOutbox(directory: fixture.root.appendingPathComponent("outbox"))
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        _ = try queue.enqueue(bytes, receiverIdentity: binding)
        let second = try queue.enqueue(bytes, receiverIdentity: binding)
        let rejected = try queue.enqueue(bytes, receiverIdentity: binding)
        let started = expectation(description: "Live upload held during confirmed reset")
        fixture.recorder.setHeldResponseHandler { _ in started.fulfill(); return true }
        let leased = try await uploader.schedulePendingUploads(
            outbox: queue, receiverURL: XCTUnwrap(URL(string: settings.receiverURLString)),
            bearerToken: settings.loadBearerToken(), receiverGeneration: generation, receiverBindingID: binding
        )
        XCTAssertEqual(leased.resumed.count, 1)
        await fulfillment(of: [started], timeout: 30)
        try ownership.begin(.init(taskID: 321, itemID: second.id, receiverGeneration: generation, receiverBindingID: binding))
        try ownership.begin(.init(
            taskID: 322, itemID: rejected.id, receiverGeneration: generation, receiverBindingID: binding,
            completion: try BatchResponseFixture.conflict(3)
        ))
        uploader.retainUnfinishedCancellationForTesting(taskID: 321)
        if damagedConnection {
            removal.arm(ownership, survivors: 1)
        } else {
            // Keep the renamed ledger unreadable through the fallback read.
            let ledger = fixture.root.appendingPathComponent("tasks")
            let saved = fixture.root.appendingPathComponent("renamed")
            removal.arm(ownership, survivors: 2) {
                try FileManager.default.moveItem(at: ledger, to: saved)
                try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
            }
            let blocked = await uploader.cancelPendingUploads()
            XCTAssertFalse(blocked.fullyFinalized)
            XCTAssertThrowsError(try ownership.records())
            try FileManager.default.removeItem(at: ledger)
            try FileManager.default.moveItem(at: saved, to: ledger)
            XCTAssertNil(try ownership.record(forTaskID: 321))
        }
        try Data("{".utf8).write(to: queue.directoryURL.appendingPathComponent(".fifo-sequence"), options: .atomic)
        fixture.tokenStore.invalidData = damagedConnection
        await runtime.viewModel.clearPendingOutbox()
        XCTAssertFalse(fixture.tokenStore.invalidData)
        if damagedConnection { XCTAssertNil(try settings.ensureAtomicConnectionRecord()) }
        XCTAssertTrue(removal.verificationFailed)
        XCTAssertTrue(try ownership.records().isEmpty)
        XCTAssertFalse(queue.terminalResetRequestIsActive)
        XCTAssertTrue(try FileOutbox(directory: queue.directoryURL).pendingItems().isEmpty)
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertTrue(fixture.recorder.acceptedPayloads.isEmpty)
        #endif
    }

    func testLaunchAndUnavailableJournalBothRearmDirectProcessing() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        let fixture = try Issue63StreamFixture()
        defer {
            BackgroundRefreshScheduler.submitProcessingForTesting = nil
            BackgroundRefreshScheduler.noteProcessingRequestConsumed()
            fixture.base.cleanUp()
        }
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        let item = try queue.enqueue(bytes, receiverIdentity: fixture.base.receiverBindingID)
        var submissions = 0
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submissions += 1 }
        fixture.base.recorder.setResponseStatusCode(500)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(fixture.base.recorder.payloads, [bytes])
        let journal = queue.directoryURL.appendingPathComponent(".enqueue-transaction")
        try Data("{".utf8).write(to: journal)
        let succeeded = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertFalse(succeeded)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(runtime.viewModel.directProcessingWork, .unavailable)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 2)
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        let store = runtime.viewModel.automaticSyncSettingsStore
        runtime.viewModel.noteBackgroundRefreshScheduled(earliestBeginDate: Date())
        let refresh = try XCTUnwrap(store.lastTaskSchedule)
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in throw CocoaError(.fileWriteUnknown) }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: runtime.viewModel)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertTrue(runtime.viewModel.backgroundSyncStatus.contains("request failed"))
        XCTAssertEqual(store.lastTaskSchedule, refresh)
        XCTAssertEqual(store.lastDirectProcessingSchedule?.status, "failed")
        XCTAssertEqual(runtime.viewModel.directProcessingScheduleLine, "Direct background processing request failed.")
        BackgroundRefreshScheduler.submitProcessingForTesting = { _ in submissions += 1 }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: runtime.viewModel)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(submissions, 3)
        XCTAssertEqual(store.lastTaskSchedule, refresh)
        XCTAssertEqual(store.lastDirectProcessingSchedule?.status, "submitted")
        XCTAssertEqual(runtime.viewModel.directProcessingScheduleLine, "Direct background processing request submitted.")
        XCTAssertFalse(runtime.viewModel.backgroundSyncStatus.contains("request failed"))
        try FileManager.default.removeItem(at: journal)
        XCTAssertEqual(try queue.pendingItems(), [item])
        XCTAssertEqual(fixture.base.recorder.payloads.count, 1)
        #endif
    }

    func testFailedFinalConnectionProbeRecordsStoreFailureAfterCleanDrain() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let defaults = try XCTUnwrap(RejectingStartMarkerDefaults(suiteName: fixture.base.suiteName))
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true, runDefaults: defaults)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        let bytes = try HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())
        _ = try queue.enqueue(bytes, receiverIdentity: fixture.base.receiverBindingID)
        // The final generation read follows the inline ACK and precedes the last work probe.
        defaults.onGenerationRead = {
            if fixture.base.recorder.acceptedPayloads == [bytes], (try? queue.pendingItems().isEmpty) == true {
                fixture.base.tokenStore.locked = true
            }
        }
        let succeeded = await runtime.automaticSyncRuntime.handleDirectProcessing()
        defaults.onGenerationRead = nil
        XCTAssertTrue(fixture.base.tokenStore.locked)
        XCTAssertFalse(succeeded)
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads, [bytes])
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        let store = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(store.latestRecord?.runOutcome, .failed)
        XCTAssertEqual(store.latestRecord?.failure?.stage, .store)
        XCTAssertEqual(runtime.viewModel.automaticSyncSettingsStore.lastRun?.succeeded, false)
    }

    func testProcessingRejectsFailedFinalLifecycleWriteAfterSuccessfulFlush() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let defaults = try XCTUnwrap(RejectingStartMarkerDefaults(suiteName: fixture.base.suiteName))
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: [], foreground: true, runDefaults: defaults)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        _ = try queue.enqueue(HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make()),
                              receiverIdentity: fixture.base.receiverBindingID)
        defaults.rejectedOutcome = "completed"
        defaults.reject = true
        let success = await runtime.automaticSyncRuntime.handleDirectProcessing()
        XCTAssertFalse(success)
        XCTAssertFalse(defaults.reject)
        XCTAssertEqual(defaults.succeededAtRejection, false)
        XCTAssertTrue(runtime.viewModel.hasTransientPrivateStorageFailure)
        XCTAssertEqual(runtime.viewModel.automaticSyncSettingsStore.lastRun?.succeeded, false)
        XCTAssertEqual(runtime.viewModel.automaticSyncRunLine, "Last background sync started but did not finish.")
        XCTAssertTrue(try queue.pendingItems().isEmpty)
        let store = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(store.latestRecord?.runOutcome, .failed)
        XCTAssertEqual(store.latestRecord?.failure?.stage, .store)
    }

    func testIsolatedEnqueueErrorSurvivesSuccessfulFlush() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let files = PackedSealFault()
        fixture.deleteQuantities = true
        let types = ["heart_rate", "weight"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true, files: files)
        _ = try fixture.base.admit(types)
        files.minimumPublished = 2
        files.failAfterPublication = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        XCTAssertNil(files.failAfterPublication)
        XCTAssertTrue(runtime.viewModel.statusIsError)
        XCTAssertFalse(fixture.base.recorder.acceptedPayloads.isEmpty)
        let store = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
        XCTAssertEqual(store.latestRecord?.runOutcome, .failed)
        XCTAssertEqual(store.latestRecord?.failure?.stage, .store)
    }

    func testThreePermanentRejectionsDoNotStarveFourthIndependentUpload() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        fixture.deleteQuantities = true
        let types = ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        _ = try fixture.base.admit(types)
        let recorder = fixture.base.recorder
        recorder.setHeldResponseHandler { [weak recorder] _ in
            recorder?.setResponseStatusCode((recorder?.payloads.count ?? 0) <= 3 ? 422 : 202)
            return false
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        XCTAssertEqual(recorder.payloads.count, 4)
        XCTAssertEqual(recorder.acceptedPayloads, Array(recorder.payloads.suffix(1)))
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        XCTAssertEqual(try queue.pendingItems().map { try Data(contentsOf: $0.fileURL) }, Array(recorder.payloads.prefix(3)))
        runtime.viewModel.directRetryNow = { Date().addingTimeInterval(86_400) }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(recorder.payloads.count, 4)
        XCTAssertEqual(try fixture.base.pending().count, 3)
    }

    func testNonProjectedSumsRetireOnlyTheAcceptedGeneration() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        let types = ["insulin_delivery", "sleeping_breathing_disturbances"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        let original = try fixture.base.admit(types)
        let suite = fixture.base.suiteName
        fixture.base.recorder.setBeforeResponse { _, accepted in
            guard accepted == 0 else { return }
            let store = BackgroundSyncSettingsStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            try store.markPendingObserverTypeCodes(["insulin_delivery"])
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads.count, 1)
        XCTAssertEqual(fixture.base.dailyRequests, [])
        XCTAssertEqual(try fixture.base.pending(), ["insulin_delivery": try XCTUnwrap(original["insulin_delivery"]) + 1])
    }

    func testBusyTurnsServeNutritionDailyStepsAndIdleDiscovery() async throws {
        try await exerciseLimitedBusyTurns()
        for held in [false, true] { try await exerciseTenBusyTurns(held: held) }
        try await exerciseTenBusyTurns(held: true, overlap: true)
    }

    private func exerciseLimitedBusyTurns() async throws {
        let fixture = try Issue63StreamFixture()
        let base = fixture.base
        defer { base.cleanUp() }
        fixture.deleteQuantities = true
        fixture.advancingSteps = true
        base.recorder.setCapabilitySupport(true)
        let busy = ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate"]
        let types = busy + ["steps", "dietary_protein"]
        let eligible = types + ["body_mass_index"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: eligible, foreground: false)
        let queue = try FileOutbox(directory: base.root.appendingPathComponent("outbox"))
        _ = try base.admit(types)
        var seen = Set<String>()
        var active = Set<String>()
        var delivered = Set<String>()
        fixture.schedule = {
            let ids = try queue.pendingItems().map(\.id).filter { !active.contains($0) }.prefix(3 - active.count)
            for id in ids { XCTAssertTrue(seen.insert(id).inserted) }
            active.formUnion(ids)
            return .init(resumed: Set(ids))
        }
        for turn in 0..<10 {
            if turn > 0 { try runtime.viewModel.automaticSyncSettingsStore.markPendingObserverTypeCodes(busy + ["steps"]) }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            let items = try queue.pendingItems()
            XCTAssertLessThanOrEqual(items.count, 8)
            for item in items {
                if !active.contains(item.id) {
                    active.removeAll()
                    _ = try fixture.schedule?()
                }
                XCTAssertTrue(active.contains(item.id))
                let payload = try Data(contentsOf: item.fileURL)
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
                delivered.formUnion(batch.healthTypes.map(\.typeCode))
                try acceptDirectFiles(base, in: queue, only: item.id)
                active.remove(item.id)
            }
            XCTAssertTrue(try queue.pendingItems().isEmpty)
        }
        XCTAssertEqual(delivered, Set(eligible))
        XCTAssertGreaterThanOrEqual(base.dailyRequests.count, 2)
        XCTAssertTrue(base.recorder.payloads.isEmpty)
        XCTAssertGreaterThan(base.recorder.capabilityRequestCount, 0)
    }

    private func exerciseTenBusyTurns(held: Bool, overlap: Bool = false) async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        fixture.deleteQuantities = true
        fixture.advancingSteps = true
        fixture.base.recorder.setCapabilitySupport(true)
        let busy = ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate"]
        let types = busy + (held ? ["steps"] : ["steps", "dietary_protein"])
        let eligible = held ? types : types + ["body_mass_index"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: eligible, foreground: true)
        let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
        var hydration: FileOutboxItem?
        if held {
            let now = Date()
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: .init(typeCode: "hydration", samples: [
                    .init(uuid: UUID(), typeCode: "hydration", start: now, end: now, value: 1)
                ], deletedSamples: [], anchorCursorValue: UUID().uuidString, windowStart: now, windowEnd: now)
            ).first)
            let connection = runtime.viewModel.automaticSyncConnectionGeneration
            let ledger = try DirectUploadLedger(batches: [batch], generation: connection, generations: [:], checkpoints: [])
            hydration = try XCTUnwrap(queue.enqueueSequence([HealthBridgeBatchEncoder().encode(batch)],
                receiverIdentity: fixture.base.receiverBindingID, direct: ledger).first)
            try queue.recordDirectFailure(itemID: XCTUnwrap(hydration).id, generation: connection, status: 422)
        }
        let initial = try fixture.base.admit(types)
        if overlap {
            let suite = fixture.base.suiteName
            fixture.base.recorder.setBeforeResponse { payload, _ in
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
                guard batch.sync.cursors.contains(where: { $0.cursorKind == StepCountSyncBatchFactory.anchoredCursorKind })
                else { return }
                // The receiver has the raw POST, but its ACK is still withheld.
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                try BackgroundSyncSettingsStore(userDefaults: defaults).markPendingObserverTypeCodes(["steps"])
            }
        }
        let store = runtime.viewModel.automaticSyncSettingsStore
        for turn in 0..<10 {
            if turn > 0 { try store.markPendingObserverTypeCodes(overlap ? busy : busy + ["steps"]) }
            let sent = fixture.base.recorder.acceptedPayloads.count
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            XCTAssertLessThanOrEqual(fixture.base.recorder.acceptedPayloads.count - sent, 4)
            if overlap {
                XCTAssertEqual(try fixture.base.pending()["steps"], try XCTUnwrap(initial["steps"]) + fixture.rawTurns)
            }
        }
        let batches = try fixture.base.recorder.acceptedPayloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        let sent = Set(batches.flatMap(\.healthTypes).map(\.typeCode))
        XCTAssertEqual(sent, Set(eligible))
        XCTAssertEqual(fixture.readOrder.contains("body_mass_index"), !held)
        XCTAssertEqual(fixture.readOrder.contains("dietary_protein"), !held)
        XCTAssertEqual(try queue.pendingItems(), [hydration].compactMap { $0 })
        if held {
            XCTAssertEqual(runtime.viewModel.directProcessingWork, .held(.rejected))
            XCTAssertTrue(runtime.viewModel.statusIsError)
        }
        XCTAssertGreaterThanOrEqual(fixture.rawTurns, 5)
        XCTAssertGreaterThanOrEqual(fixture.base.dailyRequests.count, 2)
        XCTAssertGreaterThanOrEqual(try fixture.base.acceptedSamples(kind: "daily_aggregate").count, 2)
        XCTAssertTrue(try fixture.base.pending().keys.allSatisfy { (busy + ["steps"]).contains($0) })
    }

    func testPackedSealFailureReportsStorageAndAttributesOnlyRecoveredMembers() async throws {
        for published in [false, true] {
            let fixture = try Issue63StreamFixture()
            defer { fixture.base.cleanUp() }
            let files = PackedSealFault()
            let types = ["heart_rate", "respiratory_rate", "swimming_stroke_count"]
            fixture.inactiveTypes = ["swimming_stroke_count"]
            let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true, files: files)
            let generations = try fixture.base.admit(types)
            let vm = runtime.viewModel
            var messages: [String] = []
            let observation = vm.objectWillChange.sink { messages.append(vm.statusMessage) }
            files.failAfterPublication = published
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
            observation.cancel()
            XCTAssertNil(files.failAfterPublication)
            XCTAssertFalse(messages.contains { $0.contains("durably queued") })
            XCTAssertTrue(vm.statusIsError)
            XCTAssertTrue(vm.statusMessage.contains("could not finish saving"), vm.statusMessage)
            XCTAssertEqual(try fixture.base.pending(), generations.filter { !fixture.inactiveTypes.contains($0.key) })
            let queue = try FileOutbox(directory: fixture.base.root.appendingPathComponent("outbox"))
            let items = try queue.pendingItems()
            XCTAssertEqual(items.count, published ? 1 : 0)
            guard published else { continue }
            let id = try XCTUnwrap(UUID(uuidString: String(XCTUnwrap(items.first).id.suffix(36))))
            let store = AutomaticSyncDiagnosticStore(fileURL: fixture.base.root.appendingPathComponent("diagnostics.json"))
            let lanes = try XCTUnwrap(store.latestRecord?.causalChain?.lanes)
            XCTAssertEqual(lanes.filter { $0.pendingItems.contains(id) }.compactMap(\.typeCode).sorted(), Array(types.prefix(2)))
        }
    }

    func testAutomaticDeletionBudgetKeepsFirstUnreadLaneAheadOfNewGenerations() async throws {
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        fixture.deleteQuantities = true
        let types = ["heart_rate", "weight", "respiratory_rate", "resting_heart_rate", "body_mass_index"]
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: types, foreground: true)
        _ = try fixture.base.admit(types)
        let suite = fixture.base.suiteName
        fixture.base.recorder.setBeforeResponse { payload, accepted in
            guard accepted < 4 else { return }
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
            let store = BackgroundSyncSettingsStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            try store.markPendingObserverTypeCodes(batch.healthTypes.map(\.typeCode))
        }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: types))
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads.count, 4)
        XCTAssertEqual(fixture.readOrder.count, 4)
        let unread = try XCTUnwrap(Set(types).subtracting(fixture.readOrder).first)
        let pending = try fixture.base.pending()
        XCTAssertEqual(pending[unread], 1)
        XCTAssertEqual(pending.values.filter { $0 == 2 }.count, 4)
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(fixture.readOrder.dropFirst(4).first, unread)
        XCTAssertEqual(fixture.base.recorder.acceptedPayloads.count, 8)
        XCTAssertNil(try fixture.base.pending()[unread])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        let batches = try fixture.base.recorder.acceptedPayloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
        XCTAssertEqual(batches.count, 9)
        XCTAssertEqual(Set(batches.flatMap(\.healthTypes).map(\.typeCode)), Set(types))
        XCTAssertTrue(batches.allSatisfy { $0.deletedRecords.count == 1 && $0.samples.isEmpty && $0.healthTypes.count == 1 })
        XCTAssertTrue(try fixture.base.pending().isEmpty)
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testIssue63UnknownStatisticsDoesNotStarveAnotherSelectedType() async throws {
        try await exerciseInactiveQuantityFences()
        try await exercisePackedChangesAndTimeout()
        let fixture = try Issue63StreamFixture()
        defer { fixture.base.cleanUp() }
        fixture.base.emptyStepsDailyRead = true
        let runtime = try await makeIssue63StreamRuntime(fixture, eligible: ["steps", "weight"], foreground: true)
        let pending = try fixture.base.admit(["steps", "weight"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: ["steps", "weight"]))
        XCTAssertEqual(fixture.base.dailyRequests, [["steps"]])
        XCTAssertEqual(fixture.quantityReads, 1)
        XCTAssertEqual(try fixture.base.acceptedSamples(kind: "raw_quantity").filter { $0.typeCode == "weight" }.map(\.value), [70])
        XCTAssertEqual(try fixture.base.pending(), pending.filter { $0.key == "steps" })
        await runtime.automaticSyncRuntime.cancelAndWait()
    }

    func testIssue63RawChunksKeepEvidenceAndACKProgressAcrossReopen() throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let anchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 63))
        let start = Date().addingTimeInterval(-30 * 86_400)
        let count = GenericQuantitySyncBatchFactory.defaultMaxSamplesPerBatch + 1
        let samples = try (1...count).map { index in
            HealthKitQuantitySampleSummary(
                uuid: try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", index))),
                typeCode: "basal_energy", start: start, end: start.addingTimeInterval(60), value: 1
            )
        }
        let changes = HealthKitAnchoredQuantityChanges(typeCode: "basal_energy", samples: samples,
            deletedSamples: [], anchorCursorValue: anchor, windowStart: start, windowEnd: Date())
        let directory = fixture.root.appendingPathComponent("chunks")
        var outbox = try FileOutbox(directory: directory)
        let order = try outbox.reserveDailyProjectionObservation()
        let batches = try outbox.prepareProjectionRawBatches(
            GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(changes: changes),
            order: order, receiverBindingID: fixture.receiverBindingID, typeCode: "basal_energy",
            fallbackStart: start, end: Date(), calendar: .current
        )
        XCTAssertGreaterThan(batches.count, 1)
        for (index, batch) in batches.enumerated() {
            let evidence = try XCTUnwrap(batch.sync.cursors.first { $0.cursorKind == "daily_projection_observation:basal_energy" })
            let observation = try JSONDecoder().decode(Issue63ObservationWire.self, from: Data(evidence.cursorValue.utf8))
            XCTAssertEqual(observation.sequence, order.sequence)
            XCTAssertEqual(Set(observation.rawIntervals.map(\.clientRecordID)), Set(batch.samples.map(\.clientRecordID)))
            XCTAssertEqual(batch.sync.cursors.filter { !$0.cursorKind.hasPrefix("daily_projection_observation:") }.count, index == batches.count - 1 ? 1 : 0)
        }
        let cursorKind = GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy")
        let cursorStore = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("chunk-cursors.json"))
        let payloads = try batches.map { try HealthBridgeBatchEncoder().encode($0) }
        let items = try outbox.enqueueSequence(payloads, receiverIdentity: fixture.receiverBindingID,
            cursorCheckpoint: FileOutboxCursorCheckpoint(receiverIdentity: fixture.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: cursorKind, cursorValue: anchor))
        let first = try XCTUnwrap(items.first)
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursorStore)
        XCTAssertFalse(try finalizer.recordDirectReceiverAcceptance(itemID: first.id, receiverBindingID: fixture.receiverBindingID))
        XCTAssertNil(try cursorStore.cursorValue(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: cursorKind))
        outbox = try FileOutbox(directory: directory)
        let remaining = try outbox.pendingItems()
        XCTAssertEqual(remaining.count, items.count - 1)
        let reopenedFinalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursorStore)
        for item in remaining {
            XCTAssertTrue(payloads.contains(try Data(contentsOf: item.fileURL)))
            _ = try reopenedFinalizer.recordDirectReceiverAcceptance(itemID: item.id, receiverBindingID: fixture.receiverBindingID)
        }
        XCTAssertEqual(try cursorStore.cursorValue(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: cursorKind), anchor)
        let next = try outbox.reserveDailyProjectionObservation()
        XCTAssertEqual(next.namespace, order.namespace)
        XCTAssertGreaterThan(next.sequence, order.sequence)
        XCTAssertNotNil(try outbox.projectionRepairStart(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, typeCodes: ["basal_energy"]))
    }

    func testIssue63PartialStatisticsACKKeepsRemainingHistoricalRepair() throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let calendar = Calendar.current
        let end = calendar.startOfDay(for: Date())
        let first = try XCTUnwrap(calendar.date(byAdding: .day, value: -30, to: end))
        let second = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: first))
        let third = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: second))
        let directory = fixture.root.appendingPathComponent("partial-repair")
        var outbox = try FileOutbox(directory: directory)
        let rawOrder = try outbox.reserveDailyProjectionObservation()
        let changes = HealthKitAnchoredQuantityChanges(typeCode: "basal_energy", samples: [
            HealthKitQuantitySampleSummary(uuid: UUID(), typeCode: "basal_energy", start: first,
                end: second, value: 1),
            HealthKitQuantitySampleSummary(uuid: UUID(), typeCode: "basal_energy", start: second,
                end: third, value: 2)
        ], deletedSamples: [], anchorCursorValue: "synthetic-partial-anchor", windowStart: first, windowEnd: end)
        _ = try outbox.prepareProjectionRawBatches(
            GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(changes: changes),
            order: rawOrder, receiverBindingID: fixture.receiverBindingID, typeCode: "basal_energy",
            fallbackStart: first, end: end, calendar: calendar)
        let statisticsOrder = try outbox.reserveDailyProjectionObservation()
        let firstDay = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [HealthKitDailyActivityAggregate(typeCode: "basal_energy", dayStart: first,
                dayEnd: second, value: 6)], typeCodes: ["basal_energy"], windowStart: first, windowEnd: third))
        let batch = try DailyProjectionObservation(order: statisticsOrder, typeCode: "basal_energy",
            statisticsWindow: HealthBridgeTimeWindow(startTime: HealthBridgeUTCFormatter.string(from: first),
                endTime: HealthBridgeUTCFormatter.string(from: third))).appending(to: firstDay)
        let bytes = try HealthBridgeBatchEncoder().encode(batch)
        let item = try outbox.enqueue(bytes, receiverIdentity: fixture.receiverBindingID)
        XCTAssertEqual(try outbox.projectionRepairStart(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, typeCodes: ["basal_energy"]), first)
        outbox = try FileOutbox(directory: directory)
        XCTAssertEqual(try Data(contentsOf: item.fileURL), bytes)
        try outbox.markUploaded(item)
        outbox = try FileOutbox(directory: directory)
        XCTAssertEqual(try outbox.projectionRepairStart(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, typeCodes: ["basal_energy"]), second)
        let newer = try outbox.reserveDailyProjectionObservation()
        XCTAssertEqual(newer.namespace, statisticsOrder.namespace)
        XCTAssertGreaterThan(newer.sequence, statisticsOrder.sequence)
        let secondDay = try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: [HealthKitDailyActivityAggregate(typeCode: "basal_energy", dayStart: second,
                dayEnd: third, value: 0)], typeCodes: ["basal_energy"], windowStart: second, windowEnd: third))
        let recollection = try DailyProjectionObservation(order: newer, typeCode: "basal_energy",
            statisticsWindow: HealthBridgeTimeWindow(startTime: HealthBridgeUTCFormatter.string(from: second),
                endTime: HealthBridgeUTCFormatter.string(from: third))).appending(to: secondDay)
        try outbox.markUploaded(outbox.enqueue(HealthBridgeBatchEncoder().encode(recollection),
            receiverIdentity: fixture.receiverBindingID))
        XCTAssertNil(try outbox.projectionRepairStart(receiverBindingID: fixture.receiverBindingID,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, typeCodes: ["basal_energy"]))
    }

    func testIssue63ObservationCounterExhaustionNeverWrapsOrResets() throws {
        let fixture = try AutomaticStepsFaultFixture()
        defer { fixture.cleanUp() }
        let directory = fixture.root.appendingPathComponent("exhausted-order")
        _ = try FileOutbox(directory: directory)
        let manifest = directory.appendingPathComponent(".fifo-sequence")
        let bytes = Data(#"{"version":3,"nextSequence":18446744073709551615,"entries":[]}"#.utf8)
        try bytes.write(to: manifest, options: [.atomic])
        let outbox = try FileOutbox(directory: directory)
        XCTAssertThrowsError(try outbox.reserveDailyProjectionObservation())
        XCTAssertEqual(try Data(contentsOf: manifest), bytes)
    }

    private func makeIssue63StreamRuntime(_ fixture: Issue63StreamFixture,
        eligible: [String] = ["steps"], foreground: Bool, realUploads: Bool = false, runDefaults: UserDefaults? = nil, files: FileManager = .default, cold: Bool = false,
        diagnostics: AutomaticSyncDiagnosticStore? = nil,
        pendingStore: BackgroundSyncSettingsStore? = nil,
        deadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) async throws -> HealthBridgeCompanionApplicationRuntime {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw Issue63FixtureError.isolatedHostRequired
        #else
        let base = fixture.base
        let defaults = try XCTUnwrap(UserDefaults(suiteName: base.suiteName))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        base.sessions.append(session)
        PayloadFenceURLProtocol.networkRecorder = base.recorder
        let schedule: @MainActor () async throws -> DirectUploadPublication = {
            await fixture.beforePublication?()
            return try fixture.schedule?() ?? base.declineBackgroundScheduling()
        }
        let viewModel = HealthBridgeCompanionViewModel(
            receiverClient: ReceiverClient(session: session, waitForDeadline: deadline), settingsStore: base.makeSettingsStore(defaults: defaults),
            pairingStateStore: ReceiverPairingStateStore(pendingStore: base.pairingPendingStore,
                installationIDStore: base.installationStore, cancellationStore: base.pairingCancellationStore,
                installationIDGenerator: { "synthetic-issue63-stream" }),
            backgroundSyncStore: pendingStore ?? BackgroundSyncSettingsStore(userDefaults: runDefaults ?? defaults),
            automaticSyncDiagnosticStore: diagnostics ?? AutomaticSyncDiagnosticStore(fileURL: base.root.appendingPathComponent("diagnostics.json")),
            healthPermissionRequestStore: CompanionHealthPermissionRequestStore(userDefaults: defaults),
            healthHistoryDepthStore: HealthHistoryDepthSelectionStore(userDefaults: defaults),
            historicalBackfillStateStore: HealthHistoricalBackfillStateStore(userDefaults: defaults),
            quantityObservationStore: QuantityObservationStore(userDefaults: defaults),
            coreLaneUploadProofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            outbox: try fixture.preparedOutbox ?? FileOutbox(directory: base.root.appendingPathComponent("outbox"), fileManager: files),
            outboxDirectoryURL: base.root.appendingPathComponent("outbox"),
            cursorStore: try FileSyncCursorStore(fileURL: base.root.appendingPathComponent("cursors.json")),
            cursorStoreFileURL: base.root.appendingPathComponent("cursors.json"),
            sleepManifestStore: try fixture.sleepStore ?? FileSleepSyncManifestStore(fileURL: base.root.appendingPathComponent("sleep.json")),
            sleepManifestFileURL: base.root.appendingPathComponent("sleep.json"),
            sleepResetEpochStore: SleepResetEpochStore(tokenStore: MemoryReceiverTokenStore(), epochFloorProvider: { 1 }),
            mailboxKeyStore: MailboxKeyStore(service: "synthetic.issue63-stream", keychain: MemoryMailboxKeychain()),
            readAnchoredSleepChanges: { _, _, now in
                try fixture.beforeSleep?()
                return .init(addedSamples: [.init(uuid: UUID(), stage: "core", start: now.addingTimeInterval(-3600), end: now)],
                      deletedSamples: [], anchorCursorValue: base.currentAnchor, receivedAt: now)
            },
            readAnchoredStepChanges: {
                await base.beforeRawRead?()
                return try fixture.raw(anchor: $0, start: $1, now: $2)
            },
            readAnchoredWorkoutChanges: { _, start, now in
                try await fixture.beforeWorkout?()
                return .init(workouts: [.init(uuid: UUID(), workoutType: "running", start: now.addingTimeInterval(-600),
                                       end: now, durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil)],
                      deletedWorkouts: [], anchorCursorValue: base.currentAnchor, windowStart: start ?? now, windowEnd: now)
            },
            readWorkoutHistory: { _, _ in [] },
            automaticSyncEligibleTypeCodesForTesting: eligible,
            readDailyActivityAggregates: { types, start, end, calendar in
                if let dailyStatistics = fixture.dailyStatistics {
                    types.forEach(dailyStatistics)
                    return []
                }
                if Set(types).isSubset(of: fixture.inactiveTypes) {
                    fixture.inactiveReads.append(contentsOf: types)
                    return []
                }
                return try base.readDaily(types: types, start: start, end: end, calendar: calendar)
            },
            scheduleDirectBackgroundUploads: realUploads ? nil : schedule,
            cancelInheritedLegacyUploads: { BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true) },
            terminalBackgroundPayloadDrain: { await fixture.resetDrain?() ?? true }, platformBackgroundPayloadDrain: { true },
            readAnchoredQuantityChanges: { type, anchor, start, now in
                try await fixture.beforeQuantity?(type)
                return try fixture.quantity(type: type, anchor: anchor, start: start, now: now)
            },
            requestProjectionReadAuthorization: { types in
                guard let authorize = fixture.authorize else { throw AutomaticStepsFaultFixture.ReadFailure.injected }
                authorize(types)
            }
        )
        if foreground {
            viewModel.directExecutionContext = { _, _ in .activeForeground }
        }
        if !cold {
            await viewModel.bootstrap()
            XCTAssertFalse(viewModel.statusIsError, viewModel.statusMessage)
        }
        let coordinator = HealthKitBackgroundDeliveryCoordinator(healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("Unexpected native HealthKit query") }, stopQuery: { _ in },
            enableDelivery: { _, completion in completion(false, nil) }, disableDelivery: { _ in })
        let platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} },
            healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator)
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
        #endif
    }
}

private enum Issue63KnownWindowMode: CaseIterable, Equatable, Sendable {
    case missingKnownDay, fullObservedWindow, neverObservedBlank
}

private enum Issue63KnownWindowPhase: String, Sendable {
    case seed, foreground, partial, restore
}

private func issue63KnownWindowRequire(
    _ condition: Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line
) throws {
    _ = try XCTUnwrap(condition ? true : nil, message, file: file, line: line)
}

private struct Issue63KnownWindowManifest: Decodable {
    struct Repair: Decodable {
        let start: Date
        let end: Date
        let sequence: UInt64
    }
    let nextSequence: UInt64
    let projectionRepairs: [String: [Repair]]?
}

private final class Issue63KnownWindowTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func record(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        events.append(event)
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

@MainActor
private final class Issue63KnownWindowFixture {
    static let typeCode = "basal_energy"
    let root: URL
    let suiteName = "Issue63KnownWindow.\(UUID().uuidString)"
    let token = MemoryReceiverTokenStore()
    let backup = MemoryReceiverTokenStore()
    let pendingPairing = MemoryReceiverTokenStore()
    let installation = MemoryReceiverTokenStore()
    let cancellation = MemoryReceiverTokenStore()
    let recorder = PayloadFenceNetworkRecorder()
    let trace = Issue63KnownWindowTrace()
    let mode: Issue63KnownWindowMode
    let a: Date
    let b: Date
    let today: Date
    let seedAnchor: String
    let partialAnchor: String
    private(set) var binding = ""
    var phase = Issue63KnownWindowPhase.seed
    var sessions: [URLSession] = []
    var runtimes: [HealthBridgeCompanionApplicationRuntime] = []
    var authorizationRequests: [[String]] = []
    var ownersStarted = 0
    var ownersFinished = 0

    var rawKind: String {
        GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: Self.typeCode)
    }

    init(mode: Issue63KnownWindowMode) throws {
        self.mode = mode
        let calendar = Calendar.current
        today = calendar.startOfDay(for: Date())
        a = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: today))
        b = try XCTUnwrap(calendar.date(byAdding: .day, value: -4, to: today))
        seedAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 101))
        partialAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 102))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Issue63KnownWindow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let savedSettings = settings(defaults)
        try savedSettings.save(receiverURLString: "https://synthetic.example.test/v1/batches",
            bearerToken: "synthetic-known-window-credential", rotateBindingID: true)
        binding = try XCTUnwrap(savedSettings.receiverBindingID)
        try BackgroundSyncSettingsStore(userDefaults: defaults).setEnabledDurably(true)
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes))
        let entry = try XCTUnwrap(HealthKitTypeCatalog.entry(for: Self.typeCode))
        try issue63KnownWindowRequire(entry.aggregation == .sum
            && HealthKitTypeCatalog.healthType(from: entry).category == .activity
            && HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(Self.typeCode),
            "SETUP: supported generic cumulative activity dispatch is required.")
    }

    func settings(_ defaults: UserDefaults) -> ReceiverSettingsStore {
        ReceiverSettingsStore(userDefaults: defaults, tokenStore: token,
            preCutoverBackupStore: backup, synchronize: { true })
    }

    func pending() throws -> [String: Int] {
        try BackgroundSyncSettingsStore(userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)))
            .loadPendingObserverTypeCodeGenerations()
    }

    func cursor(_ kind: String) throws -> String? {
        try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
            .cursorValue(receiverBindingID: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: kind)
    }

    func repairs() throws -> [Issue63KnownWindowManifest.Repair] {
        let path = root.appendingPathComponent("outbox/.fifo-sequence")
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let state = try JSONDecoder().decode(Issue63KnownWindowManifest.self, from: Data(contentsOf: path))
        return state.projectionRepairs?[binding + "\n" + HealthBridgeAppleHealthSource.phone.sourceKey + "\n" + Self.typeCode] ?? []
    }

    func reservedSequence() throws -> UInt64 {
        let state = try JSONDecoder().decode(Issue63KnownWindowManifest.self,
            from: Data(contentsOf: root.appendingPathComponent("outbox/.fifo-sequence")))
        try issue63KnownWindowRequire(state.nextSequence > 1, "SETUP: observation must be durably reserved before reading.")
        return state.nextSequence - 1
    }

    func dailySamples(since index: Int = 0) throws -> [HealthBridgeSample] {
        try recorder.acceptedPayloads.dropFirst(index).flatMap {
            try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0).samples
        }.filter { $0.typeCode == Self.typeCode && $0.metadata["sample_kind"] == "daily_aggregate" }
    }

    func recordState(_ label: String) throws {
        let intervals = try repairs().map {
            "(\($0.start.timeIntervalSince(a)),\($0.end.timeIntervalSince(a)),\($0.sequence))"
        }.joined(separator: ",")
        trace.record("\(label): repairs=[\(intervals)] pending=\(try pending().values.sorted()) accepted=\(recorder.acceptedPayloads.count)")
    }

    func assertFresh() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        try issue63KnownWindowRequire(try cursor(rawKind) == nil
            && cursor(GenericQuantitySyncBatchFactory.anchoredCursorKind(for: Self.typeCode)) == nil
            && cursor(DailyActivityAggregateSyncPolicy.cursorKind) == nil
            && repairs().isEmpty && pending().isEmpty
            && QuantityObservationStore(userDefaults: defaults).observedTypeCodes.isEmpty
            && !CoreLaneUploadProofStore(userDefaults: defaults).hasUploadedRecords(lane: .steps, receiverBindingID: binding)
            && !CoreLaneUploadProofStore(userDefaults: defaults).hasUploadedRecords(lane: .workouts, receiverBindingID: binding),
            "SETUP: fresh stores must contain no manufactured progress, proof, history or repair.")
        trace.record("fresh.no-progress.ok")
    }

    func readRaw(type: String, anchor: String?, start: Date?, now: Date) throws -> HealthKitAnchoredQuantityChanges {
        try issue63KnownWindowRequire(type == Self.typeCode, "SETUP: unexpected selected raw type.")
        try issue63KnownWindowRequire(try cursor(rawKind) == anchor, "SETUP: reader must use the actual ACK-owned automatic cursor.")
        let days: [Date]
        let next: String
        switch phase {
        case .seed, .foreground:
            if anchor == nil {
                try issue63KnownWindowRequire(phase == .seed, "SETUP: foreground entry cannot manufacture a raw baseline.")
                days = mode == .neverObservedBlank ? [a] : [a, b]
                next = seedAnchor
                if let start {
                    try issue63KnownWindowRequire(start <= a.addingTimeInterval(3_600), "SETUP: raw seed must lie within the requested history.")
                }
            } else {
                try issue63KnownWindowRequire(anchor == seedAnchor, "SETUP: seed re-entry must use its earned anchor.")
                days = []
                next = seedAnchor
            }
        case .partial:
            try issue63KnownWindowRequire(anchor == seedAnchor || anchor == partialAnchor,
                "SETUP: partial collection requires previously ACKed generic raw progress.")
            days = anchor == seedAnchor ? [a] : []
            next = partialAnchor
        case .restore:
            try issue63KnownWindowRequire(anchor == partialAnchor, "SETUP: cold launch must retain the earned partial raw anchor.")
            days = []
            next = partialAnchor
        }
        let order = try reservedSequence()
        trace.record("\(phase.rawValue).raw.read: records=\(days.count) order=\(order) anchorKnown=\(anchor != nil)")
        if !days.isEmpty {
            try armACK(daily: false, order: order)
        }
        let samples = try days.map { day in
            HealthKitQuantitySampleSummary(
                uuid: try XCTUnwrap(UUID(uuidString: day == a
                    ? "00000000-0000-0000-0000-000000006301" : "00000000-0000-0000-0000-000000006302")),
                typeCode: type, start: day.addingTimeInterval(3_600), end: day.addingTimeInterval(3_660),
                value: phase == .partial ? 7 : 6)
        }
        return HealthKitAnchoredQuantityChanges(typeCode: type, samples: samples, deletedSamples: [],
            anchorCursorValue: next, windowStart: start ?? a, windowEnd: now)
    }

    func readDaily(types: [String], start: Date, end: Date, calendar: Calendar) throws -> [HealthKitDailyActivityAggregate] {
        try issue63KnownWindowRequire(types == [Self.typeCode], "SETUP: unexpected merged statistics type.")
        let before = try repairs()
        if phase == .partial {
            let old = try dailySamples().filter { $0.startTime == HealthBridgeUTCFormatter.string(from: b) }
            try issue63KnownWindowRequire(before.count == 1 && before[0].start == a
                && before[0].end == calendar.date(byAdding: .day, value: 1, to: a),
                "SETUP: only A has a pending raw repair; B must not be pre-seeded.")
            try issue63KnownWindowRequire(mode == .neverObservedBlank ? old.isEmpty : old.last?.value == 6,
                "SETUP: B must have the intended genuinely observed or never-observed history.")
            try issue63KnownWindowRequire(start <= a
                && calendar.date(byAdding: .day, value: 1, to: b).map { $0 <= end } == true,
                "SETUP: the actual partial statistics interval must contain complete A and B.")
            trace.record("partial.A-only.no-B-repair.window-AB.ok")
        }
        if phase == .restore {
            try issue63KnownWindowRequire(before.count == 1 && before[0].start == b && start <= b,
                "F3: recent cursor advancement must not strand the omitted known day.")
            trace.record("restore.query-reaches-B.ok")
        }
        var days: [Date]
        if mode == .fullObservedWindow {
            days = []
            var day = calendar.startOfDay(for: start)
            while day < calendar.startOfDay(for: end) {
                days.append(day)
                day = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
            }
        } else if mode == .neverObservedBlank {
            days = [a]
        } else {
            switch phase {
            case .seed, .foreground: days = [a, b]
            case .partial: days = [a]
            case .restore: days = [b]
            }
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let values = try days.map { day in
            let next = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
            try issue63KnownWindowRequire(day >= start && next <= end, "SETUP: completed values must lie within the real requested window.")
            return HealthKitDailyActivityAggregate(typeCode: Self.typeCode, dayStart: day, dayEnd: next,
                value: phase == .partial ? 7 : (phase == .restore ? 9 : 6), isComplete: true,
                calendarDay: formatter.string(from: day), timeZoneIdentifier: calendar.timeZone.identifier)
        }
        trace.record("\(phase.rawValue).daily.read: startFromA=\(start.timeIntervalSince(a)) endFromA=\(end.timeIntervalSince(a)) records=\(values.count)")
        try armACK(daily: true, order: reservedSequence())
        return values
    }

    func armACK(daily: Bool, order: UInt64) throws {
        let root = self.root, binding = self.binding, suiteName = self.suiteName
        let type = Self.typeCode, phase = self.phase, mode = self.mode
        let a = self.a, b = self.b, trace = self.trace, rawKind = self.rawKind
        let oldRaw = try cursor(rawKind), oldDaily = try cursor(DailyActivityAggregateSyncPolicy.cursorKind)
        let admitted = try pending()
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        recorder.setBeforeResponse { bytes, _ in
            do {
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
                let slot = try XCTUnwrap(batch.sync.cursors.first { $0.cursorKind == DailyProjectionObservation.cursorPrefix + type })
                let observation = try JSONDecoder().decode(Issue63ObservationWire.self, from: Data(slot.cursorValue.utf8))
                try issue63KnownWindowRequire(observation.sequence == order
                    && (observation.statisticsWindow != nil) == daily
                    && batch.deletedRecords.isEmpty
                    && batch.samples.allSatisfy {
                        $0.typeCode == type && $0.metadata["sample_kind"] == (daily ? "daily_aggregate" : "raw_quantity")
                    },
                    "SETUP: real encoded generic payload must match its reserved read, without Steps cleanup tombstones.")
                let head = try XCTUnwrap(FileOutbox(directory: root.appendingPathComponent("outbox")).pendingItems().first)
                try issue63KnownWindowRequire(try Data(contentsOf: head.fileURL) == bytes,
                    "SETUP: inspected bytes must be the actual durable FIFO head.")
                let cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
                try issue63KnownWindowRequire(try cursors.cursorValue(receiverBindingID: binding, sourceKey: source, cursorKind: rawKind) == oldRaw
                    && cursors.cursorValue(receiverBindingID: binding, sourceKey: source, cursorKind: DailyActivityAggregateSyncPolicy.cursorKind) == oldDaily,
                    "SETUP: a payload cannot advance its checkpoint before actual ACK.")
                let pending = try BackgroundSyncSettingsStore(userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)))
                    .loadPendingObserverTypeCodeGenerations()
                try issue63KnownWindowRequire(pending == admitted && (phase == .foreground || pending[type] != nil),
                    "SETUP: matching observer generation must remain pending before actual ACK.")
                let state = try JSONDecoder().decode(Issue63KnownWindowManifest.self,
                    from: Data(contentsOf: root.appendingPathComponent("outbox/.fifo-sequence")))
                let repairs = state.projectionRepairs?[binding + "\n" + source + "\n" + type] ?? []
                if phase == .partial {
                    try issue63KnownWindowRequire(repairs.contains { $0.start == a }
                        && repairs.allSatisfy { $0.start == a || (daily && mode == .missingKnownDay && $0.start == b) },
                        "SETUP: A stays pending before ACK; a new B obligation may only follow the partial result.")
                }
                if phase == .restore {
                    try issue63KnownWindowRequire(repairs.count == 1 && repairs[0].start == b,
                        "F3: B must remain pending before the real recollection ACK.")
                }
                if daily {
                    try issue63KnownWindowRequire(batch.samples.allSatisfy {
                        $0.metadata["aggregation_completeness"] == "complete" && $0.value.isFinite
                    }, "SETUP: only actual finite completed merged values may cover repair work.")
                }
                trace.record("\(phase.rawValue).\(daily ? "daily" : "raw").before-ACK.ok: order=\(order) repairs=\(repairs.count) pending=\(pending.values.sorted())")
            } catch {
                trace.record("SETUP.transport-inspection.failed")
                throw error
            }
        }
    }

    func makeRuntime() throws -> HealthBridgeCompanionApplicationRuntime {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw Issue63FixtureError.isolatedHostRequired
        #else
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PayloadFenceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        sessions.append(session)
        PayloadFenceURLProtocol.networkRecorder = recorder
        let viewModel = HealthBridgeCompanionViewModel(
            receiverClient: ReceiverClient(session: session), settingsStore: settings(defaults),
            pairingStateStore: ReceiverPairingStateStore(pendingStore: pendingPairing,
                installationIDStore: installation, cancellationStore: cancellation,
                installationIDGenerator: { "synthetic-known-window-installation" }),
            backgroundSyncStore: BackgroundSyncSettingsStore(userDefaults: defaults),
            automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore(fileURL: root.appendingPathComponent("diagnostics.json")),
            healthPermissionRequestStore: CompanionHealthPermissionRequestStore(userDefaults: defaults),
            healthHistoryDepthStore: HealthHistoryDepthSelectionStore(userDefaults: defaults),
            historicalBackfillStateStore: HealthHistoricalBackfillStateStore(userDefaults: defaults),
            quantityObservationStore: QuantityObservationStore(userDefaults: defaults),
            coreLaneUploadProofStore: CoreLaneUploadProofStore(userDefaults: defaults),
            outbox: try FileOutbox(directory: root.appendingPathComponent("outbox")),
            outboxDirectoryURL: root.appendingPathComponent("outbox"),
            cursorStore: try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json")),
            cursorStoreFileURL: root.appendingPathComponent("cursors.json"),
            sleepManifestStore: try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json")),
            sleepManifestFileURL: root.appendingPathComponent("sleep.json"),
            sleepResetEpochStore: SleepResetEpochStore(tokenStore: MemoryReceiverTokenStore(), epochFloorProvider: { 1 }),
            mailboxKeyStore: MailboxKeyStore(service: "synthetic.known-window", keychain: MemoryMailboxKeychain()),
            readAnchoredStepChanges: { _, _, _ in
                XCTFail("SETUP: unexpected Steps reader.")
                throw Issue63FixtureError.isolatedHostRequired
            },
            automaticSyncEligibleTypeCodesForTesting: [Self.typeCode],
            readDailyActivityAggregates: { try self.readDaily(types: $0, start: $1, end: $2, calendar: $3) },
            scheduleDirectBackgroundUploads: { .init() },
            cancelInheritedLegacyUploads: { BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true) },
            terminalBackgroundPayloadDrain: { true }, platformBackgroundPayloadDrain: { true },
            readAnchoredQuantityChanges: { try self.readRaw(type: $0, anchor: $1, start: $2, now: $3) },
            requestProjectionReadAuthorization: { types in
                try issue63KnownWindowRequire(self.phase == .foreground && types == [Self.typeCode],
                    "SETUP: only the explicit foreground daily seed requests authorization.")
                self.authorizationRequests.append(types)
                self.trace.record("foreground.authorization-request.injected")
            })
        let coordinator = HealthKitBackgroundDeliveryCoordinator(healthDataAvailable: { false },
            executeQuery: { _ in XCTFail("SETUP: unexpected real HealthKit query.") }, stopQuery: { _ in },
            enableDelivery: { _, completion in completion(false, nil) }, disableDelivery: { _ in })
        let platform = AutomaticSyncRuntime.Platform(scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
            setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in
                self.ownersStarted += 1
                let label = self.phase.rawValue
                self.trace.record("\(label).owner.started")
                return {
                    self.ownersFinished += 1
                    self.trace.record("\(label).owner.finished")
                }
            }, healthDataAvailable: { false }, backgroundDeliveryCoordinator: coordinator)
        let runtime = HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
        runtimes.append(runtime)
        return runtime
        #endif
    }

    func join(_ runtime: HealthBridgeCompanionApplicationRuntime) async throws {
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        try issue63KnownWindowRequire(!runtime.viewModel.automaticSyncOwnerIsActive
            && ownersStarted == ownersFinished, "SETUP: every started owner must be joined before changing phase.")
        try issue63KnownWindowRequire(!trace.snapshot.contains("SETUP.transport-inspection.failed"),
            "SETUP: transport preconditions failed; later product markers are not qualified.")
    }

    func stopAndJoin(_ runtime: HealthBridgeCompanionApplicationRuntime) async {
        let completion = runtime.automaticSyncRuntime.foregroundCatchUpCompletion()
        runtime.automaticSyncRuntime.stopAdmission()
        await completion?()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
    }

    func tearDown() async {
        for runtime in runtimes { await stopAndJoin(runtime) }
        runtimes.removeAll()
        XCTAssertEqual(ownersStarted, ownersFinished)
        XCTContext.runActivity(named: "Issue63 synthetic causal state transitions") { activity in
            let attachment = XCTAttachment(string: trace.snapshot.joined(separator: "\n"))
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        sessions.forEach { $0.invalidateAndCancel() }
        sessions.removeAll()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

extension HealthBridgeCompanionResetAdmissionTests {
    func testKnownDailyWindowRepairsOnlyMissingKnownDaysAcrossACKAndRestart() async throws {
        try await AppTestRow.run(Issue63KnownWindowMode.allCases) { mode, row in
            try await self.exerciseIssue63KnownWindow(row, mode)
        }
    }

    private func exerciseIssue63KnownWindow(_ row: AppTestRow, _ mode: Issue63KnownWindowMode) async throws {
        let fixture = try Issue63KnownWindowFixture(mode: mode)
        row.onCleanup { await fixture.tearDown() }
        var runtime: HealthBridgeCompanionApplicationRuntime? = try fixture.makeRuntime()
        try fixture.assertFresh()
        await runtime?.bootstrap()
        try await fixture.join(XCTUnwrap(runtime))
        try fixture.recordState("seed.accepted-and-owner-joined")
        try issue63KnownWindowRequire(try fixture.cursor(fixture.rawKind) == fixture.seedAnchor
            && fixture.repairs().isEmpty && fixture.pending().isEmpty
            && fixture.trace.snapshot.contains(where: { $0.hasPrefix("seed.daily.before-ACK.ok") }),
            "SETUP: natural launch must earn actual raw progress and retire all seeded repairs through ACK.")
        let initialB = try fixture.dailySamples().filter { $0.startTime == HealthBridgeUTCFormatter.string(from: fixture.b) }
        try issue63KnownWindowRequire(mode == .neverObservedBlank ? initialB.isEmpty : initialB.last?.value == 6,
            "SETUP: accepted seed must establish the intended known-B or never-observed-B control.")

        fixture.phase = .foreground
        let seededDaily = await runtime?.viewModel.syncDailyActivityAggregates(typeCodes: [Issue63KnownWindowFixture.typeCode])
        try await fixture.join(XCTUnwrap(runtime))
        try issue63KnownWindowRequire(seededDaily == true && fixture.authorizationRequests == [[Issue63KnownWindowFixture.typeCode]]
            && (try fixture.repairs()).isEmpty && (try fixture.pending()).isEmpty,
            "SETUP: explicit foreground daily ACK must finish the real seed without injected progress.")
        let seedDailyCursor = try XCTUnwrap(fixture.cursor(DailyActivityAggregateSyncPolicy.cursorKind))
        let seedDate = try XCTUnwrap(HealthBridgeUTCFormatter.date(from: seedDailyCursor))
        try issue63KnownWindowRequire(seedDate >= fixture.today, "SETUP: daily progress must already be recent while B is outside the rolling overlap.")
        try fixture.recordState("foreground.seed-checkpoint.accepted")
        // The production clock has whole-second precision. Age only the earned checkpoint
        // so the next ACK must advance it even when both passes run in the same second.
        let prior = seedDate.addingTimeInterval(-2)
        let dailyKind = DailyActivityAggregateSyncPolicy.cursorKind
        try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
            .saveCursorValue(HealthBridgeUTCFormatter.string(from: prior), receiverBindingID: fixture.binding,
                             sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: dailyKind)
        XCTAssertEqual(try fixture.cursor(dailyKind), HealthBridgeUTCFormatter.string(from: prior))

        fixture.phase = .partial
        let active = try XCTUnwrap(runtime)
        let partialAcceptedStart = fixture.recorder.acceptedPayloads.count
        guard case .continueProcessing = active.viewModel.admitAutomaticSyncObserver(
            typeCode: Issue63KnownWindowFixture.typeCode, diagnosticRunID: UUID()) else {
            XCTFail("SETUP: supported durable observer admission failed.")
            return
        }
        let admitted = try fixture.pending()
        try issue63KnownWindowRequire(admitted.keys.sorted() == [Issue63KnownWindowFixture.typeCode],
            "SETUP: exactly the selected generic observer generation must be admitted.")
        await active.automaticSyncRuntime.runAutomaticSync(reason: .launchCatchUp)
        try await fixture.join(active)
        try fixture.recordState("partial.accepted-and-owner-joined")
        try issue63KnownWindowRequire(fixture.trace.snapshot.contains("partial.A-only.no-B-repair.window-AB.ok")
            && fixture.trace.snapshot.contains(where: { $0.hasPrefix("partial.daily.before-ACK.ok") }),
            "SETUP: partial read and actual ACK prerequisites were not reached; no F3 product RED is qualified.")
        let partialValues = try fixture.dailySamples(since: partialAcceptedStart)
        try issue63KnownWindowRequire(partialValues.contains {
            $0.startTime == HealthBridgeUTCFormatter.string(from: fixture.a) && $0.value == 7
        } && (mode == .fullObservedWindow || !partialValues.contains {
            $0.startTime == HealthBridgeUTCFormatter.string(from: fixture.b)
        }), "SETUP: actual accepted partial statistics must contain A=7 and the intended B omission.")
        let recent = try XCTUnwrap(HealthBridgeUTCFormatter.date(from: XCTUnwrap(fixture.cursor(DailyActivityAggregateSyncPolicy.cursorKind))))
        try issue63KnownWindowRequire(try fixture.cursor(fixture.rawKind) == fixture.partialAnchor
            && recent > prior && recent >= seedDate
            && FileOutbox(directory: fixture.root.appendingPathComponent("outbox")).pendingItems().isEmpty,
            "SETUP: observer ACK must earn partial raw progress and advance normal recent daily progress.")
        let expected = mode == .missingKnownDay ? [fixture.b] : []
        try issue63KnownWindowRequire(try fixture.repairs().map(\.start) == expected,
            "F3: A was ACKed; omitted known B needs a NEW obligation, but never-observed blank days do not.")
        try issue63KnownWindowRequire(try fixture.pending() == (mode == .missingKnownDay ? admitted : [:]),
            "F3: matching pending generation must survive exactly the missing-known-B obligation.")
        if mode == .missingKnownDay {
            await fixture.stopAndJoin(active)
            runtime = nil
            fixture.phase = .restore
            runtime = try fixture.makeRuntime()
            try fixture.recordState("cold.owner-created-before-bootstrap")
            try issue63KnownWindowRequire(try fixture.repairs().map(\.start) == expected
                && fixture.pending() == admitted,
                "F3: actual cold owner recreation must preserve known missing B and its pending generation.")
            let beforeRestore = fixture.recorder.acceptedPayloads.count
            // The newly available correction gets its own durable signal.
            try runtime?.viewModel.automaticSyncSettingsStore.markPendingObserverTypeCodes(
                [Issue63KnownWindowFixture.typeCode]
            )
            await runtime?.bootstrap()
            try await fixture.join(XCTUnwrap(runtime))
            try fixture.recordState("restore.accepted-and-owner-joined")
            let restoredB = try fixture.dailySamples(since: beforeRestore).filter {
                $0.startTime == HealthBridgeUTCFormatter.string(from: fixture.b)
            }
            try issue63KnownWindowRequire(fixture.trace.snapshot.contains("restore.query-reaches-B.ok")
                && fixture.trace.snapshot.contains(where: { $0.hasPrefix("restore.daily.before-ACK.ok") })
                && restoredB.map(\.value) == [9],
                "F3: only actual newer completed B=9 may discharge B, never nil-to-zero.")
        }
        try issue63KnownWindowRequire(try fixture.pending().isEmpty && fixture.repairs().isEmpty,
            "F3: every legitimate obligation must retire after actual completed ACK.")
        if mode == .neverObservedBlank {
            try issue63KnownWindowRequire(try !fixture.dailySamples().contains {
                $0.startTime == HealthBridgeUTCFormatter.string(from: fixture.b)
            }, "F3: never-observed B must remain blank, not an invented total or repair.")
        }
        try issue63KnownWindowRequire(fixture.authorizationRequests == [[Issue63KnownWindowFixture.typeCode]],
            "SETUP: automatic observer/launch opportunities must not request authorization.")
    }
}

enum ExchangeFailure: Error { case responseUnavailable, invalidPeer, pendingCleanupUnavailable }
