import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

#if !HEALTH_BRIDGE_MAILBOX_QA
public protocol ReceiverTokenStoring {
    func loadToken() throws -> String
    func saveToken(_ token: String) throws
}

public enum KeychainReceiverTokenStoreError: Error, Equatable, LocalizedError {
    case unavailable
    case invalidData
    case unexpectedStatus(Int32)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Keychain is not available on this platform."
        case .invalidData:
            "Keychain item data is missing or invalid."
        case .unexpectedStatus(let status):
            "Keychain operation failed with status \(status)."
        }
    }
}

public final class KeychainReceiverTokenStore: ReceiverTokenStoring {
    private let service: String
    private let account: String

    public init(service: String = HealthBridgeAppIdentity.keychainServiceName, account: String = "bearer-token") {
        self.service = service
        self.account = account
    }

    static func decodeTokenData(_ data: Data?) throws -> String {
        guard let data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            throw KeychainReceiverTokenStoreError.invalidData
        }
        return token
    }

    public func loadToken() throws -> String {
        #if canImport(Security)
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess else {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(status)
        }
        return try Self.decodeTokenData(item as? Data)
        #else
        throw KeychainReceiverTokenStoreError.unavailable
        #endif
    }

    public func saveToken(_ token: String) throws {
        #if canImport(Security)
        let data = Data(token.utf8)
        var query = baseQuery()
        if token.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw KeychainReceiverTokenStoreError.unexpectedStatus(status)
            }
            return
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(updateStatus)
        }

        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainReceiverTokenStoreError.unexpectedStatus(addStatus)
        }
        #else
        throw KeychainReceiverTokenStoreError.unavailable
        #endif
    }

    #if canImport(Security)
    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
    #endif
}

public struct ReceiverPendingPairing: Codable, Equatable, Sendable {
    // Binding verified before HTTP redemption. The empty string records
    // an unpaired enrollment. Older pending tuples have no such evidence.
    public fileprivate(set) var redemptionBinding: String?
    fileprivate(set) var redeemedMailboxIdentity: MailboxConnectionIdentityV1?
    public let label: String
    public let receiverURLString: String
    public let redeemURLString: String
    public let invitationSecret: String?
    public let invitationCode: String?
    public let installationID: String
    public let deviceCredential: String
    public let platform: String
    public let transport: ReceiverPairingTransport
    public let mailboxBootstrap: MailboxBootstrapDescriptor?
    public let expiresAt: String?
    public let sealedRequest: Data?
    public let nativeExpectedGeneration: String?
    public let publicationMayHaveOccurred: Bool
    public let nativeCancellationConfirmed: Bool

    public init(
        label: String,
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        installationID: String,
        deviceCredential: String,
        platform: String,
        transport: ReceiverPairingTransport = .direct,
        mailboxBootstrap: MailboxBootstrapDescriptor? = nil,
        expiresAt: String? = nil,
        sealedRequest: Data? = nil,
        nativeExpectedGeneration: String? = nil,
        publicationMayHaveOccurred: Bool = false,
        nativeCancellationConfirmed: Bool = false
    ) {
        self.label = label
        self.receiverURLString = receiverURLString
        self.redeemURLString = redeemURLString
        self.invitationSecret = invitationSecret
        self.invitationCode = invitationCode
        self.installationID = installationID
        self.deviceCredential = deviceCredential
        self.platform = platform
        self.transport = transport
        self.mailboxBootstrap = mailboxBootstrap
        self.expiresAt = expiresAt
        self.sealedRequest = sealedRequest
        self.nativeExpectedGeneration = nativeExpectedGeneration
        self.publicationMayHaveOccurred = publicationMayHaveOccurred
        self.nativeCancellationConfirmed = nativeCancellationConfirmed
    }

