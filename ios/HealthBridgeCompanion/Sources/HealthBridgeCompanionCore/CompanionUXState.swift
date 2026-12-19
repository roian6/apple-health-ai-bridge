import Foundation

public struct CompanionSetupSnapshot: Equatable, Sendable {
    public let receiverURLString: String
    public let hasBearerToken: Bool
    public let healthPermissionsRequested: Bool
    public let isSyncing: Bool
    public let statusIsError: Bool
    public let pendingOutboxCount: Int
    public let hasCommittedMailboxConnection: Bool

    public init(
        receiverURLString: String,
        hasBearerToken: Bool,
        healthPermissionsRequested: Bool,
        isSyncing: Bool,
        statusIsError: Bool,
        pendingOutboxCount: Int,
        hasCommittedMailboxConnection: Bool = false
    ) {
        self.receiverURLString = receiverURLString
        self.hasBearerToken = hasBearerToken
        self.healthPermissionsRequested = healthPermissionsRequested
        self.isSyncing = isSyncing
        self.statusIsError = statusIsError
        self.pendingOutboxCount = pendingOutboxCount
        self.hasCommittedMailboxConnection = hasCommittedMailboxConnection
    }

    public var hasCompleteReceiverSettings: Bool {
        hasCommittedMailboxConnection
            || (URL(string: receiverURLString) != nil && hasBearerToken)
    }
}

public enum CompanionSetupState: Equatable, Sendable {
    case unpaired
    case pairedNeedsHealthPermission
    case ready
    case syncing
    case degraded

    public static func evaluate(_ snapshot: CompanionSetupSnapshot) -> CompanionSetupState {
        guard snapshot.hasCompleteReceiverSettings else {
            return .unpaired
        }
        if snapshot.isSyncing {
            return .syncing
        }
        guard snapshot.healthPermissionsRequested else {
            return .pairedNeedsHealthPermission
        }
        if snapshot.statusIsError || snapshot.pendingOutboxCount > 0 {
            return .degraded
        }
        return .ready
    }

    public var title: String {
        switch self {
        case .unpaired:
            return "Connect Health Bridge"
        case .pairedNeedsHealthPermission:
            return "Allow Apple Health access"
        case .ready:
            return "Ready to sync"
        case .syncing:
            return "Syncing"
        case .degraded:
            return "Sync failed"
        }
    }

    public var primaryActionTitle: String {
        switch self {
        case .unpaired:
            return "Connect Health Bridge"
        case .pairedNeedsHealthPermission:
            return "Allow Health access"
        case .ready:
            return "Sync Now"
        case .syncing:
            return "Syncing..."
        case .degraded:
            return "Sync Now"
        }
    }
}

public struct CompanionSyncNowCompletionSummary: Equatable, Sendable {
    public let message: String
    public let isError: Bool

    public init(message: String, isError: Bool) {
        self.message = message
        self.isError = isError
    }
}

public enum CompanionSyncNowCompletion {
    public static func summary(
        pendingOutboxCount: Int
    ) -> CompanionSyncNowCompletionSummary {
        CompanionSyncNowCompletionSummary(
            message: "Sync complete. Queued uploads: \(pendingOutboxCount).",
            isError: false
        )
    }
}

extension FileOutbox.DirectHold {
    var correctiveAction: String {
        switch self {
        case .credentials: "Receiver authorization failed. Check the connection, then tap Sync Now."
        case .rejected: "The receiver rejected queued uploads. Correct the receiver issue, then tap Sync Now."
        case .oversized: BatchSizeError.oversizedPendingUpload.localizedDescription
        case .legacyLedger: FileOutboxCompatibilityError.unverifiedDirectLedger.localizedDescription
        case .legacyReceipt: "An earlier upload may already be on the server. To avoid sending it twice, this iPhone has paused that upload and related changes. Check the server before using Reset Private Sync State in Settings. Reset deletes all unsent uploads."
        case .sleepGeneration: "A queued Sleep upload belongs to an earlier connection. Sync is paused to protect its saved progress."
        }
    }
}

