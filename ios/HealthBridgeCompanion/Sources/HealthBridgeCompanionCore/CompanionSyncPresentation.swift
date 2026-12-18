public struct CompanionSyncPresentation: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case recoveryRequired
        case pairing
        case pendingPairing
        case connectionRequired
        case unpaired
        case permissionRequestNeeded
        case syncing
        case directQueued
        case mailboxQueued
        case mailboxConfirmationWaiting
        case needsAttention
        case ready
    }

    public enum Tone: Equatable, Sendable {
        case neutral
        case active
        case attention
        case error
    }

    public static let transferScope = "This confirms one transfer. Other data types may still need to sync."
    public static let mailboxResume = "Keep your Mac running. Tap Sync Now to check for confirmation and continue with remaining data types."

    public let phase: Phase
    public let title: String
    public let detail: String
    public let symbol: String
    public let tone: Tone

    public init(
        snapshot: CompanionSetupSnapshot,
        canSendConnectionTest: Bool,
        isPairing: Bool,
        hasPendingPairing: Bool,
        hasPendingPrivateStorageRecovery: Bool,
        usesMailboxTransport: Bool,
        backgroundSyncEnabled: Bool,
        hasPublishedMailboxItem: Bool,
        inFlightCount: Int = 0,
        isSettlingBackgroundUploads: Bool = false
    ) {
        if hasPendingPrivateStorageRecovery {
            phase = .recoveryRequired
        } else if isPairing {
            phase = .pairing
        } else if hasPendingPairing {
            phase = .pendingPairing
        } else if !canSendConnectionTest && snapshot.pendingOutboxCount > 0 {
            phase = .connectionRequired
        } else if snapshot.isSyncing && canSendConnectionTest {
            phase = .syncing
        } else if snapshot.statusIsError {
            phase = .needsAttention
        } else if !canSendConnectionTest {
            phase = snapshot.hasCompleteReceiverSettings ? .connectionRequired : .unpaired
        } else if snapshot.pendingOutboxCount > 0 && usesMailboxTransport {
            phase = hasPublishedMailboxItem ? .mailboxConfirmationWaiting : .mailboxQueued
        } else if snapshot.pendingOutboxCount > 0 {
            phase = .directQueued
        } else if !snapshot.healthPermissionsRequested {
            phase = .permissionRequestNeeded
        } else {
            phase = .ready
        }

        let active = max(0, min(snapshot.pendingOutboxCount, inFlightCount))
        var counts: String { "\(snapshot.pendingOutboxCount - active) queued on this iPhone, \(active) in flight." }
        switch phase {
        case .recoveryRequired:
            (title, detail, symbol, tone) = (
                "Recovery required",
                "Open Settings to review private sync storage recovery.",
                "exclamationmark.arrow.triangle.2.circlepath", .error
            )
        case .pairing:
            (title, detail, symbol, tone) = (
                "Connecting",
                "Finishing the connection setup for this iPhone.",
                "link", .active
            )
        case .pendingPairing:
            (title, detail, symbol, tone) = (
                "Pairing needs attention",
                "Check your receiver, then retry the saved pairing attempt.",
                "link.badge.plus", .attention
            )
        case .connectionRequired:
            (title, detail, symbol, tone) = (
                "Connection needs attention",
                "Review the saved connection in Settings. Queued uploads stay on this iPhone.",
                "link", .attention
            )
        case .unpaired:
            (title, detail, symbol, tone) = (
                "Connect Health Bridge",
                "Connect this iPhone before syncing Apple Health data.",
                "link", .neutral
            )
        case .permissionRequestNeeded:
            (title, detail, symbol, tone) = (
                "Allow Health access",
                "Open the Apple Health permission request and choose the data you want to share.",
                "heart.text.square", .attention
            )
        case .syncing:
            (title, detail, symbol, tone) = (
                "Syncing",
                usesMailboxTransport ? counts : "Checking for changes and syncing available data.",
                "arrow.triangle.2.circlepath", .active
            )
        case .directQueued:
            if active > 0 {
                (title, detail, symbol, tone) = (
                    "Sending queued uploads", counts,
                    "arrow.triangle.2.circlepath", .active
                )
                break
            }
            if isSettlingBackgroundUploads {
                (title, detail, symbol, tone) = (
                    "Updating upload queue", "Checking which uploads still need to be sent.",
                    "arrow.triangle.2.circlepath", .active
                )
                break
            }
            (title, detail, symbol, tone) = (
                "Waiting to send",
                backgroundSyncEnabled
                    ? "Automatic Sync can retry queued uploads when Health Bridge is reachable."
                    : "When Health Bridge is reachable, tap Sync Now to retry queued uploads.",
                "clock.arrow.circlepath", .attention
            )
        case .mailboxQueued:
            (title, detail, symbol, tone) = (
                "Queued for secure delivery",
                "\(snapshot.pendingOutboxCount) queued on this iPhone. Tap Sync Now to retry delivery.",
                "clock.arrow.circlepath", .attention
            )
        case .mailboxConfirmationWaiting:
            (title, detail, symbol, tone) = (
                "Waiting for receiver confirmation",
                "A published upload is waiting for your Mac to confirm delivery. \(Self.mailboxResume)",
                "clock.arrow.circlepath", .attention
            )
        case .needsAttention:
            (title, detail, symbol, tone) = (
                "Needs attention",
                "Review the status and connection in Settings, then retry.",
                "exclamationmark.triangle", .error
            )
        case .ready:
            (title, detail, symbol, tone) = (
                "Ready to sync",
                "Use Sync Now to check and send allowed Apple Health data.",
                "arrow.triangle.2.circlepath", .neutral
            )
        }
    }
}