    private enum CodingKeys: String, CodingKey {
        case label
        case receiverURLString
        case redeemURLString
        case invitationSecret
        case invitationCode
        case installationID
        case deviceCredential
        case platform
        case transport
        case mailboxProtocolVersion
        case mailboxBootstrap, expiresAt, sealedRequest, nativeExpectedGeneration
        case publicationMayHaveOccurred, nativeCancellationConfirmed
        case redemptionBinding, redeemedMailboxIdentity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        receiverURLString = try container.decode(String.self, forKey: .receiverURLString)
        redeemURLString = try container.decode(String.self, forKey: .redeemURLString)
        invitationSecret = try container.decodeIfPresent(String.self, forKey: .invitationSecret)
        invitationCode = try container.decodeIfPresent(String.self, forKey: .invitationCode)
        installationID = try container.decode(String.self, forKey: .installationID)
        deviceCredential = try container.decode(String.self, forKey: .deviceCredential)
        platform = try container.decode(String.self, forKey: .platform)
        let decodedTransport = try container.decodeIfPresent(
            ReceiverPairingTransport.self,
            forKey: .transport
        )
        let legacyMailboxProtocolVersion = try container.decodeIfPresent(
            Int.self,
            forKey: .mailboxProtocolVersion
        )
        mailboxBootstrap = try container.decodeIfPresent(MailboxBootstrapDescriptor.self, forKey: .mailboxBootstrap)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt)
        sealedRequest = try container.decodeIfPresent(Data.self, forKey: .sealedRequest)
        nativeExpectedGeneration = try container.decodeIfPresent(String.self, forKey: .nativeExpectedGeneration)
        publicationMayHaveOccurred = try container.decodeIfPresent(Bool.self, forKey: .publicationMayHaveOccurred) ?? false
        nativeCancellationConfirmed = try container.decodeIfPresent(Bool.self, forKey: .nativeCancellationConfirmed) ?? false
        redemptionBinding = try container.decodeIfPresent(String.self, forKey: .redemptionBinding)
        redeemedMailboxIdentity = try container.decodeIfPresent(MailboxConnectionIdentityV1.self, forKey: .redeemedMailboxIdentity)
        switch (decodedTransport, legacyMailboxProtocolVersion) {
        case (.some(.direct), nil), (nil, nil):
            transport = .direct
        case (.some(.mailbox), nil), (.some(.mailbox), 1):
            transport = .mailbox
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .transport,
                in: container,
                debugDescription: "Pending pairing transport is inconsistent."
            )
        }
        try validateNativeState()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(receiverURLString, forKey: .receiverURLString)
        try container.encode(redeemURLString, forKey: .redeemURLString)
        try container.encodeIfPresent(invitationSecret, forKey: .invitationSecret)
        try container.encodeIfPresent(invitationCode, forKey: .invitationCode)
        try container.encode(installationID, forKey: .installationID)
        try container.encode(deviceCredential, forKey: .deviceCredential)
        try container.encode(platform, forKey: .platform)
        try container.encode(transport, forKey: .transport)
        try container.encodeIfPresent(redemptionBinding, forKey: .redemptionBinding)
        try container.encodeIfPresent(redeemedMailboxIdentity, forKey: .redeemedMailboxIdentity)
        if mailboxBootstrap != nil {
            try container.encodeIfPresent(mailboxBootstrap, forKey: .mailboxBootstrap)
            try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
            try container.encodeIfPresent(sealedRequest, forKey: .sealedRequest)
            try container.encodeIfPresent(nativeExpectedGeneration, forKey: .nativeExpectedGeneration)
            try container.encode(publicationMayHaveOccurred, forKey: .publicationMayHaveOccurred)
            try container.encode(nativeCancellationConfirmed, forKey: .nativeCancellationConfirmed)
        }
        if transport == .mailbox {
            try container.encode(1, forKey: .mailboxProtocolVersion)
        }
    }

    func matches(
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        transport: ReceiverPairingTransport = .direct,
        mailboxBootstrap: MailboxBootstrapDescriptor? = nil,
        expiresAt: String? = nil
    ) -> Bool {
        self.receiverURLString == receiverURLString
            && self.redeemURLString == redeemURLString
            && self.invitationSecret == invitationSecret
            && self.invitationCode == invitationCode
            && self.transport == transport
            && self.mailboxBootstrap == mailboxBootstrap
            && self.expiresAt == expiresAt
            && platform == "ios"
    }

    func validateNativeState() throws {
        if redeemedMailboxIdentity != nil {
            guard transport == .mailbox, mailboxBootstrap == nil, redemptionBinding != nil else {
                throw ReceiverPairingRedeemError.invalidResponse
            }
        }
        guard mailboxBootstrap != nil else {
            guard expiresAt == nil, sealedRequest == nil, nativeExpectedGeneration == nil,
                  !publicationMayHaveOccurred, !nativeCancellationConfirmed else {
                throw ReceiverPairingRedeemError.invalidResponse
            }
            return
        }
        guard transport == .mailbox, receiverURLString.isEmpty, redeemURLString.isEmpty,
              invitationCode == nil, let secret = invitationSecret, !secret.isEmpty,
              platform == "ios", secret.utf8.count <= 65_536,
              let installation = UUID(uuidString: installationID), installation.uuidString.lowercased() == installationID,
              (installation.uuid.6 >> 4) == 4, (installation.uuid.8 & 0xc0) == 0x80,
              deviceCredential.hasPrefix("hb_"), deviceCredential.utf8.count >= 46, deviceCredential.utf8.count <= 256,
              deviceCredential.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              let expiresAt, ISO8601DateFormatter().date(from: expiresAt) != nil,
              (sealedRequest == nil) == (nativeExpectedGeneration == nil),
              !publicationMayHaveOccurred || sealedRequest != nil else {
            throw ReceiverPairingRedeemError.invalidResponse
        }
        if let sealedRequest {
            guard let generation = nativeExpectedGeneration, generation.hasPrefix("g"),
                  let number = UInt64(generation.dropFirst()), "g\(number)" == generation, number <= UInt64(Int.max),
                  !sealedRequest.isEmpty, sealedRequest.count <= 65_536 else {
                throw ReceiverPairingRedeemError.invalidResponse
            }
        }
    }

    func nativeState(
        request: Data?, generation: String?, published: Bool, cancelled: Bool
    ) -> ReceiverPendingPairing {
        ReceiverPendingPairing(label: label, receiverURLString: receiverURLString,
            redeemURLString: redeemURLString, invitationSecret: invitationSecret,
            invitationCode: invitationCode, installationID: installationID,
            deviceCredential: deviceCredential, platform: platform, transport: transport,
            mailboxBootstrap: mailboxBootstrap, expiresAt: expiresAt, sealedRequest: request,
            nativeExpectedGeneration: generation, publicationMayHaveOccurred: published,
            nativeCancellationConfirmed: cancelled)
    }
}

