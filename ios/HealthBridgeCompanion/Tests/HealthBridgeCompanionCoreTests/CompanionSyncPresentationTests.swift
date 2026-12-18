import XCTest
@testable import HealthBridgeCompanionCore

final class CompanionSyncPresentationTests: XCTestCase {
    private struct Row {
        let label: String
        let presentation: CompanionSyncPresentation
        let phase: CompanionSyncPresentation.Phase
        let tone: CompanionSyncPresentation.Tone
        var detail: String?
    }

    private func check(_ rows: [Row]) {
        for row in rows {
            XCTAssertEqual(row.presentation.phase, row.phase, row.label)
            XCTAssertEqual(row.presentation.tone, row.tone, row.label)
            if let detail = row.detail {
                XCTAssertTrue(row.presentation.detail.contains(detail), "\(row.label) expected \(detail)")
            }
        }
    }

    func testSyncPhasePrecedence() {
        check([
            Row(label: "recovery outranks pairing, sync, error and queue", presentation: makePresentation(
                syncing: true, error: true, pending: 2, pairing: true, pendingPairing: true, recovery: true
            ), phase: .recoveryRequired, tone: .error),
            Row(label: "pairing outranks pending and stale error", presentation: makePresentation(
                connected: false, error: true, pending: 2, pairing: true, pendingPairing: true
            ), phase: .pairing, tone: .active),
            Row(label: "pending pairing outranks disconnected queue and error", presentation: makePresentation(
                connected: false, error: true, pending: 2, pendingPairing: true
            ), phase: .pendingPairing, tone: .attention),
            Row(label: "blocked saved connection", presentation: makePresentation(syncing: true, canSend: false),
                phase: .connectionRequired, tone: .attention),
            Row(label: "sync outranks error, queue and permissions", presentation: makePresentation(
                permissionsRequested: false, syncing: true, error: true, pending: 2
            ), phase: .syncing, tone: .active),
            Row(label: "error outranks neutral setup", presentation: makePresentation(
                connected: false, permissionsRequested: false, error: true
            ), phase: .needsAttention, tone: .error),
            Row(label: "error outranks queue and permissions", presentation: makePresentation(
                permissionsRequested: false, error: true, pending: 2
            ), phase: .needsAttention, tone: .error),
        ])
    }

    func testQueueAndRoutePresentation() {
        for mailbox in [false, true] {
            let route = mailbox ? "mailbox" : "direct"
            check([
                Row(label: "disconnected \(route) queue", presentation: makePresentation(
                    connected: false, syncing: true, error: true, pending: 2, mailbox: mailbox
                ), phase: .connectionRequired, tone: .attention),
                Row(label: "\(route) queue outranks permissions", presentation: makePresentation(
                    permissionsRequested: false, pending: 2, mailbox: mailbox
                ), phase: mailbox ? .mailboxQueued : .directQueued, tone: .attention),
            ])
        }
        check([
            Row(label: "published mailbox queue", presentation: makePresentation(
                permissionsRequested: false, pending: 2, mailbox: true, published: true
            ), phase: .mailboxConfirmationWaiting, tone: .attention),
            Row(label: "empty mailbox sync", presentation: makePresentation(syncing: true, mailbox: true),
                phase: .syncing, tone: .active, detail: "0 queued on this iPhone, 0 in flight"),
        ])
        assertDirectSyncingStaysStableAcrossFileBoundariesWhileMailboxShowsCounts()
        assertDirectQueueDuringRefillAndRetry()
    }

    private func assertDirectSyncingStaysStableAcrossFileBoundariesWhileMailboxShowsCounts() {
        let syncing = makePresentation(syncing: true)
        XCTAssertEqual(syncing.phase, .syncing)
        XCTAssertEqual(syncing.tone, .active)
        XCTAssertEqual(syncing.title, "Syncing")
        XCTAssertEqual(syncing.detail, "Checking for changes and syncing available data.")
        for (pending, active) in [(0, 0), (5, 0), (5, 1), (1, 1), (0, 0)] {
            XCTAssertEqual(
                makePresentation(syncing: true, pending: pending, inFlight: active),
                syncing,
                "Direct sync with \(pending) pending and \(active) in flight"
            )
        }
        let mailbox = makePresentation(syncing: true, pending: 5, inFlight: 1, mailbox: true)
        XCTAssertEqual(mailbox.phase, .syncing)
        XCTAssertEqual(mailbox.tone, .active)
        XCTAssertEqual(mailbox.detail, "4 queued on this iPhone, 1 in flight.")
    }

    private func assertDirectQueueDuringRefillAndRetry() {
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

        let retry = makePresentation(pending: 1, automatic: true)
        XCTAssertEqual(retry.title, "Waiting to send")
        check([
            Row(label: "automatic retry", presentation: retry, phase: .directQueued,
                tone: .attention, detail: "Automatic Sync can retry"),
        ])
    }

    func testPermissionRequestAndNeutralReadiness() {
        check([
            Row(label: "fresh", presentation: makePresentation(connected: false), phase: .unpaired, tone: .neutral),
        ])
        for mailbox in [false, true] {
            let route = mailbox ? "mailbox" : "direct"
            check([
                Row(label: "\(route) needs permission request", presentation: makePresentation(
                    permissionsRequested: false, mailbox: mailbox
                ), phase: .permissionRequestNeeded, tone: .attention),
                Row(label: "\(route) empty queue", presentation: makePresentation(mailbox: mailbox),
                    phase: .ready, tone: .neutral),
            ])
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
