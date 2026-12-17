import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ReceiverUploadResult: Equatable, Sendable {
    public let statusCode: Int
    public let responseBody: Data

    public init(statusCode: Int, responseBody: Data) {
        self.statusCode = statusCode
        self.responseBody = responseBody
    }
}

public enum ReceiverClientError: Error, Equatable, LocalizedError {
    case emptyBearerToken
    case nonHTTPResponse
    case sleepBaselineResetEpochConflict(minimumResetEpoch: UInt64)
    case unsuccessfulStatusCode(statusCode: Int, responseBody: Data)

    public var errorDescription: String? {
        switch self {
        case .emptyBearerToken:
            "Bearer token is empty."
        case .nonHTTPResponse:
            "Receiver returned a non-HTTP response."
        case .sleepBaselineResetEpochConflict(let minimumResetEpoch):
            "Receiver requires a Sleep reset epoch above \(minimumResetEpoch)."
        case .unsuccessfulStatusCode(let statusCode, _):
            "Receiver returned HTTP \(statusCode)."
        }
    }
}

// Project only the submitted keys that affect a Direct receipt or Sleep
// conflict. Receiver v1 permits categories and optional fields outside the
// companion's narrower HealthKit export model.
private struct SubmittedBatchKeys: Decodable {
    struct Source: Decodable { let source_key: String }
    struct HealthType: Decodable { let type_code: String }
    struct Sample: Decodable {
        let source_key: String
        let type_code: String
        let client_record_id: String
    }
    struct Record: Decodable {
        let source_key: String
        let client_record_id: String
    }
    struct Deletion: Decodable {
        let source_key: String
        let record_family: String
        let client_record_id: String
    }
    struct Sync: Decodable { let cursors: [HealthBridgeSyncCursor] }

    let sources: [Source]
    let health_types: [HealthType]
    let samples: [Sample]
    let workouts: [Record]
    let sleep_sessions: [Record]
    let deleted_records: [Deletion]
    let sync: Sync
}

// The Receiver binds every claimed phone key to one paired source before
// ingest. A legacy token can accept independent sources, but no phone keys.
private struct ReceiverSourceBinding {
    private let collapsePhoneAliases: Bool

    init(_ batch: SubmittedBatchKeys) throws {
        var keys = Set(batch.sources.map(\.source_key))
        keys.formUnion(batch.samples.lazy.map(\.source_key))
        keys.formUnion(batch.workouts.lazy.map(\.source_key))
        keys.formUnion(batch.sleep_sessions.lazy.map(\.source_key))
        keys.formUnion(batch.deleted_records.lazy.map(\.source_key))
        keys.formUnion(batch.sync.cursors.lazy.map(\.sourceKey))

        let phone = HealthBridgeAppleHealthSource.legacyPhoneSourceKey
        let prefix = phone + "."
        guard keys.count > 1, keys.contains(where: { $0 == phone || $0.hasPrefix(prefix) }) else {
            collapsePhoneAliases = false
            return
        }

        // A successful paired request can use the legacy phone name, the
        // installation UUID and its canonical hash. Never merge unrelated IDs.
        var installation: String?
        for key in keys where key != phone {
            guard key.hasPrefix(prefix),
                  let identity = Self.installationHash(String(key.dropFirst(prefix.count))),
                  installation == nil || installation == identity else {
                throw CocoaError(.coderInvalidValue)
            }
            installation = identity
        }
        collapsePhoneAliases = true
    }

    func key(_ source: String) -> String {
        collapsePhoneAliases ? HealthBridgeAppleHealthSource.legacyPhoneSourceKey : source
    }

    private static func installationHash(_ suffix: String) -> String? {
        if DeliveryProtocolV1.isLowercaseHex(suffix, count: 64) { return suffix }
        // Python UUID checks the length after removing dashes, then parses
        // base 16 (including a 0x prefix and single digit separators).
        let compact = suffix.replacingOccurrences(of: "-", with: "")
        guard compact.utf8.count == 32,
              compact.range(of: #"\A(?:0x_?)?[0-9a-f](?:_?[0-9a-f])*\z"#, options: .regularExpression) != nil
        else { return nil }
        let digits = compact.dropFirst(compact.hasPrefix("0x") ? 2 : 0).replacingOccurrences(of: "_", with: "")
        var uuid = String(repeating: "0", count: 32 - digits.utf8.count) + digits
        for position in [20, 16, 12, 8] {
            uuid.insert("-", at: uuid.index(uuid.startIndex, offsetBy: position))
        }
        let input = Data("health-bridge-pairing:installation:\(uuid)".utf8)
        return Data(SHA256.hash(data: input)).hexV1
    }
}

// Receiver ingest counts distinct keys in the bound submission, even on replay.
struct ReceiverBatchCounts: Codable, Equatable, Sendable {
    let source_count: Int
    let health_type_count: Int
    let sample_count: Int
    let workout_count: Int
    let sleep_session_count: Int
    let deleted_record_count: Int
    let sync_cursor_count: Int

    fileprivate init(_ batch: SubmittedBatchKeys, binding: ReceiverSourceBinding) {
        source_count = Set(batch.sources.map { binding.key($0.source_key) }).count
        health_type_count = Set(batch.health_types.map(\.type_code)).count
        sample_count = Set(batch.samples.map { [binding.key($0.source_key), $0.type_code, $0.client_record_id] }).count
        workout_count = Set(batch.workouts.map { [binding.key($0.source_key), $0.client_record_id] }).count
        sleep_session_count = Set(batch.sleep_sessions.map { [binding.key($0.source_key), $0.client_record_id] }).count
        deleted_record_count = Set(batch.deleted_records.map {
            [binding.key($0.source_key), $0.record_family, $0.client_record_id]
        }).count
        // Cursor kinds allow Unicode. Match Python's exact strings without Swift normalization.
        sync_cursor_count = Set(batch.sync.cursors.map {
            [Data(binding.key($0.sourceKey).utf8), Data($0.cursorKind.utf8)]
        }).count
    }
}

// Only the expected counts and optional ordered reset epoch need to survive
// suspension. Neither the source identifiers nor the anchor bytes do.
public struct ReceiverBatchExpectation: Codable, Equatable, Sendable {
    let counts: ReceiverBatchCounts
    let sleepResetEpoch: UInt64?

    public init(payload: Data) throws {
        let batch = try JSONDecoder().decode(SubmittedBatchKeys.self, from: payload)
        let binding = try ReceiverSourceBinding(batch)
        counts = ReceiverBatchCounts(batch, binding: binding)
        sleepResetEpoch = Self.resetEpoch(batch, binding: binding)
    }

    private static func resetEpoch(_ batch: SubmittedBatchKeys, binding: ReceiverSourceBinding) -> UInt64? {
        let resets = batch.sync.cursors.filter { $0.cursorKind == SleepSyncBatchFactory.baselineResetCursorKind }
        guard let first = resets.first, first.cursorValue.hasPrefix("v2:"),
              let epoch = UInt64(first.cursorValue.dropFirst(3)), epoch > 0,
              first.cursorValue == "v2:\(epoch)" else { return nil }
        let source = binding.key(first.sourceKey)
        guard batch.sources.contains(where: { binding.key($0.source_key) == source }),
              resets.allSatisfy({ binding.key($0.sourceKey) == source && $0.cursorValue == first.cursorValue }),
              batch.sync.cursors.contains(where: {
                  $0.cursorKind == SleepSyncBatchFactory.anchoredCursorKind && !$0.cursorValue.isEmpty
                      && binding.key($0.sourceKey) == source
              }) else { return nil }
        return epoch
    }

    static func permitsSleepRecovery(floor: UInt64, submitted: UInt64?) -> Bool {
        // Recovery reserves once above the floor, then the replacement
        // baseline reserves its own epoch after the old manifest is cleared.
        guard let submitted, submitted > 0 else { return false }
        return submitted < floor && floor < UInt64.max - 1
    }
}

enum ReceiverBatchResponse {
    case accepted
    case sleepConflict(UInt64)
    case rejected
}

private struct SleepBaselineEpochConflictResponse: Decodable {
    let error: String
    let minimumResetEpoch: UInt64

    enum CodingKeys: String, CodingKey {
        case error
        case minimumResetEpoch = "minimum_reset_epoch"
    }
}

public enum ReceiverIncomingPairingDecision: Equatable, Sendable {
    case importIncoming
    case resumeMatchingPending
    case rejectDifferentPending
}

public enum ReceiverIncomingPairingPolicy {
    public static func decision(
        hasPendingPairing: Bool,
        matchesPendingInvitation: Bool
    ) -> ReceiverIncomingPairingDecision {
        guard hasPendingPairing else { return .importIncoming }
        return matchesPendingInvitation ? .resumeMatchingPending : .rejectDifferentPending
    }
}

public struct ReceiverPairingCredential: Equatable, Sendable {
    public static let supportedSchemaID = "health_bridge.receiver_pairing_completion.v1"
    public static let supportedSchemaVersion = "1.0.0"