public enum ReceiverPairingStateError: LocalizedError, Equatable {
    case enrollmentRequired
    case orderedSource
    case outboxUnavailable
    case pendingPairingConflict
    case legacyCancellationRequiresRetry
    case nativeCancellationRequiresReceipt

    public var errorDescription: String? {
        switch self {
        case .enrollmentRequired:
            "Health sync is paused. Use a fresh pairing invitation or setup code to verify this installation."
        case .orderedSource:
            "The receiver cannot verify continuity for ordered samples. Keep the current connection to preserve corrections."
        case .outboxUnavailable:
            "Wait for private sync storage to become available before pairing."
        case .pendingPairingConflict:
            "A different pairing is already pending. Resume or cancel it before starting another pairing."
        case .legacyCancellationRequiresRetry:
            "A cancellation from an older app version has unknown connection scope. Confirm Cancel Pending Pairing again to clear it safely."
        case .nativeCancellationRequiresReceipt:
            "Mailbox cancellation is pending receiver confirmation. Resume it before clearing pending pairing."
        }
    }
}

public final class ReceiverPairingStateStore {
    private static let legacyCancellationToken = "cancel-requested"
    private static let cancellationGenerationPrefix = "generation:"
    private let pendingStore: ReceiverTokenStoring
    private let installationIDStore: ReceiverTokenStoring
    private let enrollmentStore: ReceiverTokenStoring?
    private var freshInstallationID: String?
    private let canCreateInstallation: () throws -> Bool
    private let cancellationStore: ReceiverTokenStoring
    private let installationIDGenerator: () -> String
    private let deviceCredentialGenerator: () -> String