public enum CompanionPrimaryStatusMessage {
    public static func sanitized(from rawMessage: String, isError: Bool) -> String {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if isError, let hold = FileOutbox.DirectHold.allCases.first(where: { $0.correctiveAction == trimmed }) {
            return hold.correctiveAction
        }
        let message = trimmed.lowercased()
        let mailboxPreflightMessages = [
            "mailbox_key_lost": "Mailbox connection key lifecycle: lost. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_revoked": "Mailbox connection key lifecycle: revoked. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_locked": "Mailbox connection key lifecycle is unavailable while this iPhone is locked. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_access_denied": "Mailbox connection key access was denied. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_unavailable": "Mailbox connection key storage is unavailable. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_malformed": "Mailbox connection key state is malformed. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_stale_identity": "Mailbox connection key identity is stale. Pairing stopped before contacting Health Bridge.",
            "mailbox_key_rollback_detected": "Mailbox connection key rollback protection stopped pairing before contacting Health Bridge.",
        ]
        for (code, copy) in mailboxPreflightMessages where message.contains(code) {
            return copy
        }
        if message.contains("mailbox_key_reset_not_initialized") {
            return "Mailbox connection key lifecycle: not initialized. Pending and saved pairing state are clear."
        }
        let pairingCommitBarrierMessages = [
            "pairing_commit_cancelled": "Pairing was canceled before contacting the receiver. Try pairing again.",
            "pairing_commit_generation_failed": "This iPhone couldn’t update the saved connection. Check Connection in Settings before trying again.",
            "pairing_commit_background_cleanup_pending": "Background upload cleanup is incomplete. Pairing stopped before contacting Health Bridge; retry after cleanup finishes.",
            "pairing_commit_outbox_unavailable": "Queued-upload storage is unavailable. Pairing stopped before contacting Health Bridge.",
            "pairing_commit_outbox_unreadable": "Queued-upload storage could not be read. Pairing stopped before contacting Health Bridge.",
            "pairing_commit_outbox_identity_not_ready": "This iPhone couldn’t verify the destination for queued uploads. Check the saved connection before retrying.",
            "pairing_commit_outbox_not_empty": "Check that your current receiver is reachable, then tap Sync Now to send queued uploads before pairing.",
            "pairing_commit_outbox_clear_pending": "Queued-upload deletion is still pending. Pairing stopped before contacting Health Bridge.",
        ]
        for (code, copy) in pairingCommitBarrierMessages where message.contains(code) {
            return copy
        }
        if let statusCode = pairingRedeemHTTPStatus(from: message) {
            return "The receiver didn’t accept the invitation (HTTP \(statusCode)). Wait a moment, then retry pairing."
        }
        let pairingRedeemMessages = [
            "pairing_redeem_non_http_response": "The receiver didn’t respond as expected. Check the server address and try again.",
            "pairing_redeem_invitation_invalid": "This invitation is invalid, expired or already used. If it expired unused, create a new one with the same device label.",
            "pairing_redeem_http_error": "The receiver didn’t accept the invitation. Check the invitation and try again.",
            "pairing_redeem_invalid_response": "Pairing server returned an invalid credential response.",
            "pairing_redeem_receiver_url_mismatch": "Pairing server returned credentials for a different receiver.",
            "pairing_redeem_empty_device_credential": "Pairing completed without a usable device credential.",
        ]
        for (code, copy) in pairingRedeemMessages where message.contains(code) {
            return copy
        }
        if message.contains("sync complete") {
            return "Sync check finished"
        }
        if message.contains("starting sync") || message.contains("starting apple health") {
            return "Sync started"
        }
        if message.contains("reading ") || message.contains("uploading ") || message.contains("running best-effort background") {
            return "Sync in progress"
        }
        if message.contains("recorded") && message.contains("anchor cursor") {
            return "Sync progress saved"
        }
        if message == "healthkit step anchor is unchanged. nothing sent."
            || message == "healthkit workout anchor is unchanged. nothing sent." {
            return "No new data to send"
        }
        if message.contains("returned no") || message.contains("nothing sent") {
            return "No readable records returned"
        }
        if message.contains("checking local bridge") || message.contains("checking connection") || message.contains("sending receiver test") {
            return "Checking connection"
        }
        if message.contains("connection check passed")
            || message.contains("connection verified")
            || message.contains("local bridge verified")
            || message.contains("connected to local bridge")
            || message.contains("saved local bridge")
            || message.contains("receiver accepted test")
        {
            return "Health Bridge connected"
        }
        if message.contains("opening apple health permissions") {
            return "Opening Apple Health permissions"
        }
        if message.contains("apple health reports these permissions were already reviewed")
            || message.contains("permissions already reviewed")
        {
            return "Permissions already reviewed. Change them in Health > profile picture > Privacy > Apps > Health Bridge."
        }
        if message.contains("apple health permission request completed") || message.contains("apple health read permission request completed") || message.contains("apple health permission screen completed") {
            return "Apple Health access updated"
        }
        if message.contains("health_data_unavailable") || message.contains("healthdataunavailable") {
            return "Apple Health data is not available on this device. Use a real iPhone with Health enabled."
        }
        if message.contains("permission_denied") || message.contains("authorization_denied") || message.contains("not authorized") {
            return "Apple Health access was denied. Review permissions in the Health app, then retry."
        }
        if message.contains("protected_data_unavailable") || message.contains("device_locked") || message.contains("protected data") {
            return "Apple Health data is locked. Unlock this iPhone, then retry."
        }
        if message.contains("empty_read_type_set") {
            return "No supported Apple Health data types are available to request on this device."
        }
        if message.contains("receiverclienterror") || message.contains("http ") || message.contains("http_") || message.contains("status code") {
            if message.contains("queued upload") {
                let diagnostic = diagnosticCode(from: trimmed)
                return "Queued upload failed\(diagnostic). Reconnect from setup link or retry after the server is back."
            }
            if message.contains("missing_key") || message.contains("empty bearer") || message.contains("code=0") || message.contains("receiverclienterror 0") {
                return "Connection key missing. Reconnect from setup link."
            }
            if message.contains("http_401") || message.contains("http 401") {
                return "Connection key was rejected (HTTP 401). Reconnect from a fresh setup link."
            }
            if message.contains("http_403") || message.contains("http 403") {
                return "Connection was refused (HTTP 403). Reconnect from setup link or check server access."
            }
            if message.contains("non_http_response") || message.contains("non-http") || message.contains("code=1") {
                return "Server response was not valid HTTP. Check Health Bridge, then retry."
            }
            if message.contains("http_") || message.contains("code=2") {
                let diagnostic = diagnosticCode(from: trimmed)
                return "Sync failed: Health Bridge returned an error\(diagnostic). Check the server, then retry."
            }
        }
        if message.contains("bridge url is invalid") || message.contains("unsupported url") || message.contains("code=-1002") {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Bridge URL is invalid\(diagnostic). Reconnect from setup link or check manual URL."
        }
        if isLocalNetworkPairingFailure(message) {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Pairing could not reach Health Bridge\(diagnostic). Allow Local Network access, check Wi-Fi or VPN routing, make sure the server is running, then retry."
        }
        if isServerReachabilityFailure(message) {
            let diagnostic = diagnosticCode(from: trimmed)
            if message.contains("queued upload") || message.contains("outbox") {
                return "Queued upload failed: Health Bridge is not reachable\(diagnostic). Start the server, then retry."
            }
            return "Sync failed: Health Bridge is not reachable\(diagnostic). Start the server, then retry."
        }
        if message.contains("status code") || message.contains("bad gateway") || message.contains("http 5") || message.contains("http 4") {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Sync failed: Health Bridge returned an error\(diagnostic). Check the server, then retry."
        }
        if message.contains("queued upload") && (message.contains("failed") || message.contains("did not finish")) {
            let diagnostic = diagnosticCode(from: trimmed)
            return "Queued upload failed\(diagnostic). Reconnect from setup link or retry after the server is back."
        }
        if message.contains("cleared") && message.contains("queued upload") {
            return "Cleared queued uploads. Only unsent local retry data was removed."
        }
        if message.contains("nothing was sent. queued uploads remaining:") {
            return "Nothing was sent. Uploads are still queued."
        }
        if message.contains("queued uploads sent") {
            return "Queued uploads sent"
        }
        if message.contains("cancelled") && message.contains("queued uploads") {
            return "Sync cancelled. Already queued uploads are kept for retry."
        }
        if message.contains("disconnected") {
            if message.contains("queued uploads: 0") {
                return "Disconnected from server. Reconnect before syncing again."
            }
            if message.contains("queued uploads:") {
                return "Disconnected from server. Queued uploads remain on this iPhone; reconnect from setup link to retry them."
            }
            return "Disconnected"
        }
        if isError {
            if message.contains("healthkit") || message.contains("apple health") {
                let category = syncCategory(from: message)
                return "Apple Health \(category) sync failed. Review permissions or unlock this iPhone, then retry."
            }
            if message.contains("bridge") || message.contains("receiver") || message.contains("url") || message.contains("setup link") {
                return "Connection needs attention"
            }
            return "Something needs attention"
        }
        return "Ready"
    }

