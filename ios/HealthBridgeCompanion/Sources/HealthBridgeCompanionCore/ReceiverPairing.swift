import Foundation

public enum ReceiverPairingBundleError: Error, Equatable, LocalizedError {
    case invalidJSON
    case unsupportedSchema
    case invalidReceiverURL
    case emptyBearerToken
    case emptyInvitationSecret
    case invalidInvitationCode
    case crossOriginRedeemURL
    case unsupportedTransport
    case invalidDeepLink
    case missingPayload

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "Pairing data is invalid."
        case .unsupportedSchema:
            return "Pairing data schema is not supported."
        case .invalidReceiverURL:
            return "Pairing server URL must use http or https and include a host."
        case .emptyBearerToken:
            return "Legacy pairing bearer token is empty."
        case .emptyInvitationSecret:
            return "Pairing invitation is empty."
        case .invalidInvitationCode:
            return "Invitation code must contain fifteen valid letters or numbers."
        case .crossOriginRedeemURL:
            return "Pairing redeem URL must use the same server as the receiver URL."
        case .unsupportedTransport:
            return "Pairing transport selection is not supported."
        case .invalidDeepLink:
            return "Pairing link is not a supported Health Bridge link."
        case .missingPayload:
            return "Pairing link is missing its payload."
        }
    }
}

public enum ReceiverPairingTransport: String, Codable, Equatable, Sendable {
    case direct
    case mailbox
}

public struct ReceiverPairingBundle: Equatable, Sendable {
    public static let supportedSchemaID = "health_bridge.receiver_pairing.v1"
    public static let supportedSchemaVersion = "1.0.0"

    public let schemaID: String
    public let schemaVersion: String
    public let label: String
    public let receiverURLString: String
    public let bearerToken: String
    public let tokenPrefix: String
    public let createdAt: String
    public let warning: String

    public var receiverURL: URL? {
        URL(string: receiverURLString)
    }

    public init(jsonData: Data) throws {
        let payload: LegacyPairingPayload
        do {
            payload = try JSONDecoder().decode(LegacyPairingPayload.self, from: jsonData)
        } catch {
            throw ReceiverPairingBundleError.invalidJSON
        }
        try Self.validate(payload)
        self.schemaID = payload.schemaID
        self.schemaVersion = payload.schemaVersion
        self.label = payload.label
        self.receiverURLString = payload.receiverURL
        self.bearerToken = payload.bearerToken
        self.tokenPrefix = payload.tokenPrefix
        self.createdAt = payload.createdAt
        self.warning = payload.warning
    }

    public init(deepLink: URL) throws {
        try self.init(jsonData: PairingLinkDecoder.payloadData(from: deepLink))
    }

    public static func decode(_ string: String) throws -> ReceiverPairingBundle {
        if let url = PairingLinkDecoder.pairingURL(from: string) {
            return try ReceiverPairingBundle(deepLink: url)
        }
        return try ReceiverPairingBundle(jsonData: Data(string.utf8))
    }

    private static func validate(_ payload: LegacyPairingPayload) throws {
        guard payload.schemaID == supportedSchemaID,
              payload.schemaVersion == supportedSchemaVersion
        else {
            throw ReceiverPairingBundleError.unsupportedSchema
        }
        _ = try validatedHTTPURL(payload.receiverURL)
        guard !payload.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReceiverPairingBundleError.emptyBearerToken
        }
    }
}

