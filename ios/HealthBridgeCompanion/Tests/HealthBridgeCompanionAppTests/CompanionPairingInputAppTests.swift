import Combine
import Foundation
import XCTest
@testable import HealthBridgeCompanion

@MainActor
final class CompanionPairingInputAppTests: XCTestCase {
    func testColdLinkAdmission() async throws {
        let fixture = try NutritionFixture(directPairing: false)
        defer { fixture.cleanup() }
        func invitation(_ secret: String) -> Data {
            Data("""
            {
              "schema_id": "health_bridge.receiver_pairing_invitation.v2",
              "schema_version": "2.0.0",
              "label": "Synthetic receiver",
              "receiver_url": "http://127.0.0.1:8766/v1/batches",
              "redeem_url": "http://127.0.0.1:8766/v1/pairing/redeem",
              "invitation_secret": "synthetic-\(secret)",
              "expires_at": "2099-01-01T00:00:00Z"
            }
            """.utf8)
        }
        func link(_ name: String) throws -> URL {
            let payload = invitation(name).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(payload)"))
        }
        let pending = try fixture.pairing.stage(invitation: ReceiverPairingInvitation(jsonData: invitation("one")))
        let vm = try await fixture.makeViewModel(bootstrap: false)
        let generation = fixture.settings.receiverSettingsGenerationToken
        await vm.importPairingURL(try link("two"))
        XCTAssertTrue(vm.statusMessage.contains("A different pairing is already pending"))
        XCTAssertFalse(vm.canSendConnectionTest)
        XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(try fixture.pairing.loadPending(), pending)
        XCTAssertTrue(fixture.receiver.routes.isEmpty)

        await vm.importPairingURL(try link("one"))
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertEqual(fixture.receiver.routes, ["POST /v1/pairing/redeem"])
        XCTAssertEqual(try fixture.settings.loadBearerToken(), pending.deviceCredential)
        XCTAssertNil(try fixture.pairing.loadPending())
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testManualAddressSurvivesUnavailableRedeemWithoutTryingAnotherPath() async throws {
        for prefix in ["", "/a%2Fb/c%20d"] {
            let fixture = try NutritionFixture(directPairing: false)
            defer { fixture.cleanup() }
            let vm = try await fixture.makeViewModel()
            let origin = "http://127.0.0.1:8766"
            let batch = origin + prefix + "/v1/batches"
            vm.manualPairingServer = prefix.isEmpty ? origin : " \(batch) "
            vm.manualPairingCode = "abcde fghjk mnpqr"
            fixture.receiver.redeemStatus = 503

            await vm.redeemManualPairing()

            let pending = try XCTUnwrap(fixture.pairing.loadPending())
            XCTAssertEqual(pending.receiverURLString, batch)
            XCTAssertEqual(pending.redeemURLString, origin + prefix + "/v1/pairing/redeem")
            XCTAssertEqual(pending.invitationCode, "ABCDE-FGHJK-MNPQR")
            XCTAssertTrue(vm.hasPendingPairing)
            XCTAssertNil(fixture.settings.receiverBindingID)
            await vm.checkConnection()
            XCTAssertNil(vm.connectionCheckNotice)
            XCTAssertEqual(try fixture.pairing.loadPending(), pending)
            let route = "POST \(prefix)/v1/pairing/redeem"
            XCTAssertEqual(fixture.receiver.routes, [route])

            fixture.receiver.redeemStatus = 200
            await vm.retryPendingPairing()

            XCTAssertEqual(fixture.receiver.routes.filter { $0.hasPrefix("POST") }, [route, route])
            XCTAssertEqual(fixture.settings.receiverURLString, batch)
            XCTAssertEqual(try fixture.settings.loadBearerToken(), pending.deviceCredential)
            XCTAssertNil(try fixture.pairing.loadPending())
            XCTAssertFalse(vm.hasPendingPairing)
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            XCTAssertTrue(fixture.reads.isEmpty)
        }
    }

    func testInvalidServerAddressLeavesPairingAndQueueUntouched() async throws {
        let fixture = try NutritionFixture(directPairing: false)
        defer { fixture.cleanup() }
        let vm = try await fixture.makeViewModel()
        var ready = false
        let observation = vm.$manualPairingServer.combineLatest(vm.$manualPairingCode)
            .sink { server, code in ready = !server.isEmpty && !code.isEmpty }
        defer { observation.cancel() }
        vm.manualPairingServer = "receiver.example.test/private/v1/batches"
        vm.manualPairingCode = "abcde fghjk mnpqr"
        XCTAssertTrue(ready)
        await vm.redeemManualPairing()
        XCTAssertEqual(vm.pairingInputError, .invalidReceiverURL)
        XCTAssertTrue(try XCTUnwrap(vm.pairingInputCorrection).contains("https://"))
        XCTAssertNil(try fixture.pairing.loadPending())
        XCTAssertNil(fixture.settings.receiverBindingID)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(fixture.receiver.httpRequests, 0)
    }

    func testMalformedPasteAndMissingLinkExposeTypedErrorsWithoutPairing() async throws {
        for paste in [false, true].shuffled() {
            let fixture = try NutritionFixture(directPairing: false)
            defer { fixture.cleanup() }
            let viewModel = try await fixture.makeViewModel()
            if paste {
                viewModel.pairingImportText = "not-a-link"
                await viewModel.importPairingText()
                XCTAssertEqual(viewModel.pairingInputError, .invalidJSON)
                XCTAssertEqual(viewModel.pairingImportText, "not-a-link")
            } else {
                await viewModel.importPairingURL(try XCTUnwrap(URL(string: "healthbridge://pair")))
                XCTAssertEqual(viewModel.pairingInputError, .missingPayload)
            }
            XCTAssertNil(fixture.settings.receiverBindingID)
            XCTAssertFalse(viewModel.hasPendingPairing)
        }
    }

    func testPairedLegacyUpgradeWithoutOrderCanDisconnectAndEnrollAgain() async throws {
        try await exerciseLegacyDisconnect(interruptDrain: false)
        try await exerciseLegacyDisconnect(interruptDrain: true)
    }

    func testFreshEnrollmentAfterLegacyWorkoutOnlyAcknowledgment() async throws {
        try await exerciseLegacyDisconnect(interruptDrain: false, afterWorkout: true)
    }

    private func drainLegacyWorkout(_ fixture: NutritionFixture, binding: String) throws {
        let end = Date(timeIntervalSince1970: 1_780_000_000)
        let start = end.addingTimeInterval(-600)
        let workout = HealthKitWorkoutSummary(
            uuid: UUID(), workoutType: "walking", start: start, end: end,
            durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil
        )
        let batch = WorkoutSyncBatchFactory.makeWorkoutBatch(
            workouts: [workout], windowStart: start, windowEnd: end, generatedAt: end,
            cursorKind: WorkoutSyncBatchFactory.anchoredCursorKind
        )
        let ledger = try DirectUploadLedger(
            batches: [batch], generation: fixture.settings.receiverSettingsGenerationToken,
            generations: [:], checkpoints: []
        )
        let items = try fixture.outbox.enqueueSequence(
            [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: binding, direct: ledger
        )
        let finalizer = OutboxDeliveryCursorFinalizer(
            outbox: fixture.outbox, cursorStore: fixture.cursors,
            proofStore: CoreLaneUploadProofStore(userDefaults: fixture.defaults),
            pendingGenerationStore: BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
        )
        XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(
            itemID: XCTUnwrap(items.first).id, receiverBindingID: binding
        ))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        let bytes = try Data(contentsOf: fixture.outbox.directoryURL.appendingPathComponent(".fifo-sequence"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(manifest["nextSequence"] as? Int, 2)
        XCTAssertNil(manifest["observationNamespace"])
        for field in ["projectionHistory", "projectionRepairs", "projectionCompleted"] {
            XCTAssertTrue(try XCTUnwrap(manifest[field] as? [String: Any]).isEmpty)
        }
    }

    private func exerciseLegacyDisconnect(interruptDrain: Bool, afterWorkout: Bool = false) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let installation = NutritionTokenStore()
        let oldID = UUID().uuidString.lowercased()
        try installation.saveToken(oldID)
        let state = ReceiverPairingStateStore(
            pendingStore: NutritionTokenStore(), installationIDStore: installation,
            cancellationStore: NutritionTokenStore(), enrollmentStore: NutritionTokenStore(),
            canCreateInstallation: fixture.settings.receiverSettingsAreCleared
        )
        let oldBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        if afterWorkout { try drainLegacyWorkout(fixture, binding: oldBinding) }
        var drains = 0
        let vm = try await fixture.makeViewModel(
            pairingOverride: state, terminalBackgroundPayloadDrain: {
                drains += 1
                return !interruptDrain || drains > 1
            }
        )
        let checkpoint = fixture.outbox.observationURL
        XCTAssertTrue(vm.statusIsError)
        XCTAssertTrue(vm.canSendConnectionTest)
        XCTAssertFalse(vm.canSyncSleep)
        XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
        let synced = await vm.performManualSyncOpportunity(processPendingTypes: { false })
        XCTAssertFalse(synced)
        XCTAssertEqual(fixture.receiver.httpRequests, 0)
        XCTAssertTrue(fixture.reads.isEmpty)
        await vm.clearPendingOutbox()
        XCTAssertTrue(vm.statusIsError)
        XCTAssertEqual(fixture.settings.receiverBindingID, oldBinding)
        XCTAssertFalse(fixture.outbox.destructiveRecoveryIsRequested)

        if interruptDrain {
            guard case .rejected(_, 0, true) = await vm.disconnectReceiver() else {
                return XCTFail("An unfinished background drain must preserve the legacy connection")
            }
            XCTAssertEqual(drains, 1)
            XCTAssertEqual(fixture.settings.receiverBindingID, oldBinding)
            XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
        }

        let outcome = await vm.disconnectReceiver()
        XCTAssertEqual(outcome, .disconnected(pendingOutboxCount: 0))
        XCTAssertEqual(drains, interruptDrain ? 2 : 1)
        XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
        XCTAssertEqual(try state.existingInstallationID(), oldID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))

        vm.pairingImportText = invitationSetupMaterial
        XCTAssertTrue(vm.canImportPairingText)
        await vm.importPairingText()
        XCTAssertEqual(fixture.receiver.routes.filter { $0.hasSuffix("/v1/pairing/redeem") }.count, 1)
        XCTAssertNotEqual(try state.existingInstallationID(), oldID)
        XCTAssertNotEqual(try XCTUnwrap(fixture.settings.receiverBindingID), oldBinding)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpoint.path))
        XCTAssertTrue(vm.canSyncWorkouts)
        let owner = try FileOutbox.ObservationOwner(
            installationID: state.existingInstallationID(), receiverBindingID: XCTUnwrap(fixture.settings.receiverBindingID)
        )
        XCTAssertEqual(try fixture.outbox.reserveDailyProjectionObservation(for: owner).sequence, afterWorkout ? 2 : 1)
    }

    func testLegacyDirectCancellationRecoversAfterEitherMarkerWrite() async throws {
        enum Marker: CaseIterable { case intent, keychain, both }
        for marker in Marker.allCases {
            for retry in [false, true] {
                let fixture = try NutritionFixture()
                defer { fixture.cleanup() }
                let installation = NutritionTokenStore()
                let oldID = UUID().uuidString.lowercased()
                try installation.saveToken(oldID)
                let cancellation = NutritionTokenStore()
                func reopen() -> ReceiverPairingStateStore {
                    ReceiverPairingStateStore(
                        pendingStore: NutritionTokenStore(), installationIDStore: installation,
                        cancellationStore: cancellation, enrollmentStore: NutritionTokenStore(),
                        canCreateInstallation: fixture.settings.receiverSettingsAreCleared
                    )
                }
                let generation = try fixture.settings.invalidateReceiverSettingsGeneration()
                if marker != .keychain {
                    try fixture.settings.beginTerminalCancellationIntent(expectedGeneration: generation)
                }
                if marker != .intent {
                    try reopen().beginPendingCancellation(expectedGeneration: generation)
                }
                let state = reopen()
                var drains = 0
                let vm = try await fixture.makeViewModel(
                    pairingOverride: state, terminalBackgroundPayloadDrain: {
                        drains += 1
                        return !retry || drains > 1
                    }, reopenStorage: true
                )
                if retry {
                    XCTAssertTrue(vm.hasPendingPairing)
                    XCTAssertFalse(try fixture.settings.receiverSettingsAreCleared())
                    await vm.cancelPendingPairing()
                }
                XCTAssertEqual(drains, retry ? 2 : 1)
                XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
                XCTAssertNil(fixture.settings.terminalCancellationExpectedGeneration)
                XCTAssertFalse(try state.hasPendingCancellation())
                XCTAssertFalse(vm.hasPendingPairing)
                XCTAssertEqual(try state.existingInstallationID(), oldID)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
                XCTAssertEqual(fixture.receiver.httpRequests, 0)
                vm.pairingImportText = invitationSetupMaterial
                XCTAssertTrue(vm.canImportPairingText)
                await vm.importPairingText()
                XCTAssertNotEqual(try state.existingInstallationID(), oldID)
                XCTAssertTrue(vm.canSyncSleep)
            }
        }
    }

    func testLegacyDirectCancellationRechecksBothMarkersAfterDrain() async throws {
        for changeIntent in [false, true] {
            let fixture = try NutritionFixture()
            defer { fixture.cleanup() }
            let installation = NutritionTokenStore()
            try installation.saveToken(UUID().uuidString.lowercased())
            let state = ReceiverPairingStateStore(
                pendingStore: NutritionTokenStore(), installationIDStore: installation,
                cancellationStore: NutritionTokenStore(), enrollmentStore: NutritionTokenStore(),
                canCreateInstallation: fixture.settings.receiverSettingsAreCleared
            )
            let stale = fixture.settings.receiverSettingsGenerationToken
            let generation = try fixture.settings.invalidateReceiverSettingsGeneration()
            let original = try fixture.settings.currentConnectionRecordV2()
            try fixture.settings.beginTerminalCancellationIntent(expectedGeneration: generation)
            try state.beginPendingCancellation(expectedGeneration: generation)
            var drained = false
            let vm = try await fixture.makeViewModel(
                pairingOverride: state, terminalBackgroundPayloadDrain: {
                    do {
                        if changeIntent {
                            try fixture.settings.beginTerminalCancellationIntent(expectedGeneration: stale)
                        } else {
                            try state.beginPendingCancellation(expectedGeneration: stale)
                        }
                        drained = true
                        return true
                    } catch { return false }
                }
            )
            XCTAssertTrue(drained)
            XCTAssertTrue(vm.hasPendingPairing)
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
        }
    }

    func testLegacyDisconnectRechecksTheEmptyQueueAfterDrain() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let installation = NutritionTokenStore()
        try installation.saveToken(UUID().uuidString.lowercased())
        let state = ReceiverPairingStateStore(
            pendingStore: NutritionTokenStore(), installationIDStore: installation,
            cancellationStore: NutritionTokenStore(), enrollmentStore: NutritionTokenStore(),
            canCreateInstallation: fixture.settings.receiverSettingsAreCleared
        )
        let original = try fixture.settings.currentConnectionRecordV2()
        let vm = try await fixture.makeViewModel(
            pairingOverride: state, terminalBackgroundPayloadDrain: {
                // A restored writer made the empty-queue preflight stale.
                let late = try? fixture.outbox.enqueue(Data("synthetic".utf8), receiverIdentity: "another-binding")
                return late != nil
            }
        )
        guard case .rejected = await vm.disconnectReceiver() else {
            return XCTFail("Disconnect must recheck the queue after the drain")
        }
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), original)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.receiverIdentity), ["another-binding"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.observationURL.path))
    }

    func testDisconnectCannotReauthorizeAnImportedDeviceToken() async throws {
        for manual in [false, true] {
            for sameRoute in [false, true] {
                let fixture = try NutritionFixture()
                defer { fixture.cleanup() }
                let vm = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: { true })
                let route = sameRoute ? fixture.settings.receiverURLString : "http://127.0.0.1:8766/v1/batches"
                let oldToken = try fixture.settings.loadBearerToken()
                let installation = try fixture.pairing.existingInstallationID()
                await vm.syncSupportedQuantityMetrics()
                XCTAssertTrue(try fixture.outbox.hasIssuedObservation())
                _ = await vm.disconnectReceiver()
                XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
                let requests = fixture.receiver.httpRequests
                if manual {
                    vm.receiverURLString = route
                    vm.bearerToken = oldToken
                    await vm.saveReceiverSettings()
                } else {
                    vm.pairingImportText = legacySetupMaterial
                        .replacingOccurrences(of: "http://127.0.0.1:8766/v1/batches", with: route)
                        .replacingOccurrences(of: "synthetic-pairing-token", with: oldToken)
                    await vm.importPairingText()
                }
                XCTAssertTrue(vm.statusIsError)
                XCTAssertFalse(vm.receiverSettingsSaved)
                XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
                XCTAssertEqual(try fixture.pairing.existingInstallationID(), installation)
                XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation())
                XCTAssertEqual(fixture.receiver.httpRequests, requests)
            }
        }
    }

    func testImportedBundleBlocksSleepObserverUntilEnrollment() async throws {
        try await exerciseImportedConnection(type: HealthBridgeHealthType.sleepAnalysis.typeCode)
    }

    func testImportedManualBindingRoundTripsWithoutSchedulingWorkouts() async throws {
        try await exerciseImportedConnection(type: HealthBridgeHealthType.workouts.typeCode)
    }

    private func exerciseImportedConnection(type: String) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let store = BackgroundSyncSettingsStore(userDefaults: fixture.defaults)
        try store.setEnabledDurably(true)
        CompanionHealthPermissionRequestStore(userDefaults: fixture.defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
        var reads = 0
        func open(reopen: Bool) async throws -> HealthBridgeCompanionViewModel {
            try await fixture.makeViewModel(
                backgroundSyncStore: store, eligibleTypeCodes: [type],
                readAnchoredWorkoutChanges: { _, start, now in
                    reads += 1
                    let begin = now.addingTimeInterval(-600)
                    let workout = HealthKitWorkoutSummary(
                        uuid: UUID(), workoutType: "walking", start: begin, end: now,
                        durationSeconds: 600, activeEnergyKcal: nil, distanceMeters: nil
                    )
                    return HealthKitAnchoredWorkoutChanges(
                        workouts: [workout], deletedWorkouts: [], anchorCursorValue: fixture.anchor,
                        windowStart: start ?? begin, windowEnd: now
                    )
                },
                readAnchoredSleepChanges: { _, _, now in
                    reads += 1
                    return HealthKitAnchoredSleepChanges(addedSamples: [
                        HealthKitSleepChildSample(uuid: UUID(), stage: "core", start: now.addingTimeInterval(-3600), end: now)
                    ], deletedSamples: [], anchorCursorValue: fixture.anchor, receivedAt: now)
                }, terminalBackgroundPayloadDrain: { true }, reopenStorage: reopen
            )
        }
        let initial = try await open(reopen: false)
        XCTAssertTrue(initial.automaticSyncRuntimeIsReady)
        let original = try XCTUnwrap(fixture.settings.receiverBindingID)
        let sleep = type == HealthBridgeHealthType.sleepAnalysis.typeCode
        if sleep {
            initial.pairingImportText = legacySetupMaterial
            await initial.importPairingText()
        } else {
            initial.receiverURLString = "http://127.0.0.1:8766/v1/batches"
            initial.bearerToken = "synthetic-replacement"
            await initial.saveReceiverSettings()
        }
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        XCTAssertNotEqual(binding, original)
        let vm = sleep ? initial : try await open(reopen: true)
        XCTAssertTrue(vm.receiverSettingsSaved)
        XCTAssertTrue(vm.canSendConnectionTest)
        XCTAssertFalse(vm.canRunPrimaryAction)
        XCTAssertNil(try fixture.settings.directProcessingConnection())
        XCTAssertFalse(vm.automaticSyncRuntimeIsReady)
        XCTAssertFalse(vm.canSyncSleep)
        XCTAssertFalse(vm.canSyncWorkouts)
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: vm, automaticSyncPlatform: .init(
                scheduleRefresh: { _ in }, cancelRefresh: {}, consumeRefresh: {},
                setUploadAdmission: { _ in }, beginBackgroundOwner: { _ in {} }, healthDataAvailable: { false }
            )
        )
        fixture.receiver.status = 403
        try store.markPendingObserverTypeCodes([type])
        let pending = try store.loadPendingObserverTypeCodeGenerations()
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observerBatch(typeCodes: [type]))
        await runtime.automaticSyncRuntime.cancelAndWait()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(try store.loadPendingObserverTypeCodeGenerations(), pending)
        if sleep {
            _ = await vm.syncRecentSleepSessions()
        } else {
            _ = await vm.syncAnchoredWorkoutChanges()
        }
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(fixture.receiver.batches.isEmpty)
        XCTAssertTrue(try FileOutbox(directory: fixture.outbox.directoryURL).pendingItems().isEmpty)
        let journal = try FileSleepSyncManifestStore(fileURL: fixture.root.appendingPathComponent("sleep.json"))
        XCTAssertNil(try journal.loadPendingTransition())
        let description = try BackgroundOutboxTaskDescriptor.taskDescription(
            forItemID: "synthetic", receiverGeneration: fixture.settings.receiverSettingsGenerationToken,
            receiverBindingID: binding
        )
        XCTAssertEqual(BackgroundOutboxTaskDescriptor.receiverBindingID(fromTaskDescription: description), binding)

        fixture.receiver.status = 202
        vm.pairingImportText = invitationSetupMaterial
        XCTAssertTrue(vm.canImportPairingText)
        await vm.importPairingText()
        await runtime.automaticSyncRuntime.cancelAndWait()
        await vm.waitForBootstrapAndForegroundWork()
        XCTAssertNotEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertTrue(vm.canSyncWorkouts)
        XCTAssertTrue(vm.canSyncSleep)
        XCTAssertNoThrow(try FileOutbox(directory: fixture.outbox.directoryURL).reserveDailyProjectionObservation())
    }

    func testInterruptedPromotionRefreshesSleepSourceInSameViewModel() async throws {
        final class Pending: ReceiverTokenStoring {
            var value = ""
            var interrupt = true
            func loadToken() -> String { value }
            func saveToken(_ token: String) throws {
                if token.isEmpty, interrupt {
                    interrupt = false
                    throw CocoaError(.fileWriteNoPermission)
                }
                value = token
            }
        }
        let fixture = try NutritionFixture(directPairing: false)
        defer { fixture.cleanup() }
        let installation = NutritionTokenStore()
        let oldID = UUID().uuidString.lowercased()
        try installation.saveToken(oldID)
        let state = ReceiverPairingStateStore(
            pendingStore: Pending(), installationIDStore: installation, cancellationStore: NutritionTokenStore(),
            enrollmentStore: NutritionTokenStore(), canCreateInstallation: fixture.settings.receiverSettingsAreCleared
        )
        let vm = try await fixture.makeViewModel(
            pairingOverride: state, readAnchoredSleepChanges: { _, _, now in
                HealthKitAnchoredSleepChanges(addedSamples: [
                    HealthKitSleepChildSample(uuid: UUID(), stage: "core", start: now.addingTimeInterval(-3600), end: now)
                ], deletedSamples: [], anchorCursorValue: fixture.anchor, receivedAt: now)
            }, terminalBackgroundPayloadDrain: { true }
        )
        vm.manualPairingServer = "http://127.0.0.1:8766"
        vm.manualPairingCode = "abcde fghjk mnpqr"
        await vm.redeemManualPairing()
        let staged = try XCTUnwrap(state.loadPending())
        XCTAssertNotEqual(staged.installationID, oldID)
        XCTAssertEqual(try fixture.settings.loadBearerToken(), staged.deviceCredential)
        let committed = try fixture.settings.currentConnectionRecordV2()
        await vm.retryPendingPairing()
        XCTAssertNil(try state.loadPending())
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), committed)
        XCTAssertEqual(fixture.receiver.routes.filter { $0.hasSuffix("/v1/pairing/redeem") }.count, 1)
        _ = await vm.syncRecentSleepSessions()
        let batch = try XCTUnwrap(fixture.receiver.batches.last)
        XCTAssertFalse(batch.sleepSessions.isEmpty)
        let expected = "apple_health.phone.\(staged.installationID.lowercased())"
        XCTAssertEqual(batch.sources.map(\.sourceKey), [expected])
        XCTAssertTrue(batch.sleepSessions.allSatisfy { $0.sourceKey == expected })
    }

    func testManualCodeErrorReplacesPasteErrorAndSuccessfulRetryClearsIt() async throws {
        let fixture = try NutritionFixture(directPairing: false)
        defer { fixture.cleanup() }
        let viewModel = try await fixture.makeViewModel()
        viewModel.pairingImportText = "not-a-link"
        await viewModel.importPairingText()
        XCTAssertEqual(viewModel.pairingInputError, .invalidJSON)
        viewModel.manualPairingServer = "http://127.0.0.1:8765"
        viewModel.manualPairingCode = "bad"
        await viewModel.redeemManualPairing()
        XCTAssertEqual(viewModel.pairingInputError, .invalidInvitationCode)
        XCTAssertNil(fixture.settings.receiverBindingID)

        viewModel.pairingImportText = invitationSetupMaterial

        await viewModel.importPairingText()

        XCTAssertNil(viewModel.pairingInputError)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertFalse(viewModel.statusIsError)
    }

    func testLegacyReplacementShowsCleanupFailureAndClearsItOnRetry() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let originalBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let drainCanFinish = MainActorBox(false)
        weak var observedViewModel: HealthBridgeCompanionViewModel?
        let viewModel = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: {
            if drainCanFinish.value {
                XCTAssertNil(observedViewModel?.setupLinkReplacementFailure)
            }
            return drainCanFinish.value
        })
        observedViewModel = viewModel
        viewModel.pairingImportText = legacySetupMaterial

        await viewModel.importPairingText()

        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertEqual(fixture.settings.receiverBindingID, originalBinding)
        XCTAssertFalse(viewModel.hasPendingPairing)
        XCTAssertNil(viewModel.pairingInputCorrection)
        XCTAssertFalse(viewModel.isPairing)
        let failure = try XCTUnwrap(viewModel.setupLinkReplacementFailure)
        XCTAssertTrue(failure.contains("Background upload cleanup"))
        XCTAssertTrue(failure.contains("saved connection was not replaced"))
        XCTAssertFalse(failure.contains("synthetic-pairing-token"))
        XCTAssertNil(viewModel.connectionCheckNotice)

        await viewModel.checkConnection()
        XCTAssertEqual(viewModel.connectionCheckNotice?.isError, false)
        XCTAssertEqual(viewModel.setupLinkReplacementFailure, failure)

        drainCanFinish.value = true
        await viewModel.importPairingText()

        XCTAssertNil(viewModel.setupLinkReplacementFailure)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertNotEqual(try XCTUnwrap(fixture.settings.receiverBindingID), originalBinding)
        let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
        XCTAssertThrowsError(try reopened.reserveDailyProjectionObservation()) { error in
            XCTAssertEqual(error as? ReceiverPairingStateError, .enrollmentRequired)
        }
    }

    func testReplacementDoesNotPromoteSupersededCommit() async throws {
        for material in [legacySetupMaterial, invitationSetupMaterial].shuffled() {
            try await assertReplacementDoesNotPromoteSupersededCommit(material)
        }
    }

    func testManualSaveClearsReplacementWarningOnlyAfterVerifiedBindingChange() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let drainReady = MainActorBox(false)
        let (model, warning) = try await makeReplacementWarning(fixture) { drainReady.value }
        let original = try XCTUnwrap(fixture.settings.receiverBindingID)
        let oldURL = fixture.settings.receiverURLString
        let oldToken = try fixture.settings.loadBearerToken()
        let newURL = "http://127.0.0.1:9173/v1/batches"
        model.receiverURLString = newURL
        model.bearerToken = "synthetic-manual-change"
        await model.saveReceiverSettings()
        XCTAssertTrue(model.statusIsError)
        XCTAssertEqual(fixture.settings.receiverBindingID, original)
        XCTAssertEqual(model.setupLinkReplacementFailure, warning)

        drainReady.value = true
        model.receiverURLString = oldURL
        model.bearerToken = oldToken
        await model.saveReceiverSettings()
        XCTAssertFalse(model.statusIsError)
        XCTAssertEqual(fixture.settings.receiverBindingID, original)
        XCTAssertEqual(model.setupLinkReplacementFailure, warning)

        model.receiverURLString = newURL
        model.bearerToken = "synthetic-manual-change"
        await model.saveReceiverSettings()
        XCTAssertFalse(model.statusIsError)
        XCTAssertTrue(model.receiverSettingsSaved)
        XCTAssertNotEqual(try XCTUnwrap(fixture.settings.receiverBindingID), original)
        XCTAssertEqual(fixture.settings.receiverURLString, newURL)
        XCTAssertEqual(try fixture.settings.loadBearerToken(), "synthetic-manual-change")
        XCTAssertNil(model.setupLinkReplacementFailure)
        XCTAssertThrowsError(try fixture.outbox.reserveDailyProjectionObservation())
    }

    func testConfirmedPrivateResetClearsReplacementWarningAndKeepsSavedReceiver() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let drainCanFinish = MainActorBox(false)
        weak var observedViewModel: HealthBridgeCompanionViewModel?
        let (viewModel, warning) = try await makeReplacementWarning(fixture) {
            if drainCanFinish.value {
                XCTAssertNotNil(observedViewModel?.setupLinkReplacementFailure)
            }
            return drainCanFinish.value
        }
        observedViewModel = viewModel
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let payload = try fixture.enqueueMixed()
        XCTAssertEqual(viewModel.setupLinkReplacementFailure, warning)

        drainCanFinish.value = true
        await viewModel.clearPendingOutbox()

        XCTAssertFalse(viewModel.statusIsError)
        XCTAssertTrue(viewModel.statusMessage.contains("Cleared 1 queued upload(s)"))
        let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
        XCTAssertNil(try reopened.pendingItem(id: payload.id))
        XCTAssertFalse(reopened.destructiveRecoveryIsRequested)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNil(viewModel.pairingInputCorrection)
        XCTAssertNil(viewModel.setupLinkReplacementFailure)
    }

    func testIncompletePrivateResetKeepsReplacementWarningAndQueue() async throws {
        enum Outcome: CaseIterable { case failed, deferred, unconfirmed }
        for outcome in Outcome.allCases.shuffled() {
            let fixture = try NutritionFixture()
            defer { fixture.cleanup() }
            var drains = 0
            let (viewModel, warning) = try await makeReplacementWarning(fixture) {
                drains += 1
                // Only the confirmed failure reaches storage after the first (replacement) drain.
                return outcome == .failed && drains > 1
            }
            let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
            let payload = try fixture.enqueueMixed()
            let bytes = try Data(contentsOf: payload.fileURL)
            if outcome == .unconfirmed {
                await viewModel.retryPrivateStorage()
                await viewModel.checkConnection()
                XCTAssertEqual(drains, 1, "Only the attempted replacement may drain")
                XCTAssertNotNil(try fixture.outbox.pendingItem(id: payload.id))
            } else {
                if outcome == .failed {
                    // Block durable invalidation of the transfer evidence.
                    try Data().write(to: fixture.acceptedTransferResetEpochURL.deletingLastPathComponent())
                }
                await viewModel.clearPendingOutbox()
                XCTAssertTrue(viewModel.statusIsError)
                XCTAssertTrue(viewModel.statusMessage.contains(outcome == .failed
                    ? "Clearing queued uploads failed" : "iOS is still finalizing a background transfer"))
            }
            XCTAssertEqual(FileOutbox.destructiveRecoveryIsRequested(directory: fixture.outbox.directoryURL),
                           outcome != .unconfirmed)
            XCTAssertEqual(try Data(contentsOf: payload.fileURL), bytes)
            XCTAssertTrue(viewModel.receiverSettingsSaved)
            XCTAssertEqual(fixture.settings.receiverBindingID, binding)
            XCTAssertEqual(viewModel.setupLinkReplacementFailure, warning)
        }
    }

    func testBootstrapFinishesDeferredResetAndClearsReplacementWarning() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let drainCanFinish = MainActorBox(false)
        let (viewModel, warning) = try await makeReplacementWarning(fixture) { drainCanFinish.value }
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let payload = try fixture.enqueueMixed()

        await viewModel.clearPendingOutbox()
        XCTAssertTrue(FileOutbox.destructiveRecoveryIsRequested(directory: fixture.outbox.directoryURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: payload.fileURL.path))
        XCTAssertEqual(viewModel.setupLinkReplacementFailure, warning)

        drainCanFinish.value = true
        await viewModel.retryPrivateStorage()

        XCTAssertFalse(viewModel.statusIsError)
        XCTAssertTrue(viewModel.statusMessage.contains("Finished the interrupted deletion of 1 queued upload(s)"))
        let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
        XCTAssertNil(try reopened.pendingItem(id: payload.id))
        XCTAssertFalse(reopened.destructiveRecoveryIsRequested)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNil(viewModel.setupLinkReplacementFailure)
    }

    private func makeReplacementWarning(
        _ fixture: NutritionFixture,
        drain: @escaping @MainActor () async -> Bool
    ) async throws -> (HealthBridgeCompanionViewModel, String) {
        let viewModel = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: drain)
        viewModel.pairingImportText = legacySetupMaterial
        await viewModel.importPairingText()
        let warning = try XCTUnwrap(viewModel.setupLinkReplacementFailure)
        XCTAssertTrue(warning.contains("saved connection was not replaced"))
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertNil(viewModel.pairingInputCorrection)
        return (viewModel, warning)
    }

    private let invitationSetupMaterial = """
        {
          "schema_id": "health_bridge.receiver_pairing_invitation.v2",
          "schema_version": "2.0.0",
          "label": "Synthetic receiver",
          "receiver_url": "http://127.0.0.1:8766/v1/batches",
          "redeem_url": "http://127.0.0.1:8766/v1/pairing/redeem",
          "invitation_secret": "synthetic-invitation-credential",
          "expires_at": "2099-01-01T00:00:00Z"
        }
        """

    private func assertReplacementDoesNotPromoteSupersededCommit(_ material: String) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let viewModel = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: { true })
        let originalBinding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let originalURL = viewModel.receiverURLString
        let originalBearer = viewModel.bearerToken
        var committedGeneration: String?
        // The barrier refreshes published state after capturing the committed generation.
        // Advance it synchronously in that window, before pairing can publish the connection.
        let subscription = viewModel.$historicalBackfillState.dropFirst().sink { _ in
            guard committedGeneration == nil,
                  let binding = fixture.settings.receiverBindingID,
                  binding != originalBinding else { return }
            committedGeneration = fixture.settings.receiverSettingsGenerationToken
            do {
                try fixture.settings.invalidateReceiverSettingsGeneration()
            } catch {
                XCTFail("Could not supersede the committed pairing generation: \(error)")
            }
        }
        defer { subscription.cancel() }
        viewModel.pairingImportText = material

        await viewModel.importPairingText()

        XCTAssertEqual(fixture.settings.receiverURLString, "http://127.0.0.1:8766/v1/batches")
        XCTAssertNotEqual(
            fixture.settings.receiverSettingsGenerationToken,
            try XCTUnwrap(committedGeneration)
        )
        XCTAssertEqual(viewModel.receiverURLString, originalURL)
        XCTAssertEqual(viewModel.bearerToken, originalBearer)
        XCTAssertEqual(viewModel.pairingImportText, material)
        XCTAssertTrue(viewModel.statusIsError)
    }

    private let legacySetupMaterial = """
    {
      "schema_id": "health_bridge.receiver_pairing.v1",
      "schema_version": "1.0.0",
      "label": "Synthetic receiver",
      "receiver_url": "http://127.0.0.1:8766/v1/batches",
      "bearer_token": "synthetic-pairing-token",
      "token_prefix": "synthetic",
      "created_at": "2026-11-02T00:00:00Z",
      "warning": "Synthetic test fixture only."
    }
    """

    func testConnectionCheckReplacesStaleInputFeedback() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let viewModel = try await fixture.makeViewModel()
        viewModel.pairingImportText = "not-a-link"
        await viewModel.importPairingText()
        XCTAssertEqual(viewModel.pairingInputError, .invalidJSON)
        let previousStatus = viewModel.statusMessage
        let previousStatusIsError = viewModel.statusIsError

        await viewModel.checkConnection()

        XCTAssertNil(viewModel.pairingInputError)
        XCTAssertEqual(viewModel.connectionCheckNotice?.isError, false)
        XCTAssertEqual(viewModel.statusMessage, previousStatus)
        XCTAssertEqual(viewModel.statusIsError, previousStatusIsError)
    }
}