    public let label: String
    public let receiverURLString: String
    public let bearerToken: String
    public let tokenPrefix: String
    public let mailboxIdentity: MailboxConnectionIdentityV1?
}

public enum ReceiverPairingRedeemError: Error, Equatable, LocalizedError {
    case nonHTTPResponse
    case invitationInvalid
    case unsuccessfulStatusCode(Int)
    case invalidResponse
    case mismatchedReceiverURL
    case emptyBearerToken

    public var errorDescription: String? {
        switch self {
        case .nonHTTPResponse:
            return "Pairing server returned a non-HTTP response."
        case .invitationInvalid:
            return "Pairing invitation is invalid, expired, or already used."
        case .unsuccessfulStatusCode(let statusCode):
            return "Pairing invitation could not be redeemed (HTTP \(statusCode))."
        case .invalidResponse:
            return "Pairing server returned an invalid credential response."
        case .mismatchedReceiverURL:
            return "Pairing server returned credentials for a different receiver."
        case .emptyBearerToken:
            return "Pairing server returned an empty device credential."
        }
    }

    public var diagnosticCode: String {
        switch self {
        case .nonHTTPResponse:
            "pairing_redeem_non_http_response"
        case .invitationInvalid:
            "pairing_redeem_invitation_invalid"
        case .unsuccessfulStatusCode(let statusCode) where (100...599).contains(statusCode):
            "pairing_redeem_http_\(statusCode)"
        case .unsuccessfulStatusCode:
            "pairing_redeem_http_error"
        case .invalidResponse:
            "pairing_redeem_invalid_response"
        case .mismatchedReceiverURL:
            "pairing_redeem_receiver_url_mismatch"
        case .emptyBearerToken:
            "pairing_redeem_empty_device_credential"
        }
    }
}

public struct TerminalRequestLifecycleSnapshot: Equatable, Sendable {
    public let requestIsActive: Bool
    public let publicationIsSuppressed: Bool
    public let payloadAdmissionIsOpen: Bool

    public init(
        requestIsActive: Bool,
        publicationIsSuppressed: Bool,
        payloadAdmissionIsOpen: Bool
    ) {
        self.requestIsActive = requestIsActive
        self.publicationIsSuppressed = publicationIsSuppressed
        self.payloadAdmissionIsOpen = payloadAdmissionIsOpen
    }

    public var admitsUserAction: Bool {
        !requestIsActive && !publicationIsSuppressed
    }

    public var admitsPayloadAction: Bool {
        admitsUserAction && payloadAdmissionIsOpen
    }
}

public enum ReceiverConnectionTerminalBarrierError: Error, Equatable, Sendable {
    case backgroundPayloadCancellationNotFinalized
}

public enum ReceiverPairingCommitBarrierError: String, CaseIterable, Error, Sendable {
    case cancelled = "pairing_commit_cancelled"
    case generationInvalidationFailed = "pairing_commit_generation_failed"
    case backgroundPayloadCancellationNotFinalized = "pairing_commit_background_cleanup_pending"
    case outboxUnavailable = "pairing_commit_outbox_unavailable"
    case outboxUnreadable = "pairing_commit_outbox_unreadable"
    case outboxIdentityAdmissionNotReady = "pairing_commit_outbox_identity_not_ready"
    case outboxNotEmpty = "pairing_commit_outbox_not_empty"
    case outboxClearIntentActive = "pairing_commit_outbox_clear_pending"
}

@MainActor
public final class ReceiverConnectionTerminalBarrier {
    private var transitionIsActive = false
    private var transitionWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public var admissionIsOpen: Bool {
        !transitionIsActive
    }

    public func perform<Result>(
        closeAdmission: @MainActor () -> Void,
        invalidateGeneration: @MainActor () throws -> String,
        cancelAndAwaitPairing: @MainActor () async -> Void,
        cancelAndAwaitForegroundPayloads: @MainActor () async -> Void,
        drainBackgroundPayloads: @MainActor () async -> Bool,
        commit: @MainActor (String) async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        await acquireTransition()
        defer { releaseTransition() }
        try Task.checkCancellation()

        closeAdmission()
        let expectedGeneration = try invalidateGeneration()
        await cancelAndAwaitPairing()
        await cancelAndAwaitForegroundPayloads()
        guard await drainBackgroundPayloads() else {
            throw ReceiverConnectionTerminalBarrierError
                .backgroundPayloadCancellationNotFinalized
        }
        try Task.checkCancellation()
        return try await commit(expectedGeneration)
    }

    public func performRecovery<Result>(
        closeAdmission: @MainActor () -> Void,
        prepareRecovery: @MainActor () throws -> Void = {},
        cancelAndAwaitPairing: @MainActor () async -> Void,
        cancelAndAwaitForegroundPayloads: @MainActor () async -> Void,
        drainBackgroundPayloads: @MainActor () async -> Bool,
        commit: @MainActor () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        await acquireTransition()
        defer { releaseTransition() }
        try Task.checkCancellation()

        closeAdmission()
        try prepareRecovery()
        await cancelAndAwaitPairing()
        await cancelAndAwaitForegroundPayloads()
        guard await drainBackgroundPayloads() else {
            throw ReceiverConnectionTerminalBarrierError
                .backgroundPayloadCancellationNotFinalized
        }
        try Task.checkCancellation()
        return try await commit()
    }

    private func acquireTransition() async {
        if !transitionIsActive {
            transitionIsActive = true
            return
        }
        await withCheckedContinuation { continuation in
            transitionWaiters.append(continuation)
        }
    }

    private func releaseTransition() {
        guard !transitionWaiters.isEmpty else {
            transitionIsActive = false
            return
        }
        transitionWaiters.removeFirst().resume()
    }

    public func allowsPostResponseMutation(
        capturedGeneration: String,
        currentGeneration: String
    ) -> Bool {
        admissionIsOpen && capturedGeneration == currentGeneration
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class ReceiverClient: @unchecked Sendable {
    private static let healthCheckTimeout: TimeInterval = 5
    private static let pairingRedeemTimeout: TimeInterval = 15
    private static let uploadStallTimeout: TimeInterval = 120
    private static let uploadResourceTimeout: TimeInterval = 3_600
    private let session: URLSession
    private let ownsSession: Bool
    private let waitForDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void

    public static func foregroundSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = Self.uploadStallTimeout
        configuration.timeoutIntervalForResource = Self.uploadResourceTimeout
        return configuration
    }

    public init(
        session: URLSession? = nil,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        self.waitForDeadline = waitForDeadline
        ownsSession = session == nil
        self.session = session ?? URLSession(
            configuration: Self.foregroundSessionConfiguration(),
            delegate: RejectRedirects(),
            delegateQueue: nil
        )
    }

    deinit {
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    public static func healthURL(forBatchURL batchURL: URL) -> URL {
        guard var components = URLComponents(url: batchURL, resolvingAgainstBaseURL: false) else {
            return batchURL
        }
        components.percentEncodedPath = receiverEndpointPath(
            "/health",
            besideBatchPath: components.percentEncodedPath
        )
        components.query = nil
        components.fragment = nil
        return components.url ?? batchURL
    }

    public func healthCheck(forBatchURL batchURL: URL) async throws -> ReceiverUploadResult {
        let healthURL = Self.healthURL(forBatchURL: batchURL)
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = Self.healthCheckTimeout
        request.httpMethod = "GET"

        let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ReceiverClientError.nonHTTPResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw ReceiverClientError.unsuccessfulStatusCode(statusCode: httpResponse.statusCode, responseBody: data)
        }
        let start = Self.healthResponsePrefix(data)
        let mimeType = httpResponse.mimeType?.lowercased()
        // A proxy's leading HTML comment can push the document tag past the sniffing window.
        if !data.isEmpty && (mimeType == "text/html" || mimeType == "application/xhtml+xml"
            || start.hasPrefix("<!--") || start.hasPrefix("<!doctype html") || start.hasPrefix("<html")) {
            throw URLError(.cannotParseResponse)
        }
        return ReceiverUploadResult(statusCode: httpResponse.statusCode, responseBody: data)
    }

    private static func healthResponsePrefix(_ data: Data) -> String {
        // Skip padding without decoding or lowercasing an unbounded response body.
        var bytes = data.makeIterator()
        var decoder = UTF8()
        var padding = 0
        while case let .scalarValue(scalar) = decoder.decode(&bytes),
              scalar.properties.isWhitespace || scalar == "\u{FEFF}" {
            padding += scalar.utf8.count
        }
        return String(decoding: data.dropFirst(padding).prefix(512), as: UTF8.self).lowercased()
    }

    public func nutritionSupport(forBatchURL batchURL: URL, bearerToken: String) async -> NutritionSupport {
        NutritionSupport(capabilities: await receiverCapabilities(forBatchURL: batchURL, bearerToken: bearerToken))
    }

    public func receiverCapabilities(forBatchURL batchURL: URL, bearerToken: String) async -> ReceiverCapabilities? {
        let token = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty,
              var components = URLComponents(url: batchURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.percentEncodedPath = receiverEndpointPath(
            "/v1/capabilities",
            besideBatchPath: components.percentEncodedPath
        )
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = Self.healthCheckTimeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
            guard !Task.isCancelled, let http = response as? HTTPURLResponse,
                  http.statusCode == 200, http.url == url,
                  Self.isReceiverJSON(http.value(forHTTPHeaderField: "Content-Type")),
                  Self.hasNoStore(http.value(forHTTPHeaderField: "Cache-Control")) else { return nil }
            return ReceiverCapabilities.decodeHTTP(data)
        } catch {
            // A failed fresh probe must never inherit an earlier success.
            return nil
        }
    }

    private static func isReceiverJSON(_ value: String?) -> Bool {
        let pattern = #"\A[ \t]*application/json(?:[ \t]*;[ \t]*charset[ \t]*=[ \t]*(?:utf-8|"utf-8"))?[ \t]*\z"#
        return value?.lowercased().range(of: pattern, options: .regularExpression) != nil
    }

    private static func hasNoStore(_ value: String?) -> Bool {
        guard let value else { return false }
        var quoted = false
        var escaped = false
        var directive = ""
        var found = false
        for character in value + "," {
            if escaped {
                escaped = false
            } else if quoted && character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
            } else if !quoted && character == "," {
                if directive.trimmingCharacters(in: .whitespaces).lowercased() == "no-store" {
                    found = true
                }
                directive = ""
                continue
            }
            directive.append(character)
        }
        return found && !quoted
    }