public struct MailboxBootstrapDescriptor: Codable, Equatable, Sendable {
    public let version: Int
    public let invitationID: String
    public let receiverSigningPublicKey: String
    public let receiverAgreementPublicKey: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version
        case invitationID = "invitation_id"
        case receiverSigningPublicKey = "receiver_signing_public_key"
        case receiverAgreementPublicKey = "receiver_agreement_public_key"
    }

    private struct FieldKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: FieldKey.self)
        guard Set(fields.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.rawValue)) else {
            throw ReceiverPairingBundleError.invalidJSON
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        invitationID = try values.decode(String.self, forKey: .invitationID)
        receiverSigningPublicKey = try values.decode(String.self, forKey: .receiverSigningPublicKey)
        receiverAgreementPublicKey = try values.decode(String.self, forKey: .receiverAgreementPublicKey)
        guard version == 1,
              invitationID.utf8.count == 32,
              let identifier = Data(hexV1: invitationID),
              identifier.hexV1 == invitationID,
              Data(strictBase64URL: receiverSigningPublicKey, count: 32) != nil,
              Data(strictBase64URL: receiverAgreementPublicKey, count: 32) != nil else {
            throw ReceiverPairingBundleError.invalidJSON
        }
    }
}

public struct ReceiverPairingInvitation: Codable, Equatable, Sendable {
    public static let supportedSchemaID = "health_bridge.receiver_pairing_invitation.v2"
    public static let supportedSchemaVersion = "2.0.0"

    public let schemaID: String
    public let schemaVersion: String
    public let label: String
    public let receiverURLString: String
    public let redeemURLString: String
    public let invitationSecret: String
    public let expiresAt: String
    public let transport: ReceiverPairingTransport
    public let mailboxProtocolVersion: Int?
    public let mailboxBootstrap: MailboxBootstrapDescriptor?
    public let receiverURL: URL?
    public let redeemURL: URL?

    public init(jsonData: Data) throws {
        let payload: InvitationPairingPayload
        do {
            payload = try JSONDecoder().decode(InvitationPairingPayload.self, from: jsonData)
        } catch {
            throw ReceiverPairingBundleError.invalidJSON
        }
        try self.init(payload: payload)
    }

    public init(from decoder: Decoder) throws {
        try self.init(payload: InvitationPairingPayload(from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        try InvitationPairingPayload(
            schemaID: schemaID,
            schemaVersion: schemaVersion,
            label: label,
            receiverURL: mailboxBootstrap == nil ? receiverURLString : nil,
            redeemURL: mailboxBootstrap == nil ? redeemURLString : nil,
            invitationSecret: invitationSecret,
            expiresAt: expiresAt,
            transport: transport,
            mailboxProtocolVersion: mailboxProtocolVersion,
            mailboxBootstrap: mailboxBootstrap
        ).encode(to: encoder)
    }

    private init(payload: InvitationPairingPayload) throws {
        guard payload.schemaID == Self.supportedSchemaID,
              payload.schemaVersion == Self.supportedSchemaVersion else {
            throw ReceiverPairingBundleError.unsupportedSchema
        }
        let transport: ReceiverPairingTransport
        switch (payload.transport, payload.mailboxProtocolVersion) {
        case (.some(.direct), nil), (nil, nil):
            transport = .direct
        case (.some(.mailbox), 1):
            transport = .mailbox
        default:
            throw ReceiverPairingBundleError.unsupportedTransport
        }
        let receiverURL: URL?
        let redeemURL: URL?
        if payload.mailboxBootstrap != nil {
            guard transport == .mailbox,
                  payload.receiverURL == nil,
                  payload.redeemURL == nil else {
                throw ReceiverPairingBundleError.unsupportedTransport
            }
            receiverURL = nil
            redeemURL = nil
        } else {
            guard let receiverString = payload.receiverURL,
                  let redeemString = payload.redeemURL else {
                throw ReceiverPairingBundleError.invalidJSON
            }
            let validatedReceiver = try validatedHTTPURL(receiverString)
            let validatedRedeem = try validatedHTTPURL(redeemString)
            guard urlOrigin(validatedReceiver) == urlOrigin(validatedRedeem) else {
                throw ReceiverPairingBundleError.crossOriginRedeemURL
            }
            receiverURL = validatedReceiver
            redeemURL = validatedRedeem
        }
        guard !payload.invitationSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReceiverPairingBundleError.emptyInvitationSecret
        }
        self.schemaID = payload.schemaID
        self.schemaVersion = payload.schemaVersion
        self.label = payload.label
        self.receiverURLString = payload.receiverURL ?? ""
        self.redeemURLString = payload.redeemURL ?? ""
        self.invitationSecret = payload.invitationSecret
        self.expiresAt = payload.expiresAt
        self.transport = transport
        self.mailboxProtocolVersion = payload.mailboxProtocolVersion
        self.mailboxBootstrap = payload.mailboxBootstrap
        self.receiverURL = receiverURL
        self.redeemURL = redeemURL
    }

    public init(deepLink: URL) throws {
        try self.init(jsonData: PairingLinkDecoder.payloadData(from: deepLink))
    }
}

public enum ReceiverPairingMaterial: Equatable, Sendable {
    case legacy(ReceiverPairingBundle)
    case invitation(ReceiverPairingInvitation)