    public init(
        pendingStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pending-pairing"),
        installationIDStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pairing-installation-id"),
        cancellationStore: ReceiverTokenStoring = KeychainReceiverTokenStore(account: "pairing-cancellation"),
        enrollmentStore: ReceiverTokenStoring? = nil,
        canCreateInstallation: @escaping () throws -> Bool = { true },
        installationIDGenerator: @escaping () -> String = { UUID().uuidString.lowercased() },
        deviceCredentialGenerator: @escaping () -> String = {
            var generator = SystemRandomNumberGenerator()
            let suffix = (0..<32).map { _ in
                String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
            }.joined()
            return "hb_\(suffix)"
        }
    ) {
        self.pendingStore = pendingStore
        self.installationIDStore = installationIDStore
        self.enrollmentStore = enrollmentStore
        self.canCreateInstallation = canCreateInstallation
        self.cancellationStore = cancellationStore
        self.installationIDGenerator = installationIDGenerator
        self.deviceCredentialGenerator = deviceCredentialGenerator
    }

    public func stage(invitation: ReceiverPairingInvitation) throws -> ReceiverPendingPairing {
        return try stage(
            label: invitation.label,
            receiverURLString: invitation.receiverURLString,
            redeemURLString: invitation.redeemURLString,
            invitationSecret: invitation.invitationSecret,
            invitationCode: nil,
            transport: invitation.transport,
            mailboxBootstrap: invitation.mailboxBootstrap,
            expiresAt: invitation.mailboxBootstrap == nil ? nil : invitation.expiresAt
        )
    }

    public func stage(manualPairing: ReceiverManualPairing) throws -> ReceiverPendingPairing {
        try stage(
            label: "iOS companion",
            receiverURLString: manualPairing.receiverURL.absoluteString,
            redeemURLString: manualPairing.redeemURL.absoluteString,
            invitationSecret: nil,
            invitationCode: manualPairing.invitationCode,
            transport: .direct
        )
    }

    public func loadPending() throws -> ReceiverPendingPairing? {
        let encoded = try pendingStore.loadToken()
        guard !encoded.isEmpty else { return nil }
        return try JSONDecoder().decode(ReceiverPendingPairing.self, from: Data(encoded.utf8))
    }

    public func clearPending() throws {
        if let pending = try loadPending(), pending.mailboxBootstrap != nil,
           pending.publicationMayHaveOccurred, !pending.nativeCancellationConfirmed {
            throw ReceiverPairingStateError.nativeCancellationRequiresReceipt
        }
        try pendingStore.saveToken("")
    }

    func clearCommittedNativePending(_ pending: ReceiverPendingPairing) throws {
        guard pending.mailboxBootstrap != nil, pending.publicationMayHaveOccurred,
              try loadPending() == pending, try !hasPendingCancellation() else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        try pendingStore.saveToken("")
    }

    public func resetPrivatePairingState() throws {
        try pendingStore.saveToken("")
        try finishPendingCancellation()
    }

    public func existingInstallationID() throws -> String {
        let installationID = try installationIDStore.loadToken()
        guard !installationID.isEmpty else { throw KeychainReceiverTokenStoreError.invalidData }
        return installationID
    }

    // Only a new installation receives a one-use enrollment marker. A
    // surviving Keychain identity alone cannot authorize a new namespace.
    public func prepareObservationOrder(in outbox: FileOutbox, binding: String?) throws {
        guard let binding else { return try outbox.prepareObservationOrder(for: nil) }
        let id = try existingInstallationID()
        let owner = try FileOutbox.ObservationOwner(installationID: id, receiverBindingID: binding)
        let fresh = try (enrollmentStore?.loadToken() ?? freshInstallationID) == id
        try outbox.prepareObservationOrder(for: owner, freshInstallation: fresh)
        // Do not admit a reservation until the proof has been consumed.
        if fresh {
            try enrollmentStore?.saveToken("")
            freshInstallationID = nil
        }
    }