    private static func diagnosticCode(from rawMessage: String) -> String {
        let nsRange = NSRange(rawMessage.startIndex..<rawMessage.endIndex, in: rawMessage)
        let patterns = [
            #"domain=([^|]+)\|\s*code=(-?\d+)"#,
            #"([A-Za-z]+ErrorDomain)\s*[/ ]\s*(-?\d+)"#,
            #"HTTP\s*(\d{3})"#,
            #"status code\s*(\d{3})"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: rawMessage, options: [], range: nsRange)
            else { continue }
            if match.numberOfRanges >= 3,
               let domainRange = Range(match.range(at: 1), in: rawMessage),
               let codeRange = Range(match.range(at: 2), in: rawMessage) {
                let domain = rawMessage[domainRange].trimmingCharacters(in: .whitespacesAndNewlines)
                let code = rawMessage[codeRange].trimmingCharacters(in: .whitespacesAndNewlines)
                return " (\(domain) \(code))"
            }
            if match.numberOfRanges >= 2,
               let codeRange = Range(match.range(at: 1), in: rawMessage) {
                let code = rawMessage[codeRange].trimmingCharacters(in: .whitespacesAndNewlines)
                return " (HTTP \(code))"
            }
        }
        return ""
    }

    private static func pairingRedeemHTTPStatus(from message: String) -> Int? {
        let nsRange = NSRange(message.startIndex..<message.endIndex, in: message)
        guard let regex = try? NSRegularExpression(
            pattern: #"pairing_redeem_http_(\d{3})\b"#
        ),
        let match = regex.firstMatch(in: message, range: nsRange),
        let statusRange = Range(match.range(at: 1), in: message),
        let statusCode = Int(message[statusRange]),
        (100...599).contains(statusCode)
        else { return nil }
        return statusCode
    }