    public init(jsonData: Data) throws {
        let envelope: PairingSchemaEnvelope
        do {
            envelope = try JSONDecoder().decode(PairingSchemaEnvelope.self, from: jsonData)
        } catch {
            throw ReceiverPairingBundleError.invalidJSON
        }
        switch envelope.schemaID {
        case ReceiverPairingBundle.supportedSchemaID:
            self = .legacy(try ReceiverPairingBundle(jsonData: jsonData))
        case ReceiverPairingInvitation.supportedSchemaID:
            self = .invitation(try ReceiverPairingInvitation(jsonData: jsonData))
        default:
            throw ReceiverPairingBundleError.unsupportedSchema
        }
    }

    public init(deepLink: URL) throws {
        try self.init(jsonData: PairingLinkDecoder.payloadData(from: deepLink))
    }

    public static func decode(_ string: String) throws -> ReceiverPairingMaterial {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = PairingLinkDecoder.pairingURL(from: trimmed) {
            return try ReceiverPairingMaterial(deepLink: url)
        }
        return try ReceiverPairingMaterial(jsonData: Data(trimmed.utf8))
    }
}

public struct ReceiverManualPairing: Equatable, Sendable {
    private static let invitationAlphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    public let receiverURL: URL
    public let redeemURL: URL
    public let invitationCode: String

    public init(serverURLString: String, invitationCode: String) throws {
        let serverURL = try validatedHTTPURL(
            serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard var receiverComponents = URLComponents(
            url: serverURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw ReceiverPairingBundleError.invalidReceiverURL
        }
        if receiverComponents.path.isEmpty || receiverComponents.path == "/" {
            receiverComponents.path = "/v1/batches"
        }
        guard let receiverURL = receiverComponents.url else {
            throw ReceiverPairingBundleError.invalidReceiverURL
        }
        var redeemComponents = receiverComponents
        redeemComponents.percentEncodedPath = receiverEndpointPath(
            "/v1/pairing/redeem",
            besideBatchPath: receiverComponents.percentEncodedPath
        )
        redeemComponents.query = nil
        redeemComponents.fragment = nil
        guard let redeemURL = redeemComponents.url else {
            throw ReceiverPairingBundleError.invalidReceiverURL
        }
        self.receiverURL = receiverURL
        self.redeemURL = redeemURL
        self.invitationCode = try Self.normalizedCode(invitationCode)
    }

    private static func normalizedCode(_ value: String) throws -> String {
        let compact = value
            .uppercased()
            .filter { !$0.isWhitespace && $0 != "-" }
        guard compact.count == 15,
              compact.allSatisfy({ invitationAlphabet.contains($0) })
        else {
            throw ReceiverPairingBundleError.invalidInvitationCode
        }
        let firstSplit = compact.index(compact.startIndex, offsetBy: 5)
        let secondSplit = compact.index(firstSplit, offsetBy: 5)
        return "\(compact[..<firstSplit])-\(compact[firstSplit..<secondSplit])-\(compact[secondSplit...])"
    }
}

private enum PairingLinkDecoder {
    static func pairingURL(from string: String) -> URL? {
        guard let url = URL(string: string), isSupportedPairingURL(url) else {
            return nil
        }
        return url
    }