    public func loadOrCreateInstallationID() throws -> String {
        let stored = try installationIDStore.loadToken()
        if !stored.isEmpty { return stored }
        return try createInstallation(replacing: stored)
    }

    private func createInstallation(replacing previous: String) throws -> String {
        guard try canCreateInstallation() else { throw KeychainReceiverTokenStoreError.invalidData }
        let installationID = installationIDGenerator()
        guard !installationID.isEmpty, installationID.lowercased() != previous.lowercased() else {
            throw KeychainReceiverTokenStoreError.invalidData
        }
        try enrollmentStore?.saveToken(installationID)
        try installationIDStore.saveToken(installationID)
        if enrollmentStore == nil { freshInstallationID = installationID }
        return installationID
    }

    // Older builds allocated a bare ID on launch, before any pairing. It
    // might also be a disconnected installation. Start a genuinely new
    // principal only while unpaired and before creating a redemption tuple.
    public func prepareUnpairedEnrollment(settings: ReceiverSettingsStore) throws {
        guard try settings.receiverSettingsAreCleared(), settings.terminalCancellationExpectedGeneration == nil,
              try !hasPendingCancellation(), try loadPending() == nil else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        let stored = try installationIDStore.loadToken()
        let fresh = try enrollmentStore?.loadToken() ?? freshInstallationID
        if stored.isEmpty || fresh != stored { _ = try createInstallation(replacing: stored) }
    }

    func markRedemptionReady(_ pending: ReceiverPendingPairing, binding: String) throws -> ReceiverPendingPairing {
        guard try loadPending() == pending, try !hasPendingCancellation(),
              pending.redemptionBinding == nil || pending.redemptionBinding == binding else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if binding.isEmpty {
            // An older, already staged invitation may have reached a receiver.
            // Never substitute a new installation or bless that old ID as fresh.
            guard try (enrollmentStore?.loadToken() ?? freshInstallationID) == pending.installationID else {
                throw ReceiverPairingStateError.orderedSource
            }
        }
        if pending.redemptionBinding != nil { return pending }
        var verified = pending
        verified.redemptionBinding = binding
        try persistPending(verified)
        return verified
    }

    func recordMailboxRedemption(_ identity: MailboxConnectionIdentityV1, for pending: ReceiverPendingPairing) throws {
        guard try loadPending() == pending, try !hasPendingCancellation() else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if let previous = pending.redeemedMailboxIdentity {
            guard previous == identity else { throw ReceiverPairingStateError.pendingPairingConflict }
            return
        }
        var redeemed = pending
        redeemed.redeemedMailboxIdentity = identity
        try persistPending(redeemed)
    }

    public func hasPendingCancellation() throws -> Bool {
        try !cancellationStore.loadToken().isEmpty
    }

    public func pendingCancellationExpectedGeneration() throws -> String? {
        let marker = try cancellationStore.loadToken()
        guard marker.hasPrefix(Self.cancellationGenerationPrefix) else { return nil }
        let generation = String(marker.dropFirst(Self.cancellationGenerationPrefix.count))
        return generation.isEmpty ? nil : generation
    }

    public func beginPendingCancellation(expectedGeneration: String) throws {
        try cancellationStore.saveToken(
            Self.cancellationGenerationPrefix + expectedGeneration
        )
    }

    @available(*, deprecated, message: "Use beginPendingCancellation(expectedGeneration:) so the marker cannot clear a later connection.")
    public func beginPendingCancellation() throws {
        try cancellationStore.saveToken(Self.legacyCancellationToken)
    }

    public func finishPendingCancellation() throws {
        try cancellationStore.saveToken("")
    }