    private static func isServerReachabilityFailure(_ message: String) -> Bool {
        let failureMarkers = [
            "could not connect to the server",
            "connection refused",
            "connection reset",
            "network connection was lost",
            "request timed out",
            "timed out",
            "not connected to the internet",
            "cannot find host",
            "cannot connect",
            "nsurlerrordomain",
            "code=-1004",
            "code=-1001",
            "code=-1005",
            "code=-1009",
            "offline",
        ]
        return failureMarkers.contains { message.contains($0) }
    }

    private static func isLocalNetworkPairingFailure(_ message: String) -> Bool {
        let isPairingMessage = message.contains("pairing")
            || message.contains("setup link")
            || message.contains("invitation")
        return isPairingMessage && isServerReachabilityFailure(message)
    }

    private static func syncCategory(from message: String) -> String {
        if message.contains("step") { return "Step Count" }
        if message.contains("workout") { return "Workout" }
        if message.contains("sleep") { return "Sleep" }
        if message.contains("optional") || message.contains("quantity") || message.contains("sample") { return "data" }
        return "Health data"
    }
}

public struct CompanionPairingFailurePresentationState: Equatable, Sendable {
    public let message: String

    public init(rawFailure: String) {
        let normalized = rawFailure.lowercased()
        let preciseFailureCodes = [
            "mailbox_key_lost",
            "mailbox_key_revoked",
            "mailbox_key_locked",
            "mailbox_key_access_denied",
            "mailbox_key_unavailable",
            "mailbox_key_malformed",
            "mailbox_key_stale_identity",
            "mailbox_key_rollback_detected",
            "pairing_commit_cancelled",
            "pairing_commit_generation_failed",
            "pairing_commit_background_cleanup_pending",
            "pairing_commit_outbox_unavailable",
            "pairing_commit_outbox_unreadable",
            "pairing_commit_outbox_identity_not_ready",
            "pairing_commit_outbox_not_empty",
            "pairing_commit_outbox_clear_pending",
            "pairing_redeem_non_http_response",
            "pairing_redeem_invitation_invalid",
            "pairing_redeem_http_",
            "pairing_redeem_invalid_response",
            "pairing_redeem_receiver_url_mismatch",
            "pairing_redeem_empty_device_credential",
        ]
        if preciseFailureCodes.contains(where: normalized.contains) {
            message = CompanionPrimaryStatusMessage.sanitized(
                from: rawFailure,
                isError: true
            )
            return
        }

        let sanitized = CompanionPrimaryStatusMessage.sanitized(
            from: rawFailure,
            isError: true
        )
        if sanitized.hasPrefix("Pairing could not reach Health Bridge")
            || sanitized.hasPrefix("Sync failed: Health Bridge is not reachable")
        {
            message = "Pairing could not reach Health Bridge. Check Local Network access, Wi-Fi or VPN routing, and the server, then retry."
        } else if sanitized.hasPrefix("Bridge URL is invalid") {
            message = "The pairing server address is invalid. Retry with a fresh setup link."
        } else if sanitized == "Connection key missing. Reconnect from setup link." {
            message = "Pairing could not use the connection key. Retry with a fresh setup link."
        } else if sanitized.hasPrefix("Connection key was rejected")
            || sanitized.hasPrefix("Connection was refused")
        {
            message = "The pairing invitation was rejected. Retry with a fresh setup link."
        } else if sanitized == "Server response was not valid HTTP. Check Health Bridge, then retry."
            || sanitized.hasPrefix("Sync failed: Health Bridge returned an error")
        {
            message = "Pairing could not finish because Health Bridge returned an invalid response. Check the server, then retry."
        } else {
            message = "Pairing failed. Retry the pending attempt or clear it before starting again."
        }
    }
}

