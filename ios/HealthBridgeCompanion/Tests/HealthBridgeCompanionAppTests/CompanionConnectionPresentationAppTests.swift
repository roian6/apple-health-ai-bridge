import Foundation
import XCTest
@testable import HealthBridgeCompanion

@MainActor
final class CompanionConnectionPresentationAppTests: XCTestCase {
    func testQueuedProbeAndVisibleScope() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let vm = try await fixture.makeViewModel()
        XCTAssertEqual(vm.automaticSyncScopeSummary, "All supported Apple Health data you allow. iOS decides background timing.")
        fixture.receiver.status = 503
        await vm.sendConnectionTestBatch()
        XCTAssertTrue(vm.statusIsError, vm.statusMessage)
        XCTAssertFalse(vm.statusMessage.contains("accepted"))
        XCTAssertNil(vm.lastAcceptedTransferObservation)
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 1)
        let queued = vm.statusMessage
        await vm.checkConnection()
        let notice = try XCTUnwrap(vm.connectionCheckNotice)
        XCTAssertTrue(notice.message.contains("reachable"))
        XCTAssertFalse(notice.message.contains("passed"))
        XCTAssertEqual(vm.statusMessage, queued)
        XCTAssertTrue(vm.statusIsError)
        XCTAssertNil(vm.lastAcceptedTransferObservation)

        fixture.receiver.status = 202
        await vm.sendConnectionTestBatch()
        XCTAssertFalse(vm.statusIsError, vm.statusMessage)
        XCTAssertTrue(vm.statusMessage.contains("Receiver accepted test batch"))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testConnectionProbeRevalidatesAfterExclusiveHandoff() async throws {
        try await checkProbeHandoff(cancel: false)
        try await checkProbeHandoff(cancel: true)
    }

    private func checkProbeHandoff(cancel: Bool) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let vm = try await fixture.makeViewModel()
        XCTAssertTrue(vm.canSendConnectionTest)
        let generation = fixture.settings.receiverSettingsGenerationToken
        var handoffs = 0
        fixture.duringDirectHandoff = { [weak vm] in
            handoffs += 1
            if cancel {
                XCTAssertEqual(vm?.canSendConnectionTest, true)
                withUnsafeCurrentTask { $0?.cancel() }
            } else {
                vm?.bearerToken = ""
            }
        }
        let probe = Task { await vm.sendConnectionTestBatch() }
        await probe.value
        XCTAssertEqual(probe.isCancelled, cancel)
        XCTAssertEqual(handoffs, 1)
        XCTAssertEqual(vm.canSendConnectionTest, cancel)
        XCTAssertTrue(vm.statusIsError)
        XCTAssertEqual(vm.statusMessage, "Connection test stopped because receiver settings are no longer ready.")
        XCTAssertTrue(fixture.receiver.routes.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNil(vm.lastAcceptedTransferObservation)
    }

    func testPublishedMailboxUploadExplainsWhenToResume() {
        let presentation = CompanionSyncPresentation(
            snapshot: CompanionSetupSnapshot(
                receiverURLString: "", hasBearerToken: false, healthPermissionsRequested: true,
                isSyncing: false, statusIsError: false, pendingOutboxCount: 1, hasCommittedMailboxConnection: true
            ),
            canSendConnectionTest: true, isPairing: false, hasPendingPairing: false,
            hasPendingPrivateStorageRecovery: false, usesMailboxTransport: true,
            backgroundSyncEnabled: false, hasPublishedMailboxItem: true
        )
        XCTAssertEqual(presentation.phase, .mailboxConfirmationWaiting)
        XCTAssertTrue(presentation.detail.contains(CompanionSyncPresentation.mailboxResume))
    }

    func testBackgroundRefreshWarningsAreIndependentOfUploadStatus() {
        XCTAssertTrue(BackgroundRefreshNotice.messages(refresh: .available, lowPower: false).isEmpty)
        let denied = BackgroundRefreshNotice.messages(refresh: .denied, lowPower: false)
        XCTAssertTrue(denied.first?.contains("Settings → General") == true)
        let restricted = BackgroundRefreshNotice.messages(refresh: .restricted, lowPower: true)
        XCTAssertEqual(restricted.count, 2)
        XCTAssertTrue(restricted.first?.contains("restricts Background App Refresh") == true)
        XCTAssertTrue(restricted.last?.contains("Low Power Mode") == true)
    }

    func testUnknownAndUnsupportedNutritionStillAllowOrdinarySync() async throws {
        for capability in [NutritionReceiver.Capability.unsupported, .malformed, .legacy].shuffled() {
            let fixture = try NutritionFixture()
            defer { fixture.cleanup() }
            fixture.receiver.capability = capability
            let vm = try await fixture.makeViewModel()
            await vm.syncSupportedQuantityMetrics()
            let expected: NutritionSupport = capability == .unsupported ? .unsupported : .unknown
            XCTAssertEqual(vm.nutritionNotice, expected.notice)
            XCTAssertFalse(vm.nutritionNotice.isEmpty)
            XCTAssertTrue(fixture.receiver.batches.allSatisfy { !NutritionCompatibility.containsNutrition($0) })
            XCTAssertEqual(fixture.receiver.records.map(\.typeCode), ["weight"])
            XCTAssertEqual(try fixture.cursor("weight"), fixture.anchor)
            XCTAssertNil(try fixture.cursor("dietary_protein"))
            XCTAssertFalse(fixture.reads.contains("dietary_protein"))
        }
    }

    func testMountedHealthPreflightNeverReadsOrDeliversOnHTMLOrUnavailableRoute() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        try fixture.settings.save(
            receiverURLString: "https://receiver.example.test:8443/a%2Fb/c%20d/v1/batches",
            bearerToken: "synthetic-token"
        )
        let queued = try fixture.enqueueMixed()
        let bytes = try Data(contentsOf: queued.fileURL)
        var authorizations = 0
        let vm = try await fixture.makeViewModel(requestReadAuthorization: { _ in authorizations += 1 })
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: vm, automaticSyncPlatform: .init(beginBackgroundOwner: { _ in {} })
        )
        let connection = try fixture.settings.currentConnectionRecordV2()
        for response in [
            (200, Data("<!doctype html><html>private-page</html>".utf8)),
            (200, Data("<!-- proxy fallback --><html>private-page</html>".utf8)),
            (200, Data((String(repeating: " ", count: 512) + "<!doctype html><html>private-page</html>").utf8)),
            (503, Data()),
        ] {
            fixture.receiver.healthResponse = response
            let before = fixture.receiver.httpRequests
            await vm.checkConnection()
            let notice = try XCTUnwrap(vm.connectionCheckNotice)
            XCTAssertTrue(notice.isError)
            XCTAssertFalse(notice.message.contains("private-page"))
            await runtime.viewModel.syncAllNow()
            XCTAssertTrue(vm.statusIsError)
            XCTAssertTrue(vm.statusMessage.contains("Sync stopped:"))
            XCTAssertFalse(vm.statusMessage.contains("private-page"))
            XCTAssertEqual(authorizations, 0)
            XCTAssertEqual(
                Array(fixture.receiver.routes.dropFirst(before)),
                Array(repeating: "GET /a%2Fb/c%20d/health", count: 2)
            )
            XCTAssertTrue(fixture.reads.isEmpty)
            XCTAssertTrue(fixture.receiver.batches.isEmpty)
            XCTAssertEqual(try fixture.outbox.pendingItems(), [queued])
            XCTAssertEqual(try Data(contentsOf: queued.fileURL), bytes)
            XCTAssertNil(try fixture.cursor("dietary_protein"))
            XCTAssertNil(vm.lastAcceptedTransferObservation)
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), connection)
            XCTAssertNil(try fixture.pairing.loadPending())
        }
        fixture.receiver.healthResponse = (200, Data("ok".utf8))
        await vm.checkConnection()
        XCTAssertEqual(vm.connectionCheckNotice?.isError, false)
        XCTAssertEqual(try fixture.outbox.pendingItems(), [queued])
        XCTAssertTrue(fixture.receiver.batches.isEmpty)
        await vm.syncSupportedQuantityMetrics()
        XCTAssertNil(try fixture.outbox.pendingItem(id: queued.id))
        XCTAssertEqual(try fixture.cursor("dietary_protein"), fixture.anchor)
        XCTAssertTrue(fixture.receiver.routes.contains("POST /a%2Fb/c%20d/v1/batches"))
    }

    func testSavedDestinationOmitsPrivateURLPartsAndIgnoresDraftEdits() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        try fixture.settings.save(
            receiverURLString: "https://receiver.example.test:9443/private?token=synthetic-secret",
            bearerToken: "synthetic-token"
        )
        let viewModel = try await fixture.makeViewModel()

        viewModel.receiverURLString = "https://draft.invalid/v1/batches"

        XCTAssertEqual(viewModel.savedReceiverDestination, "receiver.example.test:9443")
    }

    func testSuccessfulCheckPreservesPhaseAndDoesNotInventAcceptance() async throws {
        for retry in [false, true].shuffled() {
            try await checkSuccessfulConnection(retry: retry)
        }
    }

    private func checkSuccessfulConnection(retry: Bool) async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let viewModel = try await fixture.makeViewModel()
        let originalStatus = viewModel.statusMessage
        let originalActivity = viewModel.activityLogMessages
        let originalPhase = viewModel.syncPresentation.phase
        var failureMessage: String?
        if retry {
            fixture.receiver.capability = .offline
            await viewModel.checkConnection()
            let failure = try XCTUnwrap(viewModel.connectionCheckNotice)
            XCTAssertTrue(failure.isError)
            XCTAssertTrue(failure.message.contains("offline"))
            XCTAssertFalse(viewModel.statusIsError)
            XCTAssertEqual(viewModel.statusMessage, originalStatus)
            XCTAssertEqual(viewModel.activityLogMessages, originalActivity)
            XCTAssertEqual(viewModel.syncPresentation.phase, originalPhase)
            failureMessage = failure.message
            fixture.receiver.capability = .supported
        }
        await viewModel.checkConnection()
        XCTAssertEqual(viewModel.syncPresentation.phase, .permissionRequestNeeded)
        let success = try XCTUnwrap(viewModel.connectionCheckNotice)
        XCTAssertFalse(success.isError)
        XCTAssertTrue(success.message.contains("reachable"))
        XCTAssertFalse(success.message.contains("connected"))
        XCTAssertEqual(fixture.receiver.routes, Array(repeating: "GET /health", count: retry ? 2 : 1))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertNil(try fixture.pairing.loadPending())
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertNil(viewModel.lastAcceptedTransferObservation)
        XCTAssertNotEqual(success.message, failureMessage)
        XCTAssertFalse(viewModel.statusIsError)
        XCTAssertEqual(viewModel.statusMessage, originalStatus)
        XCTAssertEqual(viewModel.activityLogMessages, originalActivity)
        XCTAssertTrue(fixture.receiver.batches.isEmpty)
    }

    func testConnectionCheckAndSyncNowKeepTheirResultsSeparate() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let queued = try fixture.enqueueMixed()
        let viewModel = try await fixture.makeViewModel()
        let runtime = HealthBridgeCompanionApplicationRuntime(
            viewModel: viewModel, automaticSyncPlatform: .init(beginBackgroundOwner: { _ in {} })
        )

        fixture.receiver.capability = .offline
        await viewModel.checkConnection()
        let offlineNotice = try XCTUnwrap(viewModel.connectionCheckNotice)
        XCTAssertTrue(offlineNotice.isError)

        await runtime.viewModel.syncAllNow()
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertTrue(viewModel.statusMessage.contains("Sync stopped:"))
        XCTAssertTrue(fixture.receiver.batches.isEmpty)
        XCTAssertEqual(fixture.receiver.routes.suffix(2), ["GET /health", "GET /health"])
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(try fixture.outbox.pendingItems(), [queued])

        fixture.receiver.capability = .supported
        fixture.receiver.status = 503
        await runtime.viewModel.syncAllNow()
        XCTAssertEqual(fixture.receiver.batches.count, 1)
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertEqual(viewModel.syncPresentation.phase, .needsAttention)
        XCTAssertEqual(viewModel.connectionCheckNotice?.message, offlineNotice.message)
        XCTAssertEqual(viewModel.connectionCheckNotice?.isError, true)
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: queued.id))
        let failedStatus = viewModel.statusMessage
        let failedActivity = viewModel.activityLogMessages

        await viewModel.checkConnection()

        XCTAssertEqual(viewModel.connectionCheckNotice?.isError, false)
        XCTAssertTrue(viewModel.statusIsError)
        XCTAssertEqual(viewModel.statusMessage, failedStatus)
        XCTAssertEqual(viewModel.activityLogMessages, failedActivity)
        XCTAssertEqual(viewModel.syncPresentation.phase, .needsAttention)
        XCTAssertEqual(fixture.receiver.batches.count, 1)
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: queued.id))
        XCTAssertNil(try fixture.cursor("dietary_protein"))
        fixture.receiver.status = 202
        await viewModel.syncSupportedQuantityMetrics()
        XCTAssertNil(try fixture.outbox.pendingItem(id: queued.id))
        XCTAssertEqual(try fixture.cursor("dietary_protein"), fixture.anchor)
    }

    func testMailboxFolderCheckReportsLocalReadinessWithoutClaimingDelivery() async throws {
        let fixture = try NutritionMailboxFixture(nativePairing: true)
        defer { fixture.base.cleanup() }
        let viewModel = try await fixture.base.makeViewModel(mailbox: fixture)

        fixture.beforeDeliveryComponents = { throw CocoaError(.fileReadNoSuchFile) }
        await viewModel.checkConnection()
        XCTAssertEqual(viewModel.connectionCheckNotice?.isError, true)
        fixture.beforeDeliveryComponents = nil
        await viewModel.checkConnection()

        let notice = try XCTUnwrap(viewModel.connectionCheckNotice)
        XCTAssertFalse(notice.isError)
        XCTAssertTrue(notice.message.contains("Mailbox folder is ready on this iPhone"))
        XCTAssertTrue(notice.message.contains("Receiver delivery has not been verified"))
        XCTAssertNil(viewModel.lastAcceptedTransferObservation)
        XCTAssertEqual(fixture.envelopeNumber, 0)
        XCTAssertEqual(fixture.base.receiver.httpRequests, 0)
        XCTAssertTrue(try fixture.base.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.base.receiver.batches.isEmpty)
    }

    func testClosedAdmissionTimelineAndReopen() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let entered = expectation(description: "Disconnect owns the drain")
        let release = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { release.release() }
        let vm = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: {
            entered.fulfill()
            await release.wait()
            return false
        })
        let generation = fixture.settings.receiverSettingsGenerationToken
        let binding = fixture.settings.receiverBindingID
        let disconnect = Task { @MainActor in await vm.disconnectReceiver() }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertFalse(vm.canChangeHealthHistoryDepth)
        XCTAssertFalse(vm.canSendConnectionTest)
        XCTAssertFalse(vm.backgroundRefreshSchedulingAdmissionIsOpen)
        let before = vm.statusMessage
        let log = vm.activityLogMessages
        vm.statusMessage = "Late result"
        vm.setHealthHistoryDepthOption("last_30_days")
        await vm.checkConnection()
        await vm.importPairingURL(try XCTUnwrap(URL(string: "healthbridge://pair")))
        XCTAssertEqual(vm.statusMessage, before)
        XCTAssertEqual(vm.activityLogMessages, log)
        XCTAssertEqual(vm.healthHistoryDepth, .allAvailable)
        XCTAssertNil(vm.pairingInputError)
        XCTAssertTrue(fixture.receiver.routes.isEmpty)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        release.release()
        guard case .rejected(let message, 0, true) = await disconnect.value else {
            return XCTFail("Incomplete drain must preserve the current connection")
        }
        XCTAssertTrue(message.contains("Background uploads"))
        XCTAssertTrue(vm.statusIsError)
        XCTAssertTrue(vm.statusMessage.contains("Disconnect failed"))
        XCTAssertTrue(vm.canChangeHealthHistoryDepth)
        XCTAssertTrue(vm.canSendConnectionTest)
        XCTAssertEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNil(fixture.settings.terminalCancellationExpectedGeneration)
    }

    func testHistoryRangeCannotChangeDuringDisconnectDrainAndReopensAfterRelease() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let history = HealthHistoryDepthSelectionStore(userDefaults: fixture.defaults)
        let optionID = "last_30_days"
        weak var observedViewModel: HealthBridgeCompanionViewModel?
        var attemptedEditDuringDrain = false
        let viewModel = try await fixture.makeViewModel(terminalBackgroundPayloadDrain: {
            guard let observedViewModel else {
                XCTFail("Expected a terminal drain after bootstrap")
                return false
            }
            attemptedEditDuringDrain = true
            XCTAssertFalse(observedViewModel.canChangeHealthHistoryDepth)
            observedViewModel.setHealthHistoryDepthOption(optionID)
            XCTAssertEqual(observedViewModel.healthHistoryDepth, .allAvailable)
            XCTAssertEqual(history.historyDepth, .allAvailable)
            return true
        })
        observedViewModel = viewModel

        XCTAssertTrue(viewModel.canChangeHealthHistoryDepth)
        let outcome = await viewModel.disconnectReceiver()
        XCTAssertEqual(outcome, .disconnected(pendingOutboxCount: 0))
        XCTAssertTrue(attemptedEditDuringDrain)
        XCTAssertTrue(viewModel.canChangeHealthHistoryDepth)
        viewModel.setHealthHistoryDepthOption(optionID)

        XCTAssertEqual(viewModel.healthHistoryDepthOptionID, optionID)
        XCTAssertEqual(history.historyDepth, .lastDays(30))
    }

    func testDisconnectReportsRecoveryAfterCommittedRemoval() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let viewModel = try await fixture.makeViewModel()
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        let cursorURL = fixture.cursors.fileURL
        try FileManager.default.removeItem(at: cursorURL)
        try FileManager.default.createDirectory(at: cursorURL, withIntermediateDirectories: false)

        let outcome = await viewModel.disconnectReceiver()

        XCTAssertEqual(outcome, .disconnectedWithRecoveryRequired)
        XCTAssertNil(fixture.settings.receiverBindingID)
        XCTAssertFalse(viewModel.receiverSettingsSaved)
        XCTAssertTrue(viewModel.hasTransientPrivateStorageFailure)
    }

    func testDisconnectDistinguishesQueuedRejectionFromOrdinarySuccess() async throws {
        let fixture = try NutritionFixture()
        defer { fixture.cleanup() }
        let queued = try fixture.enqueueMixed()
        let viewModel = try await fixture.makeViewModel()
        let binding = try XCTUnwrap(fixture.settings.receiverBindingID)
        let generation = fixture.settings.receiverSettingsGenerationToken

        let rejection = await viewModel.disconnectReceiver()

        guard case .rejected(let message, let pendingOutboxCount, let connectionPreserved) = rejection else {
            return XCTFail("Expected queued work to block disconnect, got \(rejection)")
        }
        XCTAssertTrue(message.contains("Sync Now"))
        XCTAssertTrue(message.contains("Reset Private Sync State"))
        XCTAssertEqual(pendingOutboxCount, 1)
        XCTAssertTrue(connectionPreserved)
        XCTAssertTrue(viewModel.receiverSettingsSaved)
        XCTAssertEqual(fixture.settings.receiverBindingID, binding)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: queued.id))

        let finalizer = OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: fixture.cursors)
        XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(itemID: queued.id, receiverBindingID: binding))
        let success = await viewModel.disconnectReceiver()

        XCTAssertEqual(success, .disconnected(pendingOutboxCount: 0))
        XCTAssertFalse(viewModel.receiverSettingsSaved)
    }
}