    private func stage(
        label: String,
        receiverURLString: String,
        redeemURLString: String,
        invitationSecret: String?,
        invitationCode: String?,
        transport: ReceiverPairingTransport,
        mailboxBootstrap: MailboxBootstrapDescriptor? = nil,
        expiresAt: String? = nil
    ) throws -> ReceiverPendingPairing {
        guard try !hasPendingCancellation() else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if let existing = try loadPending() {
            guard existing.matches(
                receiverURLString: receiverURLString,
                redeemURLString: redeemURLString,
                invitationSecret: invitationSecret,
                invitationCode: invitationCode,
                transport: transport,
                mailboxBootstrap: mailboxBootstrap,
                expiresAt: expiresAt
            ) else {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            return existing
        }
        if let mailboxBootstrap {
            guard transport == .mailbox, receiverURLString.isEmpty, redeemURLString.isEmpty,
                  let secret = invitationSecret, !secret.isEmpty, secret.utf8.count <= 65_536, invitationCode == nil,
                  let expiresAt, let expiry = ISO8601DateFormatter().date(from: expiresAt), expiry > Date(),
                  let publicKey = Data(strictBase64URL: mailboxBootstrap.receiverAgreementPublicKey, count: 32) else {
                throw ReceiverPairingRedeemError.invitationInvalid
            }
            // Reject low-order peer keys without touching the local key store.
            do {
                _ = try Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(
                    with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey))
            } catch { throw ReceiverPairingRedeemError.invalidResponse }
        }
        let installationID = try loadOrCreateInstallationID()
        let pending = ReceiverPendingPairing(
            label: label,
            receiverURLString: receiverURLString,
            redeemURLString: redeemURLString,
            invitationSecret: invitationSecret,
            invitationCode: invitationCode,
            installationID: installationID,
            deviceCredential: deviceCredentialGenerator(),
            platform: "ios",
            transport: transport,
            mailboxBootstrap: mailboxBootstrap,
            expiresAt: expiresAt
        )
        try persistPending(pending)
        return pending
    }

    func saveNativeRequest(_ bytes: Data, for pending: ReceiverPendingPairing, generation: String) throws -> ReceiverPendingPairing {
        guard pending.mailboxBootstrap != nil, pending.sealedRequest == nil,
              try loadPending() == pending, try !hasPendingCancellation() else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        let updated = pending.nativeState(request: bytes, generation: generation, published: false, cancelled: false)
        try persistPending(updated)
        return updated
    }

    func markNativePublication(_ pending: ReceiverPendingPairing) throws -> ReceiverPendingPairing {
        guard pending.mailboxBootstrap != nil, pending.sealedRequest != nil,
              try loadPending() == pending, try !hasPendingCancellation(), !pending.nativeCancellationConfirmed else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        if pending.publicationMayHaveOccurred { return pending }
        let updated = pending.nativeState(request: pending.sealedRequest, generation: pending.nativeExpectedGeneration,
            published: true, cancelled: false)
        try persistPending(updated)
        return updated
    }

    func confirmNativeCancellation(_ pending: ReceiverPendingPairing) throws -> ReceiverPendingPairing {
        guard pending.mailboxBootstrap != nil, try loadPending() == pending else {
            throw ReceiverPairingStateError.pendingPairingConflict
        }
        let updated = pending.nativeState(request: pending.sealedRequest, generation: pending.nativeExpectedGeneration,
            published: pending.publicationMayHaveOccurred, cancelled: true)
        try persistPending(updated)
        return updated
    }