public enum CompanionAutomaticSyncCoveragePresentation {
    public static let primarySummary =
        "Supported Apple Health data. iOS decides background timing."

    public static func detail(
        runtimeAvailableQuantityTypeCount: Int,
        activeObserverQueryCount: Int,
        backgroundDeliveryEnabledCount: Int,
        backgroundDeliveryFailureCount: Int
    ) -> String {
        let querySentence = activeObserverQueryCount > 0
            ? "\(activeObserverQueryCount) observer queries are active"
            : "Observer queries start with Automatic Sync"
        let registrationSentence: String
        if backgroundDeliveryEnabledCount + backgroundDeliveryFailureCount > 0 {
            registrationSentence = "background delivery enabled for \(backgroundDeliveryEnabledCount) type(s), \(backgroundDeliveryFailureCount) failed"
        } else {
            registrationSentence = "background delivery registration is pending"
        }
        return "Steps, workouts, sleep, and \(runtimeAvailableQuantityTypeCount) runtime-available supported quantity types are in scope. \(querySentence); \(registrationSentence). Apple Health does not reveal read-permission status."
    }
}

public struct CompanionStatusLane: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let detail: String
    public let needsAttention: Bool

    public init(
        id: String,
        title: String,
        state: String,
        detail: String,
        needsAttention: Bool
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
        self.needsAttention = needsAttention
    }
}

