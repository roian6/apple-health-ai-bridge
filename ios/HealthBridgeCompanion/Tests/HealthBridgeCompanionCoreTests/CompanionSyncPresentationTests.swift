import XCTest
@testable import HealthBridgeCompanionCore

final class CompanionSyncPresentationTests: XCTestCase {
    func testFreshUnpairedStateIsNeutral() {
        let presentation = makePresentation(connected: false)

        XCTAssertEqual(presentation.phase, .unpaired)
        XCTAssertEqual(presentation.tone, .neutral)
    }

    func testRecoveryOutranksPairingActivityErrorsAndQueuedWork() {
        let presentation = makePresentation(
            syncing: true, error: true, pending: 2,
            pairing: true, pendingPairing: true, recovery: true
        )

        XCTAssertEqual(presentation.phase, .recoveryRequired)
        XCTAssertEqual(presentation.tone, .error)
    }

    func testPairingActivityOutranksPendingPairingAndStaleError() {
        let presentation = makePresentation(
            connected: false, error: true, pending: 2,
            pairing: true, pendingPairing: true
        )

        XCTAssertEqual(presentation.phase, .pairing)
        XCTAssertEqual(presentation.tone, .active)
    }

    func testPendingPairingOutranksDisconnectedQueueAndError() {
        let presentation = makePresentation(
            connected: false, error: true, pending: 2, pendingPairing: true
        )

        XCTAssertEqual(presentation.phase, .pendingPairing)
        XCTAssertEqual(presentation.tone, .attention)
    }

    func testDisconnectedQueuedWorkIsActionableRatherThanUnpairedOrActive() {
        for mailbox in [false, true] {
            let presentation = makePresentation(
                connected: false, syncing: true, error: true, pending: 2,
                mailbox: mailbox
            )

            XCTAssertEqual(presentation.phase, .connectionRequired)
            XCTAssertEqual(presentation.tone, .attention)
        }
    }

    func testBlockedSavedConnectionDoesNotAppearReadyOrActive() {
        let presentation = makePresentation(syncing: true, canSend: false)

        XCTAssertEqual(presentation.phase, .connectionRequired)
        XCTAssertEqual(presentation.tone, .attention)
    }

    func testDirectSyncingStaysStableAcrossFileBoundariesWhileMailboxShowsCounts() {
        let syncing = makePresentation(syncing: true)
        XCTAssertEqual(syncing.title, "Syncing")
        XCTAssertEqual(syncing.detail, "Checking for changes and syncing available data.")
        for (pending, active) in [(0, 0), (5, 0), (5, 1), (1, 1), (0, 0)] {
            XCTAssertEqual(makePresentation(syncing: true, pending: pending, inFlight: active), syncing)
        }
        let mailbox = makePresentation(syncing: true, pending: 5, inFlight: 1, mailbox: true)
        XCTAssertEqual(mailbox.detail, "4 queued on this iPhone, 1 in flight.")
    }

    func testActiveSyncOutranksErrorQueueAndPermissionRequest() {
        let presentation = makePresentation(
            permissionsRequested: false, syncing: true, error: true, pending: 2
        )

        XCTAssertEqual(presentation.phase, .syncing)
        XCTAssertEqual(presentation.tone, .active)
    }

    func testErrorOutranksQueuePermissionRequestAndNeutralSetup() {
        for connected in [false, true] {
            let presentation = makePresentation(
                connected: connected, permissionsRequested: false, error: true,
                pending: connected ? 2 : 0
            )

            XCTAssertEqual(presentation.phase, .needsAttention)
            XCTAssertEqual(presentation.tone, .error)
        }
    }

    func testQueuedRouteOutranksPermissionRequestAndNeverReportsReady() {
        let cases: [(Bool, Bool, CompanionSyncPresentation.Phase)] = [
            (false, false, .directQueued),
            (true, false, .mailboxQueued),
            (true, true, .mailboxConfirmationWaiting),
        ]
        for (mailbox, published, expected) in cases {
            let presentation = makePresentation(
                permissionsRequested: false, pending: 2, mailbox: mailbox, published: published
            )

            XCTAssertEqual(presentation.phase, expected)
            XCTAssertEqual(presentation.tone, .attention)
        }
    }

    func testAutomaticDirectQueueDescribesBestEffortRetry() {
        let sending = makePresentation(pending: 5, inFlight: 3, settling: true)
        XCTAssertEqual(sending.title, "Sending queued uploads")
        XCTAssertEqual(sending.detail, "2 queued on this iPhone, 3 in flight.")
        let settling = makePresentation(pending: 1, settling: true)
        XCTAssertEqual(settling.phase, .directQueued)
        XCTAssertEqual(settling.title, "Updating upload queue")
        XCTAssertEqual(settling.tone, .active)
        XCTAssertFalse(settling.detail.contains("in flight"))
        XCTAssertEqual(makePresentation(error: true, pending: 1, settling: true).phase, .needsAttention)
        XCTAssertEqual(makePresentation(pending: 1, settling: true, mailbox: true).phase, .mailboxQueued)
        XCTAssertEqual(makePresentation(settling: true).phase, .ready)

        let presentation = makePresentation(pending: 1, automatic: true)

        XCTAssertEqual(presentation.phase, .directQueued)
        XCTAssertEqual(presentation.title, "Waiting to send")
        XCTAssertTrue(presentation.detail.contains("Automatic Sync can retry"))
    }

    func testPermissionRequestNeededForBothSavedRoutes() {
        for mailbox in [false, true] {
            let presentation = makePresentation(permissionsRequested: false, mailbox: mailbox)

            XCTAssertEqual(presentation.phase, .permissionRequestNeeded)
            XCTAssertEqual(presentation.tone, .attention)
        }
    }

    func testRequestedPermissionsAndEmptyQueueMeanOnlyNeutralReadiness() {
        for mailbox in [false, true] {
            let presentation = makePresentation(mailbox: mailbox)

            XCTAssertEqual(presentation.phase, .ready)
            XCTAssertEqual(presentation.tone, .neutral)
        }
    }

    private func makePresentation(
        connected: Bool = true,
        permissionsRequested: Bool = true,
        syncing: Bool = false,
        error: Bool = false,
        pending: Int = 0,
        inFlight: Int = 0,
        settling: Bool = false,
        pairing: Bool = false,
        pendingPairing: Bool = false,
        recovery: Bool = false,
        mailbox: Bool = false,
        published: Bool = false,
        automatic: Bool = false,
        canSend: Bool? = nil
    ) -> CompanionSyncPresentation {
        CompanionSyncPresentation(
            snapshot: CompanionSetupSnapshot(
                receiverURLString: connected && !mailbox ? "https://receiver.example/v1/batches" : "",
                hasBearerToken: connected && !mailbox,
                healthPermissionsRequested: permissionsRequested,
                isSyncing: syncing,
                statusIsError: error,
                pendingOutboxCount: pending,
                hasCommittedMailboxConnection: connected && mailbox
            ),
            canSendConnectionTest: canSend ?? connected,
            isPairing: pairing,
            hasPendingPairing: pendingPairing,
            hasPendingPrivateStorageRecovery: recovery,
            usesMailboxTransport: mailbox,
            backgroundSyncEnabled: automatic,
            hasPublishedMailboxItem: published,
            inFlightCount: inFlight,
            isSettlingBackgroundUploads: settling
        )
    }
}