    public func redeem(
        pendingPairing: ReceiverPendingPairing,
        mailboxPublicIdentity: MailboxPublicIdentity? = nil
    ) async throws -> ReceiverPairingCredential {
        guard let redeemURL = URL(string: pendingPairing.redeemURLString),
              let expectedReceiverURL = URL(string: pendingPairing.receiverURLString),
              ["http", "https"].contains(redeemURL.scheme?.lowercased() ?? ""),
              ["http", "https"].contains(expectedReceiverURL.scheme?.lowercased() ?? ""),
              redeemURL.host != nil,
              expectedReceiverURL.host != nil,
              Self.origin(of: redeemURL) == Self.origin(of: expectedReceiverURL)
        else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let mailboxRequested: Bool
        switch (pendingPairing.transport, mailboxPublicIdentity) {
        case (.direct, nil):
            mailboxRequested = false
        case (.mailbox, .some):
            mailboxRequested = true
        default:
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let body = try JSONEncoder().encode(
            PairingRedeemRequest(
                invitationSecret: pendingPairing.invitationSecret,
                invitationCode: pendingPairing.invitationCode,
                installationID: pendingPairing.installationID,
                deviceCredential: pendingPairing.deviceCredential,
                platform: pendingPairing.platform,
                deviceSigningPublicKey: mailboxPublicIdentity?
                    .signingPublicKey.base64URLEncodedString(),
                deviceAgreementPublicKey: mailboxPublicIdentity?
                    .agreementPublicKey.base64URLEncodedString()
            )
        )
        var request = URLRequest(url: redeemURL)
        request.timeoutInterval = Self.pairingRedeemTimeout
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ReceiverPairingRedeemError.nonHTTPResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 400,
               let payload = try? JSONDecoder().decode(PairingErrorPayload.self, from: data),
               payload.error == "pairing_invitation_invalid" {
                throw ReceiverPairingRedeemError.invitationInvalid
            }
            throw ReceiverPairingRedeemError.unsuccessfulStatusCode(httpResponse.statusCode)
        }
        let payload: PairingCompletionPayload
        do {
            payload = try JSONDecoder().decode(PairingCompletionPayload.self, from: data)
        } catch {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        guard payload.schemaID == ReceiverPairingCredential.supportedSchemaID,
              payload.schemaVersion == ReceiverPairingCredential.supportedSchemaVersion,
              let returnedReceiverURL = URL(string: payload.receiverURL),
              ["http", "https"].contains(returnedReceiverURL.scheme?.lowercased() ?? ""),
              returnedReceiverURL.host != nil
        else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        guard returnedReceiverURL.absoluteString == expectedReceiverURL.absoluteString else {
            throw ReceiverPairingRedeemError.mismatchedReceiverURL
        }
        let token = pendingPairing.deviceCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw ReceiverPairingRedeemError.emptyBearerToken
        }
        let mailboxIdentity = try Self.mailboxConnectionIdentity(
            payload: payload,
            pendingPairing: pendingPairing,
            deviceIdentity: mailboxPublicIdentity,
            required: mailboxRequested
        )
        return ReceiverPairingCredential(
            label: payload.label,
            receiverURLString: payload.receiverURL,
            bearerToken: token,
            tokenPrefix: String(token.prefix(11)),
            mailboxIdentity: mailboxIdentity
        )
    }

    private static func mailboxConnectionIdentity(
        payload: PairingCompletionPayload,
        pendingPairing: ReceiverPendingPairing,
        deviceIdentity: MailboxPublicIdentity?,
        required: Bool
    ) throws -> MailboxConnectionIdentityV1? {
        let fieldsAreAbsent = payload.mailboxProtocolVersion == nil
            && payload.mailboxReceiverID == nil
            && payload.mailboxDeviceID == nil
            && payload.mailboxReceiverBindingID == nil
            && payload.mailboxConnectionGeneration == nil
            && payload.mailboxReceiverSigningPublicKey == nil
            && payload.mailboxReceiverAgreementPublicKey == nil
            && payload.mailboxReceiverSigningKeyID == nil
            && payload.mailboxReceiverAgreementKeyID == nil
        if !required {
            guard fieldsAreAbsent else {
                throw ReceiverPairingRedeemError.invalidResponse
            }
            return nil
        }
        guard let deviceIdentity,
              payload.mailboxProtocolVersion == 1,
              let receiverIDString = payload.mailboxReceiverID,
              let receiverID = Data(hexV1: receiverIDString),
              receiverID.count == 16,
              receiverID.hexV1 == receiverIDString,
              let deviceIDString = payload.mailboxDeviceID,
              let deviceID = Data(hexV1: deviceIDString),
              deviceID.count == 16,
              deviceID.hexV1 == deviceIDString,
              let binding = payload.mailboxReceiverBindingID,
              Data(strictBase64URL: binding, count: 32) != nil,
              let generation = payload.mailboxConnectionGeneration,
              generation > 0,
              let receiverSigningEncoded = payload.mailboxReceiverSigningPublicKey,
              let receiverSigning = Data(
                  strictBase64URL: receiverSigningEncoded,
                  count: 32
              ),
              let receiverAgreementEncoded = payload.mailboxReceiverAgreementPublicKey,
              let receiverAgreement = Data(
                  strictBase64URL: receiverAgreementEncoded,
                  count: 32
              ),
              let receiverSigningKeyID = payload.mailboxReceiverSigningKeyID,
              mailboxKeyIdentifier(
                  algorithm: "ed25519",
                  publicKey: receiverSigning
              ) == receiverSigningKeyID,
              let receiverAgreementKeyID = payload.mailboxReceiverAgreementKeyID,
              mailboxKeyIdentifier(
                  algorithm: "x25519",
                  publicKey: receiverAgreement
              ) == receiverAgreementKeyID else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        return MailboxConnectionIdentityV1(
            receiverID: receiverIDString,
            deviceID: deviceIDString,
            devicePrincipal: installationPrincipal(pendingPairing.installationID),
            deviceSigningKeyID: deviceIdentity.signingKeyID,
            deviceAgreementKeyID: deviceIdentity.agreementKeyID,
            receiverSigningKeyID: receiverSigningKeyID,
            receiverAgreementKeyID: receiverAgreementKeyID,
            receiverSigningPublicKey: receiverSigningEncoded,
            receiverAgreementPublicKey: receiverAgreementEncoded,
            opaqueBinding: binding,
            connectionGeneration: UInt64(generation)
        )
    }

    fileprivate static func installationPrincipal(_ installationID: String) -> String {
        let material = Data("health-bridge-pairing:installation:\(installationID)".utf8)
        return "installation:" + Data(SHA256.hash(data: material)).hexV1
    }

    private static func origin(of url: URL) -> String {
        let port = url.port.map(String.init) ?? ""
        return "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? ""):\(port)"
    }

    static let maximumBatchResponseBytes = 65_536