public enum CompanionStatusLaneBuilder {
    public static func lanes(
        snapshot: CompanionSetupSnapshot,
        backgroundSyncEnabled: Bool
    ) -> [CompanionStatusLane] {
        [
            receiverLane(snapshot: snapshot),
            healthAccessLane(snapshot: snapshot),
            outboxLane(snapshot: snapshot),
            automaticSyncLane(backgroundSyncEnabled: backgroundSyncEnabled),
        ]
    }

    private static func receiverLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "receiver",
            title: "Connection",
            state: snapshot.hasCompleteReceiverSettings ? "Connected" : "Setup needed",
            detail: snapshot.hasCompleteReceiverSettings
                ? "Health Bridge connection is saved on this iPhone."
                : "Open or paste a private setup link before syncing.",
            needsAttention: !snapshot.hasCompleteReceiverSettings
        )
    }

    private static func healthAccessLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "healthAccess",
            title: "Health access",
            state: snapshot.healthPermissionsRequested ? "Requested" : "Not requested",
            detail: snapshot.healthPermissionsRequested
                ? "Read-only access was requested for every supported Apple Health type currently available on this iPhone."
                : "Request read-only access for every supported Apple Health type currently available after pairing.",
            needsAttention: snapshot.hasCompleteReceiverSettings && !snapshot.healthPermissionsRequested
        )
    }

    private static func outboxLane(snapshot: CompanionSetupSnapshot) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "outbox",
            title: "Queued uploads",
            state: snapshot.pendingOutboxCount == 0 ? "Clear" : "Pending",
            detail: snapshot.pendingOutboxCount == 0
                ? "No unsent uploads are waiting."
                : "\(snapshot.pendingOutboxCount) queued upload(s) are waiting.",
            needsAttention: snapshot.pendingOutboxCount > 0
        )
    }

    private static func automaticSyncLane(backgroundSyncEnabled: Bool) -> CompanionStatusLane {
        CompanionStatusLane(
            id: "automaticSync",
            title: "Automatic sync",
            state: backgroundSyncEnabled ? "Best-effort on" : "Manual",
            detail: backgroundSyncEnabled
                ? "Every supported Apple Health type currently available on this iPhone is included. iOS decides background timing; Sync Now performs an immediate catch-up."
                : "Use Sync Now whenever you want to update; background sync is optional.",
            needsAttention: false
        )
    }
}

public final class CompanionHealthPermissionRequestStore {
    private enum Key {
        static let completedRuntimeTypeCodes =
            "healthBridge.companion.completedRuntimeHealthTypeCodes.v2"
    }

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var wasRequested: Bool {
        !requestedRuntimeTypeCodes.isEmpty
    }

    public var requestedRuntimeTypeCodes: [String] {
        Self.normalizedTypeCodes(
            userDefaults.stringArray(forKey: Key.completedRuntimeTypeCodes) ?? []
        )
    }

    @discardableResult
    public func invalidateIfRuntimeCoverageChanged(
        currentRuntimeTypeCodes: [String]
    ) -> Bool {
        guard wasRequested else { return false }
        guard requestedRuntimeTypeCodes
            != Self.normalizedTypeCodes(currentRuntimeTypeCodes) else {
            return false
        }
        userDefaults.removeObject(forKey: Key.completedRuntimeTypeCodes)
        return true
    }

    public func recordCompletedRequest(runtimeTypeCodes: [String]) {
        let normalizedTypeCodes = Self.normalizedTypeCodes(runtimeTypeCodes)
        guard !normalizedTypeCodes.isEmpty else {
            userDefaults.removeObject(forKey: Key.completedRuntimeTypeCodes)
            return
        }
        userDefaults.set(
            normalizedTypeCodes,
            forKey: Key.completedRuntimeTypeCodes
        )
    }

    private static func normalizedTypeCodes(_ typeCodes: [String]) -> [String] {
        Array(Set(typeCodes)).sorted()
    }
}