    static func payloadData(from url: URL) throws -> Data {
        guard isSupportedPairingURL(url) else {
            throw ReceiverPairingBundleError.invalidDeepLink
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let payload = components.queryItems?.first(where: { $0.name == "payload" })?.value,
              !payload.isEmpty
        else {
            throw ReceiverPairingBundleError.missingPayload
        }
        guard let data = base64URLDecode(payload) else {
            throw ReceiverPairingBundleError.invalidJSON
        }
        return data
    }

    private static func isSupportedPairingURL(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "healthbridge", url.host?.lowercased() == "pair" {
            return true
        }
        return url.scheme?.lowercased() == "https" && url.host != nil && url.path == "/pair"
    }
}

private struct LegacyPairingPayload: Decodable {
    let schemaID: String
    let schemaVersion: String
    let label: String
    let receiverURL: String
    let bearerToken: String
    let tokenPrefix: String
    let createdAt: String
    let warning: String

    enum CodingKeys: String, CodingKey {
        case schemaID = "schema_id"
        case schemaVersion = "schema_version"
        case label
        case receiverURL = "receiver_url"
        case bearerToken = "bearer_token"
        case tokenPrefix = "token_prefix"
        case createdAt = "created_at"
        case warning
    }
}

private struct InvitationPairingPayload: Codable {
    let schemaID: String
    let schemaVersion: String
    let label: String
    let receiverURL: String?
    let redeemURL: String?
    let invitationSecret: String
    let expiresAt: String
    let transport: ReceiverPairingTransport?
    let mailboxProtocolVersion: Int?
    let mailboxBootstrap: MailboxBootstrapDescriptor?

    enum CodingKeys: String, CodingKey {
        case schemaID = "schema_id"
        case schemaVersion = "schema_version"
        case label
        case receiverURL = "receiver_url"
        case redeemURL = "redeem_url"
        case invitationSecret = "invitation_secret"
        case expiresAt = "expires_at"
        case transport
        case mailboxProtocolVersion = "mailbox_protocol_version"
        case mailboxBootstrap = "mailbox_bootstrap"
    }
}

private struct PairingSchemaEnvelope: Decodable {
    let schemaID: String

    enum CodingKeys: String, CodingKey {
        case schemaID = "schema_id"
    }
}

private struct URLOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int?
}

/// Places a receiver endpoint beside the batch endpoint. A batch path ending in
/// `/v1/batches` keeps whatever path precedes it, so a receiver mounted below a
/// path prefix is asked for its other endpoints under that prefix. Any other
/// batch path resolves the endpoint at the origin root.
func receiverEndpointPath(_ endpoint: String, besideBatchPath batchPath: String) -> String {
    let batchSuffix = "/v1/batches"
    guard batchPath.hasSuffix(batchSuffix) else { return endpoint }
    return String(batchPath.dropLast(batchSuffix.count)) + endpoint
}

private func validatedHTTPURL(_ string: String) throws -> URL {
    guard let url = URL(string: string),
          let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme),
          url.host != nil,
          url.user == nil,
          url.password == nil
    else {
        throw ReceiverPairingBundleError.invalidReceiverURL
    }
    return url
}

private func urlOrigin(_ url: URL) -> URLOrigin {
    let scheme = url.scheme?.lowercased() ?? ""
    let defaultPort = scheme == "https" ? 443 : 80
    return URLOrigin(
        scheme: scheme,
        host: url.host?.lowercased() ?? "",
        port: url.port ?? defaultPort
    )
}

private func base64URLDecode(_ value: String) -> Data? {
    var base64 = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - base64.count % 4) % 4
    if padding > 0 {
        base64 += String(repeating: "=", count: padding)
    }
    return Data(base64Encoded: base64)
}