    static func batchResponse(
        _ response: HTTPURLResponse, body: Data, expectedURL: URL,
        expectation: ReceiverBatchExpectation
    ) -> ReceiverBatchResponse {
        struct Receipt: Decodable {
            let status: String
            let source: String
        }

        guard ReceiverUploadRequestFactory.isBatchURL(expectedURL), response.url == expectedURL,
              response.statusCode == 202 || response.statusCode == 409,
              isReceiverJSON(response.value(forHTTPHeaderField: "Content-Type")),
              body.count <= maximumBatchResponseBytes, !body.contains(0),
              String(data: body, encoding: .utf8) != nil,
              DeliveryProtocolV1.isStrictReceiptJSON(body) else { return .rejected }

        let decoder = JSONDecoder()
        if response.statusCode == 409 {
            guard let conflict = try? decoder.decode(SleepBaselineEpochConflictResponse.self, from: body),
                  conflict.error == "sleep_baseline_reset_epoch_conflict",
                  ReceiverBatchExpectation.permitsSleepRecovery(
                      floor: conflict.minimumResetEpoch, submitted: expectation.sleepResetEpoch
                  ) else { return .rejected }
            return .sleepConflict(conflict.minimumResetEpoch)
        }
        guard let receipt = try? decoder.decode(Receipt.self, from: body),
              receipt.status == "succeeded", receipt.source == "receiver",
              let counts = try? decoder.decode(ReceiverBatchCounts.self, from: body),
              counts.source_count > 0, counts.health_type_count > 0,
              counts == expectation.counts else { return .rejected }
        return .accepted
    }

    public func upload(
        _ batchData: Data, to url: URL, bearerToken: String, deadline: ContinuousClock.Instant? = nil
    ) async throws -> ReceiverUploadResult {
        if let deadline {
            guard deadline > .now else { throw URLError(.timedOut) }
            // A request inactivity timeout cannot bound a trickling response.
            // Join cancellation before another transport can lease this file.
            return try await withThrowingTaskGroup(of: ReceiverUploadResult.self) { group in
                group.addTask { [self] in
                    try await post(batchData, to: url, bearerToken: bearerToken)
                }
                group.addTask { [waitForDeadline] in
                    try await waitForDeadline(deadline)
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        }
        return try await post(batchData, to: url, bearerToken: bearerToken)
    }

    private func post(_ batchData: Data, to url: URL, bearerToken: String) async throws -> ReceiverUploadResult {
        var request: URLRequest
        do {
            request = try ReceiverUploadRequestFactory.makeJSONPostRequest(url: url, bearerToken: bearerToken)
        } catch ReceiverUploadRequestFactoryError.emptyBearerToken {
            throw ReceiverClientError.emptyBearerToken
        }
        // As with background uploads, establish what can acknowledge these
        // exact bytes before sending them. Keep decoding details local.
        guard let expectation = try? ReceiverBatchExpectation(payload: batchData) else {
            throw CocoaError(.coderInvalidValue)
        }
        try Task.checkCancellation()
        request.timeoutInterval = Self.uploadStallTimeout
        request.httpBody = batchData

        let (bytes, response) = try await session.bytes(for: request, delegate: RejectRedirects())
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw ReceiverClientError.nonHTTPResponse
        }
        let rejected = ReceiverClientError.unsuccessfulStatusCode(statusCode: http.statusCode, responseBody: Data())
        var body = Data()
        for try await byte in bytes {
            guard body.count < Self.maximumBatchResponseBytes else {
                bytes.task.cancel()
                throw rejected
            }
            body.append(byte)
        }
        switch Self.batchResponse(http, body: body, expectedURL: url, expectation: expectation) {
        case .accepted:
            return ReceiverUploadResult(statusCode: http.statusCode, responseBody: Data())
        case .sleepConflict(let minimumResetEpoch):
            throw ReceiverClientError.sleepBaselineResetEpochConflict(minimumResetEpoch: minimumResetEpoch)
        case .rejected:
            throw rejected
        }
    }
}

public enum ReceiverPairingCancellationOutcome: Equatable, Sendable {
    case completed
    case committedCleanupPending
}

public enum NativeMailboxPairingRead: Sendable {
    case missing
    case downloading
    case available(Data)
}

// Operations only; pending state, authentication and commit remain coordinator-owned.
// Merely constructing this dependency performs no provider or filesystem access.
@MainActor
public struct NativeMailboxPairingIO {
    public let resolve: (MailboxBootstrapDescriptor) throws -> URL
    public let publish: (URL, Data) throws -> Void
    public let read: (URL) throws -> NativeMailboxPairingRead
    public let hydrate: (URL) throws -> Void
    public let wait: () async throws -> Void

    public init(
        resolve: @escaping (MailboxBootstrapDescriptor) throws -> URL,
        publish: @escaping (URL, Data) throws -> Void,
        read: @escaping (URL) throws -> NativeMailboxPairingRead,
        hydrate: @escaping (URL) throws -> Void,
        wait: @escaping () async throws -> Void
    ) {
        self.resolve = resolve
        self.publish = publish
        self.read = read
        self.hydrate = hydrate
        self.wait = wait
    }
}

@MainActor
public final class ReceiverPairingCoordinator {
    private let observationOutbox: @MainActor () -> FileOutbox?
    private let client: ReceiverClient
    private let stateStore: ReceiverPairingStateStore
    private let settingsStore: ReceiverSettingsStore
    private let mailboxKeyStore: MailboxKeyStore
    private let nativeMailboxIO: NativeMailboxPairingIO?

    public init(
        client: ReceiverClient,
        stateStore: ReceiverPairingStateStore,
        settingsStore: ReceiverSettingsStore,
        observationOutbox: @escaping @MainActor () -> FileOutbox? = { nil },
        mailboxKeyStore: MailboxKeyStore = MailboxKeyStore(
            service: HealthBridgeAppIdentity.mailboxKeychainServiceName
        ),
        nativeMailboxIO: NativeMailboxPairingIO? = nil
    ) {
        self.client = client
        self.stateStore = stateStore
        self.observationOutbox = observationOutbox
        self.settingsStore = settingsStore
        self.mailboxKeyStore = mailboxKeyStore
        self.nativeMailboxIO = nativeMailboxIO
    }

    public func pair(
        invitation: ReceiverPairingInvitation,
        expectedGeneration: String? = nil
    ) async throws -> ReceiverPairingCredential {
        let expectedGeneration = expectedGeneration ?? settingsStore.receiverSettingsGenerationToken
        try preflightNewPairing(expectedGeneration: expectedGeneration)
        return try await complete(
            stateStore.stage(invitation: invitation),
            expectedGeneration: expectedGeneration
        )
    }

    public func pair(
        manualPairing: ReceiverManualPairing,
        expectedGeneration: String? = nil
    ) async throws -> ReceiverPairingCredential {
        let expectedGeneration = expectedGeneration ?? settingsStore.receiverSettingsGenerationToken
        try preflightNewPairing(expectedGeneration: expectedGeneration)
        return try await complete(
            stateStore.stage(manualPairing: manualPairing),
            expectedGeneration: expectedGeneration
        )
    }

    public func resumePendingPairing(
        expectedGeneration: String? = nil
    ) async throws -> ReceiverPairingCredential? {
        let expectedGeneration = expectedGeneration ?? settingsStore.receiverSettingsGenerationToken
        if let pending = try stateStore.loadPending(), pending.mailboxBootstrap != nil {
            let cancelling = try stateStore.hasPendingCancellation()
            if pending.nativeCancellationConfirmed || cancelling || settingsStore.terminalCancellationExpectedGeneration != nil {
                try await resumeNativeCancellation(pending)
                return nil
            }
        }
        if try finishPendingCancellationIfNeeded(expectedGeneration: expectedGeneration) {
            return nil
        }
        guard let pending = try stateStore.loadPending() else { return nil }
        return try await complete(
            pending,
            expectedGeneration: expectedGeneration
        )
    }

    public func hasPendingPairing() throws -> Bool {
        try stateStore.loadPending() != nil
            || stateStore.hasPendingCancellation()
            || settingsStore.terminalCancellationExpectedGeneration != nil
    }

    public func hasPendingCancellationRecovery() throws -> Bool {
        try stateStore.hasPendingCancellation()
            || settingsStore.terminalCancellationExpectedGeneration != nil
    }

    // A crash can leave just one marker. Every surviving marker must name
    // the current Direct generation before recovery can bypass order adoption.
    func isCancellingDirectConnection(expectedGeneration: String) throws -> Bool {
        guard let record = try settingsStore.currentConnectionRecordV2(),
              record.activation == .paired(activeTransport: .directHTTP),
              "g\(record.localScope.generation)" == expectedGeneration,
              try stateStore.loadPending()?.mailboxBootstrap == nil else { return false }
        let intent = settingsStore.terminalCancellationExpectedGeneration
        guard intent == nil || intent == expectedGeneration else { return false }
        if try stateStore.hasPendingCancellation() {
            return try stateStore.pendingCancellationExpectedGeneration() == expectedGeneration
        }
        return intent != nil
    }