    private func persistPending(_ pending: ReceiverPendingPairing) throws {
        try pending.validateNativeState()
        let encoded = try JSONEncoder().encode(pending)
        guard let string = String(data: encoded, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try pendingStore.saveToken(string)
    }
}

public enum ReceiverSettingsGenerationError: Error, Equatable, Sendable {
    case staleGeneration
}

public enum ReceiverSettingsRecordError: Error, Equatable, Sendable {
    case invalidRecord
    case legacyRecordRequiresRepair
    case persistenceFailed
    case destructiveResetNotRequired
    case transportSwitchRequiresCommittedEmptyOutbox
}

public enum ReceiverConnectionRecordRecoveryPolicy {
    public static func requiresDestructiveRecovery(_ error: Error) -> Bool {
        if let recordError = error as? ReceiverSettingsRecordError {
            return recordError == .invalidRecord || recordError == .legacyRecordRequiresRepair
        }
        return (error as? KeychainReceiverTokenStoreError) == .invalidData
    }
}

public enum ReceiverOutboxAdmissionPolicy {
    public static func isReady(
        pendingReceiverIdentities: [String?],
        currentBindingID: String?,
        hasBearerToken: Bool,
        committedMailboxBindingID: String? = nil
    ) -> Bool {
        if let currentBindingID,
           hasBearerToken || (!currentBindingID.isEmpty && committedMailboxBindingID == currentBindingID) {
            return pendingReceiverIdentities.allSatisfy { $0 == currentBindingID }
        }
        guard currentBindingID == nil, !hasBearerToken, committedMailboxBindingID == nil else {
            return false
        }
        return pendingReceiverIdentities.isEmpty
    }
}

public enum ReceiverConnectionTransitionPolicy {
    public static func pairingCommitBarrierFailure(
        outboxIdentityAdmissionReady: Bool,
        pendingItemCount: Int,
        clearIntentIsActive: Bool
    ) -> ReceiverPairingCommitBarrierError? {
        if !outboxIdentityAdmissionReady { return .outboxIdentityAdmissionNotReady }
        if pendingItemCount != 0 { return .outboxNotEmpty }
        if clearIntentIsActive { return .outboxClearIntentActive }
        return nil
    }

    public static func canBegin(
        outboxIdentityAdmissionReady: Bool,
        pendingItemCount: Int,
        clearIntentIsActive: Bool
    ) -> Bool {
        pairingCommitBarrierFailure(
            outboxIdentityAdmissionReady: outboxIdentityAdmissionReady,
            pendingItemCount: pendingItemCount,
            clearIntentIsActive: clearIntentIsActive
        ) == nil
    }
}

public struct ReceiverLocalConnectionScopeV1: Codable, Equatable, Sendable {
    public let generation: UInt64
    public let bindingID: String

    public init(generation: UInt64, bindingID: String) {
        self.generation = generation
        self.bindingID = bindingID
    }
}

public enum MailboxConnectionIdentityUnavailableReason: String, Codable, Equatable, Sendable {
    case notProvisionedByLegacyHTTPPairing
}

public struct MailboxConnectionIdentityV1: Codable, Equatable, Sendable {
    public let receiverID: String
    public let deviceID: String
    public let devicePrincipal: String
    public let deviceSigningKeyID: String
    public let deviceAgreementKeyID: String
    public let receiverSigningKeyID: String
    public let receiverAgreementKeyID: String
    public let receiverSigningPublicKey: String
    public let receiverAgreementPublicKey: String
    public let opaqueBinding: String
    public let connectionGeneration: UInt64

    public init(
        receiverID: String,
        deviceID: String,
        devicePrincipal: String,
        deviceSigningKeyID: String,
        deviceAgreementKeyID: String,
        receiverSigningKeyID: String,
        receiverAgreementKeyID: String,
        receiverSigningPublicKey: String,
        receiverAgreementPublicKey: String,
        opaqueBinding: String,
        connectionGeneration: UInt64
    ) {
        self.receiverID = receiverID
        self.deviceID = deviceID
        self.devicePrincipal = devicePrincipal
        self.deviceSigningKeyID = deviceSigningKeyID
        self.deviceAgreementKeyID = deviceAgreementKeyID
        self.receiverSigningKeyID = receiverSigningKeyID
        self.receiverAgreementKeyID = receiverAgreementKeyID
        self.receiverSigningPublicKey = receiverSigningPublicKey
        self.receiverAgreementPublicKey = receiverAgreementPublicKey
        self.opaqueBinding = opaqueBinding
        self.connectionGeneration = connectionGeneration
    }
}

public enum MailboxConnectionIdentityAvailability: Codable, Equatable, Sendable {
    case unavailable(MailboxConnectionIdentityUnavailableReason)
    case available(MailboxConnectionIdentityV1)

    private enum CodingKeys: String, CodingKey {
        case availability
        case reason
        case identity
    }

