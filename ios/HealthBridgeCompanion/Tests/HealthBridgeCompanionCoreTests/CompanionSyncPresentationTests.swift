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
            Row(label: "automatic retry", presentation: makePresentation(pending: 1, automatic: true),
                phase: .directQueued, tone: .attention, detail: "Automatic Sync can retry"),
            Row(label: "empty sync", presentation: makePresentation(syncing: true),
                phase: .syncing, tone: .active, detail: "0 queued on this iPhone, 0 in flight"),
            Row(label: "sending", presentation: makePresentation(syncing: true, pending: 5, inFlight: 1),
                phase: .syncing, tone: .active, detail: "4 queued on this iPhone, 1 in flight"),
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
            inFlightCount: inFlight
        )
    }
}