    public func pendingPairingMatches(_ invitation: ReceiverPairingInvitation) throws -> Bool {
        guard let pending = try stateStore.loadPending() else { return false }
        return pending.matches(
            receiverURLString: invitation.receiverURLString,
            redeemURLString: invitation.redeemURLString,
            invitationSecret: invitation.invitationSecret,
            invitationCode: nil,
            transport: invitation.transport,
            mailboxBootstrap: invitation.mailboxBootstrap,
            expiresAt: invitation.mailboxBootstrap == nil ? nil : invitation.expiresAt
        )
    }

    public func beginPendingCancellation(
        expectedGeneration: String? = nil
    ) throws {
        let expectedGeneration = expectedGeneration ?? settingsStore.receiverSettingsGenerationToken
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        var durableMarkerWritten = false
        var firstPersistenceError: Error?
        do {
            try settingsStore.beginTerminalCancellationIntent(
                expectedGeneration: expectedGeneration
            )
            durableMarkerWritten = true
        } catch {
            firstPersistenceError = error
        }
        do {
            try stateStore.beginPendingCancellation(
                expectedGeneration: expectedGeneration
            )
            durableMarkerWritten = true
        } catch {
            if firstPersistenceError == nil {
                firstPersistenceError = error
            }
        }
        guard durableMarkerWritten else {
            throw firstPersistenceError ?? ReceiverSettingsRecordError.persistenceFailed
        }
    }

    @discardableResult
    public func cancelPendingPairing(
        expectedGeneration: String? = nil
    ) throws -> ReceiverPairingCancellationOutcome {
        let expectedGeneration = expectedGeneration ?? settingsStore.receiverSettingsGenerationToken
        try beginPendingCancellation(expectedGeneration: expectedGeneration)
        if let pending = try stateStore.loadPending(), pending.mailboxBootstrap != nil,
           pending.publicationMayHaveOccurred, !pending.nativeCancellationConfirmed {
            return .committedCleanupPending
        }
        do {
            _ = try finishPendingCancellationIfNeeded(
                expectedGeneration: expectedGeneration
            )
            return .completed
        } catch {
            if (try? settingsStore.receiverSettingsAreCleared()) == true {
                return .committedCleanupPending
            }
            throw error
        }
    }

    @discardableResult
    public func finishPendingCancellationIfNeeded(
        expectedGeneration: String? = nil
    ) throws -> Bool {
        let hasCancellationMarker = try stateStore.hasPendingCancellation()
        let terminalIntentGeneration = settingsStore.terminalCancellationExpectedGeneration
        if let pending = try stateStore.loadPending(), pending.mailboxBootstrap != nil,
           hasCancellationMarker || terminalIntentGeneration != nil || pending.nativeCancellationConfirmed {
            guard !pending.publicationMayHaveOccurred || pending.nativeCancellationConfirmed else {
                throw ReceiverPairingStateError.nativeCancellationRequiresReceipt
            }
            let confirmed: ReceiverPendingPairing
            if pending.nativeCancellationConfirmed { confirmed = pending }
            else { confirmed = try stateStore.confirmNativeCancellation(pending) }
            try finishNativeCancellation(confirmed)
            return true
        }
        guard hasCancellationMarker || terminalIntentGeneration != nil else { return false }
        let markerGeneration = hasCancellationMarker
            ? try stateStore.pendingCancellationExpectedGeneration()
            : nil
        guard let cancellationGeneration = markerGeneration ?? terminalIntentGeneration else {
            throw ReceiverPairingStateError.legacyCancellationRequiresRetry
        }
        let receiverSettingsWereCleared = try settingsStore.receiverSettingsAreCleared()
        let currentGeneration = settingsStore.receiverSettingsGenerationToken
        if cancellationGeneration != currentGeneration {
            try stateStore.clearPending()
            if hasCancellationMarker {
                try stateStore.finishPendingCancellation()
            }
            if terminalIntentGeneration != nil {
                if receiverSettingsWereCleared {
                    try settingsStore
                        .finishTerminalCancellationIntentAfterCommittedReceiverClear()
                } else {
                    try settingsStore.finishTerminalCancellationIntent()
                }
            }
            return true
        }
        let expectedGeneration = expectedGeneration ?? cancellationGeneration
        try settingsStore.clearReceiverSettings(expectedGeneration: expectedGeneration)
        try stateStore.clearPending()
        if hasCancellationMarker {
            try stateStore.finishPendingCancellation()
        }
        if terminalIntentGeneration != nil {
            if receiverSettingsWereCleared {
                try settingsStore.finishTerminalCancellationIntentAfterCommittedReceiverClear()
            } else {
                try settingsStore.finishTerminalCancellationIntent()
            }
        }
        return true
    }

    private func complete(
        _ staged: ReceiverPendingPairing,
        expectedGeneration: String
    ) async throws -> ReceiverPairingCredential {
        try Task.checkCancellation()
        let queue = try currentOutbox()
        guard try stateStore.loadPending() == staged,
              try stateStore.existingInstallationID() == staged.installationID else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if staged.mailboxBootstrap != nil {
            return try await completeNative(staged, expectedGeneration: expectedGeneration)
        }
        if let promoted = try promotedCredential(staged) {
            guard settingsStore.receiverSettingsGenerationToken == expectedGeneration,
                  settingsStore.terminalCancellationExpectedGeneration == nil,
                  try !stateStore.hasPendingCancellation() else { throw ReceiverSettingsGenerationError.staleGeneration }
            try stateStore.clearPending()
            return promoted
        }
        let binding = try eligibleBinding(in: queue, expectedGeneration: expectedGeneration)
        let pending = try stateStore.markRedemptionReady(staged, binding: binding)
        let credential: ReceiverPairingCredential
        do {
            let mailboxIdentity: MailboxPublicIdentity?
            if pending.transport == .mailbox {
                do {
                    mailboxIdentity = try mailboxKeyStore.loadOrCreate()
                } catch let error as MailboxKeyStoreError {
                    throw ReceiverPairingPreflightError.mailboxKey(
                        MailboxKeyPairingPreflightFailure(error)
                    )
                }
            } else {
                mailboxIdentity = nil
            }
            if let mailboxIdentity {
                credential = try await client.redeem(
                    pendingPairing: pending,
                    mailboxPublicIdentity: mailboxIdentity
                )
            } else {
                credential = try await client.redeem(pendingPairing: pending)
            }
        } catch let error as ReceiverPairingRedeemError {
            if error == .invitationInvalid,
               settingsStore.receiverSettingsGenerationToken == expectedGeneration {
                try? stateStore.clearPending()
            }
            throw error
        }
        try Task.checkCancellation()
        guard try currentOutbox() === queue, try stateStore.loadPending() == pending,
              try stateStore.existingInstallationID() == pending.installationID,
              try eligibleBinding(in: queue, expectedGeneration: expectedGeneration) == binding else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if let mailboxIdentity = credential.mailboxIdentity {
            try stateStore.recordMailboxRedemption(mailboxIdentity, for: pending)
            try settingsStore.saveMailboxPairing(
                receiverURLString: credential.receiverURLString,
                bearerToken: credential.bearerToken,
                mailboxIdentity: mailboxIdentity,
                expectedGeneration: expectedGeneration
            )
        } else {
            try settingsStore.save(
                receiverURLString: credential.receiverURLString,
                bearerToken: credential.bearerToken,
                expectedGeneration: expectedGeneration,
                rotateBindingID: true
            )
        }
        try stateStore.clearPending()
        return credential
    }

    private func currentOutbox() throws -> FileOutbox {
        guard let queue = observationOutbox() else { throw ReceiverPairingStateError.outboxUnavailable }
        try queue.requireUploadAdmission()
        guard try queue.pendingItems().isEmpty, try queue.acceptedFinalizationHold() == nil else {
            throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
        }
        return queue
    }

    private func preflightNewPairing(expectedGeneration: String) throws {
        try Task.checkCancellation()
        let queue = try currentOutbox()
        guard try stateStore.loadPending() == nil else { return }
        let binding = try eligibleBinding(in: queue, expectedGeneration: expectedGeneration)
        if binding.isEmpty { try stateStore.prepareUnpairedEnrollment(settings: settingsStore) }
    }

    private func eligibleBinding(in queue: FileOutbox, expectedGeneration: String) throws -> String {
        let binding = try settingsStore.ensureAtomicConnectionRecord()
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration,
              settingsStore.terminalCancellationExpectedGeneration == nil,
              try !stateStore.hasPendingCancellation() else { throw ReceiverSettingsGenerationError.staleGeneration }
        if let binding {
            try stateStore.prepareObservationOrder(in: queue, binding: binding)
            // Receiver 1.3 exposes no database identity. A new credential
            // cannot inherit an issued order, even at the same endpoint.
            guard try !queue.hasIssuedObservation() else { throw ReceiverPairingStateError.orderedSource }
            return binding
        }
        guard try settingsStore.receiverSettingsAreCleared() else { throw ReceiverSettingsRecordError.invalidRecord }
        return ""
    }

    public func pendingCredentialIsPromoted() throws -> Bool {
        guard let pending = try stateStore.loadPending() else { return false }
        return try promotedCredential(pending) != nil
    }