    private enum Availability: String, Codable {
        case unavailable
        case available
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Availability.self, forKey: .availability) {
        case .unavailable:
            guard !container.contains(.identity) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .identity,
                    in: container,
                    debugDescription: "Unavailable mailbox identity cannot contain identity data."
                )
            }
            self = .unavailable(
                try container.decode(
                    MailboxConnectionIdentityUnavailableReason.self,
                    forKey: .reason
                )
            )
        case .available:
            guard !container.contains(.reason) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .reason,
                    in: container,
                    debugDescription: "Available mailbox identity cannot contain an unavailable reason."
                )
            }
            self = .available(
                try container.decode(MailboxConnectionIdentityV1.self, forKey: .identity)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unavailable(let reason):
            try container.encode(Availability.unavailable, forKey: .availability)
            try container.encode(reason, forKey: .reason)
        case .available(let identity):
            try container.encode(Availability.available, forKey: .availability)
            try container.encode(identity, forKey: .identity)
        }
    }
}

public enum ReceiverTransportKind: String, Codable, Equatable, Hashable, Sendable {
    case directHTTP
    case mailbox
}

public enum ReceiverTransportActivation: String, Codable, Equatable, Sendable {
    case active
    case inactive
}

public struct DirectHTTPConnectionConfigurationV1: Codable, Equatable, Sendable {
    public let receiverURLString: String
    public let bearerToken: String

    public init(receiverURLString: String, bearerToken: String) {
        self.receiverURLString = receiverURLString
        self.bearerToken = bearerToken
    }
}

public struct MailboxConnectionConfigurationV1: Codable, Equatable, Sendable {
    public let protocolVersion: Int

    public init(protocolVersion: Int = 1) {
        self.protocolVersion = protocolVersion
    }
}

public enum ReceiverTransportConfigurationV1: Codable, Equatable, Sendable {
    case directHTTP(
        activation: ReceiverTransportActivation,
        configuration: DirectHTTPConnectionConfigurationV1
    )
    case mailbox(
        activation: ReceiverTransportActivation,
        configuration: MailboxConnectionConfigurationV1
    )

    public var transport: ReceiverTransportKind {
        switch self {
        case .directHTTP: .directHTTP
        case .mailbox: .mailbox
        }
    }

    public var activation: ReceiverTransportActivation {
        switch self {
        case .directHTTP(let activation, _), .mailbox(let activation, _): activation
        }
    }
}

public enum ReceiverConnectionActivationV2: Codable, Equatable, Sendable {
    case unpaired
    case paired(activeTransport: ReceiverTransportKind)

    private enum CodingKeys: String, CodingKey {
        case state
        case activeTransport
    }

    private enum State: String, Codable {
        case unpaired
        case paired
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .unpaired:
            guard !container.contains(.activeTransport) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .activeTransport,
                    in: container,
                    debugDescription: "Unpaired state cannot name an active transport."
                )
            }
            self = .unpaired
        case .paired:
            self = .paired(
                activeTransport: try container.decode(
                    ReceiverTransportKind.self,
                    forKey: .activeTransport
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unpaired:
            try container.encode(State.unpaired, forKey: .state)
        case .paired(let activeTransport):
            try container.encode(State.paired, forKey: .state)
            try container.encode(activeTransport, forKey: .activeTransport)
        }
    }
}

public struct ReceiverConnectionRecordV2: Codable, Equatable, Sendable {
    public let version: Int
    public let localScope: ReceiverLocalConnectionScopeV1
    public let mailboxIdentity: MailboxConnectionIdentityAvailability
    public let activation: ReceiverConnectionActivationV2
    public let transportConfigurations: [ReceiverTransportConfigurationV1]

    public init(
        localScope: ReceiverLocalConnectionScopeV1,
        mailboxIdentity: MailboxConnectionIdentityAvailability,
        activation: ReceiverConnectionActivationV2,
        transportConfigurations: [ReceiverTransportConfigurationV1]
    ) {
        version = 2
        self.localScope = localScope
        self.mailboxIdentity = mailboxIdentity
        self.activation = activation
        self.transportConfigurations = transportConfigurations
    }
}
#endif