    private func promotedCredential(_ pending: ReceiverPendingPairing) throws -> ReceiverPairingCredential? {
        guard pending.mailboxBootstrap == nil, let record = try settingsStore.currentConnectionRecordV2(),
              try stateStore.existingInstallationID() == pending.installationID else { return nil }
        let direct = DirectHTTPConnectionConfigurationV1(
            receiverURLString: pending.receiverURLString, bearerToken: pending.deviceCredential
        )
        let mailbox: MailboxConnectionIdentityV1?
        switch (pending.transport, record.activation) {
        case (.direct, .paired(.directHTTP)):
            guard record.transportConfigurations == [.directHTTP(activation: .active, configuration: direct)]
            else { return nil }
            mailbox = nil
        case (.mailbox, .paired(.mailbox)):
            // URL-based Mailbox stores the redeemed credential on its inactive
            // HTTP transport. Native URL-free pairing has separate receipts.
            let keys = try mailboxKeyStore.publicSummary()
            guard case .available(let identity) = record.mailboxIdentity,
                  pending.redeemedMailboxIdentity.map({ $0 == identity }) ?? true,
                  record.localScope.bindingID == identity.opaqueBinding,
                  identity.devicePrincipal == ReceiverClient.installationPrincipal(pending.installationID),
                  keys.state == .active, keys.signingKeyID == identity.deviceSigningKeyID,
                  keys.agreementKeyID == identity.deviceAgreementKeyID,
                  record.transportConfigurations == [
                    .directHTTP(activation: .inactive, configuration: direct),
                    .mailbox(activation: .active, configuration: .init())
                  ] else { throw ReceiverPairingStateError.pendingPairingConflict }
            mailbox = identity
        default:
            return nil
        }
        return ReceiverPairingCredential(
            label: pending.label, receiverURLString: direct.receiverURLString, bearerToken: direct.bearerToken,
            tokenPrefix: String(direct.bearerToken.prefix(11)), mailboxIdentity: mailbox
        )
    }

    private func completeNative(_ initial: ReceiverPendingPairing, expectedGeneration: String) async throws -> ReceiverPairingCredential {
        var pending = initial
        try Task.checkCancellation()
        guard try stateStore.loadPending() == pending, try !stateStore.hasPendingCancellation(),
              settingsStore.terminalCancellationExpectedGeneration == nil, !pending.nativeCancellationConfirmed else {
            throw CancellationError()
        }
        if pending.sealedRequest == nil {
            try settingsStore.requireNativePairingAdmission(expectedGeneration: expectedGeneration)
            try requireUnexpiredNativeInvitation(pending)
            let request = try NativeMailboxPairing.seal(pending, keys: mailboxKeyStore)
            pending = try stateStore.saveNativeRequest(request, for: pending, generation: expectedGeneration)
        }
        if !pending.publicationMayHaveOccurred { try requireUnexpiredNativeInvitation(pending) }
        let device = try NativeMailboxPairing.verifyRequest(pending, keys: mailboxKeyStore)
        let identity = try NativeMailboxPairing.identity(pending, device: device)
        try requireNativeAuthority(pending, identity: identity)
        guard let descriptor = pending.mailboxBootstrap, let request = pending.sealedRequest,
              let generation = pending.nativeExpectedGeneration else { throw ReceiverPairingRedeemError.invalidResponse }
        let io = nativeMailboxIO ?? NativeMailboxPairingIO.live()
        try requireNativeAuthority(pending, identity: identity)
        let directory = try io.resolve(descriptor)
        try requireNativeAuthority(pending, identity: identity)
        // A crash, cancelled Task, or provider error after this write is ambiguous.
        // Only a request-bound cancellation receipt may retire that authority.
        pending = try stateStore.markNativePublication(pending)
        try requireNativeAuthority(pending, identity: identity)
        try io.publish(directory.appendingPathComponent("request.hbp"), request)
        try requireNativeAuthority(pending, identity: identity)
        let response = try await nativeResponse("completion.hbp", directory: directory, io: io) {
            try self.requireNativeAuthority(pending, identity: identity)
        }
        let credential = try NativeMailboxPairing.openCompletion(response, pending: pending, keys: mailboxKeyStore)
        guard credential.mailboxIdentity == identity else { throw ReceiverPairingRedeemError.invalidResponse }
        try requireNativeAuthority(pending, identity: identity)
        try settingsStore.saveNativeMailboxPairing(identity, expectedGeneration: generation)
        try stateStore.clearCommittedNativePending(pending)
        return credential
    }

    private func requireUnexpiredNativeInvitation(_ pending: ReceiverPendingPairing) throws {
        guard let expiresAt = pending.expiresAt, let expiry = ISO8601DateFormatter().date(from: expiresAt), expiry > Date() else {
            throw ReceiverPairingRedeemError.invitationInvalid
        }
    }

    private func requireNativeAuthority(_ pending: ReceiverPendingPairing, identity: MailboxConnectionIdentityV1) throws {
        try Task.checkCancellation()
        guard try stateStore.loadPending() == pending, try !stateStore.hasPendingCancellation(),
              settingsStore.terminalCancellationExpectedGeneration == nil, !pending.nativeCancellationConfirmed,
              let generation = pending.nativeExpectedGeneration else { throw CancellationError() }
        try settingsStore.requireNativePairingAuthority(identity, generation: generation)
    }

    private func resumeNativeCancellation(_ pending: ReceiverPendingPairing) async throws {
        try requireNativeCancellationAuthority(pending)
        if pending.nativeCancellationConfirmed || !pending.publicationMayHaveOccurred {
            let confirmed: ReceiverPendingPairing
            if pending.nativeCancellationConfirmed { confirmed = pending }
            else { confirmed = try stateStore.confirmNativeCancellation(pending) }
            try finishNativeCancellation(confirmed)
            return
        }
        guard let descriptor = pending.mailboxBootstrap, let request = pending.sealedRequest else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let io = nativeMailboxIO ?? NativeMailboxPairingIO.live()
        let directory = try io.resolve(descriptor)
        try requireNativeCancellationAuthority(pending)
        let cancelURL = directory.appendingPathComponent("cancel.hbp")
        let existing = try await readNativeFile(cancelURL, io: io, allowInitialAbsence: true) {
            try self.requireNativeCancellationAuthority(pending)
        }
        let cancel = try NativeMailboxPairing.cancellation(pending, keys: mailboxKeyStore, existing: existing)
        try requireNativeCancellationAuthority(pending)
        // Publish intent first: if the original provider effect never completed,
        // the receiver must see cancellation when the exact request arrives.
        try io.publish(cancelURL, cancel)
        try requireNativeCancellationAuthority(pending)
        try io.publish(directory.appendingPathComponent("request.hbp"), request)
        try requireNativeCancellationAuthority(pending)
        let response = try await nativeResponse("cancelled.hbp", directory: directory, io: io) {
            try self.requireNativeCancellationAuthority(pending)
        }
        try NativeMailboxPairing.verifyCancellationReceipt(response, pending: pending)
        try requireNativeCancellationAuthority(pending)
        let confirmed = try stateStore.confirmNativeCancellation(pending)
        try finishNativeCancellation(confirmed)
    }

    private func requireNativeCancellationAuthority(_ pending: ReceiverPendingPairing) throws {
        try Task.checkCancellation()
        let cancelling = try stateStore.hasPendingCancellation()
        guard try stateStore.loadPending() == pending,
              pending.nativeCancellationConfirmed || cancelling
                || settingsStore.terminalCancellationExpectedGeneration != nil else { throw CancellationError() }
    }

    private func finishNativeCancellation(_ pending: ReceiverPendingPairing) throws {
        guard pending.nativeCancellationConfirmed, try stateStore.loadPending() == pending else { throw CancellationError() }
        if pending.publicationMayHaveOccurred, let generation = pending.nativeExpectedGeneration {
            let device = try NativeMailboxPairing.verifyRequest(pending, keys: mailboxKeyStore)
            let identity = try NativeMailboxPairing.identity(pending, device: device)
            try settingsStore.clearCancelledNativePairing(identity, generation: generation)
        }
        // Confirmed lives in the pending record until all other markers are gone.
        // A partial cleanup cannot enter HTTP cancellation or activate completion.
        try settingsStore.finishTerminalCancellationIntent()
        try stateStore.finishPendingCancellation()
        try stateStore.clearPending()
    }

    private func nativeResponse(
        _ name: String, directory: URL, io: NativeMailboxPairingIO, requireAuthority: () throws -> Void
    ) async throws -> Data {
        guard let response = try await readNativeFile(
            directory.appendingPathComponent(name), io: io, allowInitialAbsence: false, requireAuthority: requireAuthority
        ) else { throw MailboxLocatorError.storageFailure }
        return response
    }

    private func readNativeFile(
        _ url: URL, io: NativeMailboxPairingIO, allowInitialAbsence: Bool, requireAuthority: () throws -> Void
    ) async throws -> Data? {
        for attempt in 0..<15 {
            try requireAuthority()
            try io.hydrate(url)
            try requireAuthority()
            let result = try io.read(url)
            try requireAuthority()
            switch result {
            case .available(let bytes):
                guard !bytes.isEmpty, bytes.count <= NativeMailboxPairing.maximumBytes else {
                    throw ReceiverPairingRedeemError.invalidResponse
                }
                return bytes
            case .missing where attempt == 0 && allowInitialAbsence:
                return nil
            case .missing, .downloading:
                break
            }
            if attempt < 14 {
                try await io.wait()
                try requireAuthority()
            }
        }
        throw MailboxLocatorError.storageFailure
    }

}

private struct PairingRedeemRequest: Encodable {
    let invitationSecret: String?
    let invitationCode: String?
    let installationID: String
    let deviceCredential: String
    let platform: String
    let deviceSigningPublicKey: String?
    let deviceAgreementPublicKey: String?

    enum CodingKeys: String, CodingKey {
        case invitationSecret = "invitation_secret"
        case invitationCode = "invitation_code"
        case installationID = "installation_id"
        case deviceCredential = "device_credential"
        case platform
        case deviceSigningPublicKey = "device_signing_public_key"
        case deviceAgreementPublicKey = "device_agreement_public_key"
    }
}

private struct PairingErrorPayload: Decodable {
    let error: String
}

private struct PairingCompletionPayload: Decodable {
    let schemaID: String
    let schemaVersion: String
    let label: String
    let receiverURL: String
    let mailboxProtocolVersion: Int?
    let mailboxReceiverID: String?
    let mailboxDeviceID: String?
    let mailboxReceiverBindingID: String?
    let mailboxConnectionGeneration: Int?
    let mailboxReceiverSigningPublicKey: String?
    let mailboxReceiverAgreementPublicKey: String?
    let mailboxReceiverSigningKeyID: String?
    let mailboxReceiverAgreementKeyID: String?

    enum CodingKeys: String, CodingKey {
        case schemaID = "schema_id"
        case schemaVersion = "schema_version"
        case label
        case receiverURL = "receiver_url"
        case mailboxProtocolVersion = "mailbox_protocol_version"
        case mailboxReceiverID = "mailbox_receiver_id"
        case mailboxDeviceID = "mailbox_device_id"
        case mailboxReceiverBindingID = "mailbox_receiver_binding_id"
        case mailboxConnectionGeneration = "mailbox_connection_generation"
        case mailboxReceiverSigningPublicKey = "mailbox_receiver_signing_public_key"
        case mailboxReceiverAgreementPublicKey = "mailbox_receiver_agreement_public_key"
        case mailboxReceiverSigningKeyID = "mailbox_receiver_signing_key_id"
        case mailboxReceiverAgreementKeyID = "mailbox_receiver_agreement_key_id"
    }
}

extension NativeMailboxPairingIO {
    static func live() -> NativeMailboxPairingIO {
        var locator: MailboxPairingLocatorV1?
        @MainActor func checked(_ url: URL) throws -> MailboxPairingLocatorV1 {
            guard let locator else { throw MailboxLocatorError.containerUnavailable }
            try MailboxLocatorV1.requirePairingFile(url, locator: locator)
            return locator
        }
        return NativeMailboxPairingIO(resolve: { descriptor in
            #if !HEALTH_BRIDGE_MAILBOX_QA
            let resolved = try MailboxLocatorV1.resolvePairing(invitationID: descriptor.invitationID)
            locator = resolved
            return resolved.directory
            #else
            throw MailboxLocatorError.containerUnavailable
            #endif
        }, publish: { url, bytes in
            try FileProviderMailboxEnvelopePublisher().publishPairing(bytes, to: url, locator: checked(url))
        }, read: { url in
            let locator = try checked(url)
            guard try MailboxLocatorV1.pairingFileExists(url, locator: locator) else { return .missing }
            #if os(iOS)
            let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current { return .downloading }
            #endif
            let bytes = try MailboxRegularFileReader.read(url, maximumBytes: 65_536) {
                try MailboxLocatorV1.revalidatePairing(locator)
            }
            try MailboxLocatorV1.revalidatePairing(locator)
            return .available(bytes)
        }, hydrate: { url in
            let locator = try checked(url)
            if try MailboxLocatorV1.pairingFileExists(url, locator: locator) {
                #if os(iOS)
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                #endif
            }
            try MailboxLocatorV1.revalidatePairing(locator)
        }, wait: { try await Task.sleep(for: .seconds(1)) })
    }
}

// Native enrollment wire belongs to the existing pairing coordinator. Kept in
// this target member so both the package and the App compile the same codec.
private enum NativeMailboxPairing {
    static let maximumBytes = 65_536
    private static let domain = "health-bridge/mailbox-pairing/v1/"
    private static let requestFields: Set<String> = [
        "v", "kind", "invitation_id", "sender_signing_public_key", "ephemeral_public_key", "nonce", "ciphertext", "signature",
    ]
    private static let completionFields: Set<String> = [
        "v", "kind", "invitation_id", "sender_signing_public_key", "request_sha256", "nonce", "ciphertext", "signature",
    ]
    private static let cancellationFields: Set<String> = [
        "v", "kind", "invitation_id", "request_sha256", "sender_signing_public_key", "signature",
    ]

    static func activeIdentity(_ keys: MailboxKeyStore) throws -> MailboxPublicIdentity {
        // A persisted request must never initialize replacement keys on replay.
        _ = try keys.agreementPrivateKey()
        return try keys.loadOrCreate()
    }

    static func seal(_ pending: ReceiverPendingPairing, keys: MailboxKeyStore) throws -> Data {
        try pending.validateNativeState()
        guard let bootstrap = pending.mailboxBootstrap, let secret = pending.invitationSecret else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try exchange(ephemeral, peer: bytes(bootstrap.receiverAgreementPublicKey, count: 32))
        let identity = try keys.loadOrCreate()
        let nonce = AES.GCM.Nonce()
        var envelope: [String: HBJCS1Value] = [
            "v": .integer(1), "kind": .string("request"), "invitation_id": .string(bootstrap.invitationID),
            "sender_signing_public_key": .string(identity.signingPublicKey.base64URLEncodedString()),
            "ephemeral_public_key": .string(ephemeral.publicKey.rawRepresentation.base64URLEncodedString()),
            "nonce": .string(nonce.withUnsafeBytes { Data($0) }.base64URLEncodedString()),
        ]
        let plaintext: [String: HBJCS1Value] = [
            "invitation_secret": .string(secret), "installation_id": .string(pending.installationID),
            "device_credential": .string(pending.deviceCredential), "platform": .string("ios"),
            "device_signing_public_key": .string(identity.signingPublicKey.base64URLEncodedString()),
            "device_agreement_public_key": .string(identity.agreementPublicKey.base64URLEncodedString()),
        ]
        let sealed = try AES.GCM.seal(canonical(plaintext),
            using: derive(shared, salt: invitationBytes(bootstrap), purpose: "request/key"), nonce: nonce,
            authenticating: prefixed("request/aad\0", fields: envelope))
        envelope["ciphertext"] = .string((sealed.ciphertext + sealed.tag).base64URLEncodedString())
        envelope["signature"] = .string(try keys.sign(prefixed("request/signature\0", fields: envelope)).base64URLEncodedString())
        return try bounded(canonical(envelope))
    }

    static func verifyRequest(_ pending: ReceiverPendingPairing, keys: MailboxKeyStore) throws -> MailboxPublicIdentity {
        guard let request = pending.sealedRequest, let bootstrap = pending.mailboxBootstrap else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let identity = try activeIdentity(keys)
        var fields = try object(request, keys: requestFields)
        guard fields["v"] == .integer(1), fields["kind"] == .string("request"),
              fields["invitation_id"] == .string(bootstrap.invitationID),
              fields["sender_signing_public_key"] == .string(identity.signingPublicKey.base64URLEncodedString()) else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        _ = try bytes(string(fields, "ephemeral_public_key"), count: 32)
        _ = try bytes(string(fields, "nonce"), count: 12)
        guard try bytes(string(fields, "ciphertext")).count >= 16 else { throw ReceiverPairingRedeemError.invalidResponse }
        let signature = try bytes(string(fields, "signature"), count: 64)
        fields.removeValue(forKey: "signature")
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: identity.signingPublicKey)
        guard try publicKey.isValidSignature(signature, for: prefixed("request/signature\0", fields: fields)) else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        return identity
    }

    static func identity(_ pending: ReceiverPendingPairing, device: MailboxPublicIdentity) throws -> MailboxConnectionIdentityV1 {
        guard let bootstrap = pending.mailboxBootstrap else { throw ReceiverPairingRedeemError.invalidResponse }
        let signing = try bytes(bootstrap.receiverSigningPublicKey, count: 32)
        let agreement = try bytes(bootstrap.receiverAgreementPublicKey, count: 32)
        let installation = hash(Data("health-bridge-pairing:installation:\(pending.installationID)".utf8))
        let receiverID = hash(Data("health-bridge/mailbox/v1/receiver-id\0".utf8) + signing).prefixDataV1(16)
        let deviceID = hash(Data("health-bridge/mailbox/v1/device-id\0".utf8) + installation).prefixDataV1(16)
        let binding = hash(Data("health-bridge/mailbox/v1/connection-binding\0".utf8)
            + receiverID + deviceID + device.signingPublicKey + device.agreementPublicKey + signing + agreement)
        return MailboxConnectionIdentityV1(
            receiverID: receiverID.hexV1, deviceID: deviceID.hexV1,
            devicePrincipal: "installation:" + installation.hexV1,
            deviceSigningKeyID: device.signingKeyID, deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningKeyID: try DeliveryProtocolV1.keyID(algorithm: "ed25519", publicKey: signing),
            receiverAgreementKeyID: try DeliveryProtocolV1.keyID(algorithm: "x25519", publicKey: agreement),
            receiverSigningPublicKey: bootstrap.receiverSigningPublicKey,
            receiverAgreementPublicKey: bootstrap.receiverAgreementPublicKey,
            opaqueBinding: binding.base64URLEncodedString(), connectionGeneration: 1)
    }

    static func openCompletion(_ encoded: Data, pending: ReceiverPendingPairing, keys: MailboxKeyStore) throws -> ReceiverPairingCredential {
        let device = try verifyRequest(pending, keys: keys)
        let expected = try identity(pending, device: device)
        guard let request = pending.sealedRequest, let bootstrap = pending.mailboxBootstrap else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        var fields = try authenticatedReceiverMessage(encoded, kind: "completion", fields: completionFields, pending: pending)
        let ciphertext = try bytes(string(fields, "ciphertext"))
        let nonce = try bytes(string(fields, "nonce"), count: 12)
        fields.removeValue(forKey: "ciphertext")
        guard ciphertext.count >= 16 else { throw ReceiverPairingRedeemError.invalidResponse }
        // Fetch local material outside the peer-crypto error boundary.
        let privateKey = try keys.agreementPrivateKey()
        let shared = try exchange(privateKey, peer: bytes(bootstrap.receiverAgreementPublicKey, count: 32))
        let salt = try invitationBytes(bootstrap) + hash(request)
        let nonceKey = derive(shared, salt: salt, purpose: "completion/nonce")
        guard nonce == nonceKey.withUnsafeBytes({ Data($0.prefix(12)) }) else { throw ReceiverPairingRedeemError.invalidResponse }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
            plaintext = try AES.GCM.open(box, using: derive(shared, salt: salt, purpose: "completion/key"),
                authenticating: prefixed("completion/aad\0", fields: fields))
        } catch { throw ReceiverPairingRedeemError.invalidResponse }
        let payload = try object(plaintext, keys: [
            "schema_id", "schema_version", "label", "receiver_url", "mailbox_protocol_version", "mailbox_receiver_id",
            "mailbox_device_id", "mailbox_receiver_binding_id", "mailbox_connection_generation",
            "mailbox_receiver_signing_public_key", "mailbox_receiver_agreement_public_key",
            "mailbox_receiver_signing_key_id", "mailbox_receiver_agreement_key_id",
        ])
        guard payload["schema_id"] == .string(ReceiverPairingCredential.supportedSchemaID),
              payload["schema_version"] == .string(ReceiverPairingCredential.supportedSchemaVersion),
              payload["receiver_url"] == .null, payload["mailbox_protocol_version"] == .integer(1),
              payload["mailbox_connection_generation"] == .integer(1),
              payload["mailbox_receiver_id"] == .string(expected.receiverID),
              payload["mailbox_device_id"] == .string(expected.deviceID),
              payload["mailbox_receiver_binding_id"] == .string(expected.opaqueBinding),
              payload["mailbox_receiver_signing_public_key"] == .string(expected.receiverSigningPublicKey),
              payload["mailbox_receiver_agreement_public_key"] == .string(expected.receiverAgreementPublicKey),
              payload["mailbox_receiver_signing_key_id"] == .string(expected.receiverSigningKeyID),
              payload["mailbox_receiver_agreement_key_id"] == .string(expected.receiverAgreementKeyID) else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        return ReceiverPairingCredential(label: try string(payload, "label"), receiverURLString: "",
            bearerToken: "", tokenPrefix: "", mailboxIdentity: expected)
    }

    static func cancellation(_ pending: ReceiverPendingPairing, keys: MailboxKeyStore, existing: Data?) throws -> Data {
        let device = try verifyRequest(pending, keys: keys)
        guard let request = pending.sealedRequest, let bootstrap = pending.mailboxBootstrap else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        var fields: [String: HBJCS1Value] = ["v": .integer(1), "kind": .string("cancel"),
            "invitation_id": .string(bootstrap.invitationID), "request_sha256": .string(hash(request).hexV1),
            "sender_signing_public_key": .string(device.signingPublicKey.base64URLEncodedString())]
        if let existing {
            var published = try object(existing, keys: cancellationFields)
            let signature = try bytes(string(published, "signature"), count: 64)
            published.removeValue(forKey: "signature")
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: device.signingPublicKey)
            guard published == fields,
                  try publicKey.isValidSignature(signature, for: prefixed("cancel/signature\0", fields: published)) else {
                throw ReceiverPairingRedeemError.invalidResponse
            }
            // CryptoKit signatures need not be byte-identical across invocations.
            // The immutable publication, not a fresh signature, owns retry bytes.
            return existing
        }
        fields["signature"] = .string(try keys.sign(prefixed("cancel/signature\0", fields: fields)).base64URLEncodedString())
        return try bounded(canonical(fields))
    }

    static func verifyCancellationReceipt(_ encoded: Data, pending: ReceiverPendingPairing) throws {
        _ = try authenticatedReceiverMessage(encoded, kind: "cancelled", fields: cancellationFields, pending: pending)
    }

    private static func authenticatedReceiverMessage(
        _ encoded: Data, kind: String, fields required: Set<String>, pending: ReceiverPendingPairing
    ) throws -> [String: HBJCS1Value] {
        guard let request = pending.sealedRequest, let bootstrap = pending.mailboxBootstrap else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        var fields = try object(encoded, keys: required)
        guard fields["v"] == .integer(1), fields["kind"] == .string(kind),
              fields["invitation_id"] == .string(bootstrap.invitationID),
              fields["request_sha256"] == .string(hash(request).hexV1),
              fields["sender_signing_public_key"] == .string(bootstrap.receiverSigningPublicKey) else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        let signature = try bytes(string(fields, "signature"), count: 64)
        fields.removeValue(forKey: "signature")
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: bytes(bootstrap.receiverSigningPublicKey, count: 32))
        guard try publicKey.isValidSignature(signature, for: prefixed(kind + "/signature\0", fields: fields)) else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        return fields
    }

    private static func exchange(_ key: Curve25519.KeyAgreement.PrivateKey, peer: Data) throws -> SharedSecret {
        do { return try key.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)) }
        catch { throw ReceiverPairingRedeemError.invalidResponse }
    }
    private static func derive(_ shared: SharedSecret, salt: Data, purpose: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data((domain + purpose).utf8), outputByteCount: 32)
    }
    private static func invitationBytes(_ bootstrap: MailboxBootstrapDescriptor) throws -> Data {
        guard let bytes = Data(hexV1: bootstrap.invitationID), bytes.count == 16,
              bytes.hexV1 == bootstrap.invitationID else { throw ReceiverPairingRedeemError.invalidResponse }
        return bytes
    }
    private static func hash(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    private static func canonical(_ fields: [String: HBJCS1Value]) throws -> Data {
        try DeliveryProtocolV1.encodeMetadata(.object(fields))
    }
    private static func prefixed(_ purpose: String, fields: [String: HBJCS1Value]) throws -> Data {
        try Data((domain + purpose).utf8) + canonical(fields)
    }
    private static func bounded(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= maximumBytes else { throw ReceiverPairingRedeemError.invalidResponse }
        return data
    }
    private static func object(_ encoded: Data, keys: Set<String>) throws -> [String: HBJCS1Value] {
        guard case .object(let fields) = try DeliveryProtocolV1.decodeMetadata(bounded(encoded)), Set(fields.keys) == keys else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        return fields
    }
    private static func string(_ fields: [String: HBJCS1Value], _ name: String) throws -> String {
        guard case .string(let value) = fields[name] else { throw ReceiverPairingRedeemError.invalidResponse }
        return value
    }
    private static func bytes(_ text: String, count: Int? = nil) throws -> Data {
        guard !text.isEmpty, text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw ReceiverPairingRedeemError.invalidResponse }
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), bytes.base64URLEncodedString() == text else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        if let count, bytes.count != count { throw ReceiverPairingRedeemError.invalidResponse }
        return bytes
    }
}
