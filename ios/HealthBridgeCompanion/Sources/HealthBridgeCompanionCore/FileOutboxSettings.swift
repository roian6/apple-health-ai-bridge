import Foundation

#if !HEALTH_BRIDGE_MAILBOX_QA
public final class ReceiverSettingsStore {
    public static let defaultReceiverURLString = "http://127.0.0.1:8765/v1/batches"

    private struct ConnectionRecordV1: Codable {
        let version: Int
        let receiverURLString: String
        let bearerToken: String
        let generation: UInt64
        let bindingID: String
    }

    private struct StrictConnectionRecordV1JSONParser {
        private let bytes: [UInt8]
        private var index = 0

        init(data: Data) {
            bytes = Array(data)
        }

        mutating func parse() throws -> ConnectionRecordV1 {
            try consume(0x7B)
            var seen = Set<String>()
            var version: UInt64?
            var receiverURLString: String?
            var bearerToken: String?
            var generation: UInt64?
            var bindingID: String?

            for memberIndex in 0 ..< 5 {
                if memberIndex > 0 {
                    try consume(0x2C)
                }
                skipWhitespace()
                let key = try parseString()
                guard seen.insert(key).inserted else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                try consume(0x3A)
                skipWhitespace()
                switch key {
                case "version":
                    version = try parseUnsignedInteger()
                case "receiverURLString":
                    receiverURLString = try parseString()
                case "bearerToken":
                    bearerToken = try parseString()
                case "generation":
                    generation = try parseUnsignedInteger()
                case "bindingID":
                    bindingID = try parseString()
                default:
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            }

            try consume(0x7D)
            skipWhitespace()
            guard index == bytes.count,
                  version == 1,
                  let receiverURLString,
                  let bearerToken,
                  let generation,
                  let bindingID else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: receiverURLString,
                bearerToken: bearerToken,
                generation: generation,
                bindingID: bindingID
            )
        }

        private mutating func parseString() throws -> String {
            guard index < bytes.count, bytes[index] == 0x22 else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            let start = index
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                switch byte {
                case 0x22:
                    let encoded = Data(bytes[start ..< index])
                    guard let value = try? JSONDecoder().decode(String.self, from: encoded) else {
                        throw ReceiverSettingsRecordError.invalidRecord
                    }
                    return value
                case 0x5C:
                    try consumeStringEscape()
                case 0x00 ..< 0x20:
                    throw ReceiverSettingsRecordError.invalidRecord
                default:
                    continue
                }
            }
            throw ReceiverSettingsRecordError.invalidRecord
        }

        private mutating func consumeStringEscape() throws {
            guard index < bytes.count else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            let escaped = bytes[index]
            index += 1
            if escaped == 0x75 {
                for _ in 0 ..< 4 {
                    guard index < bytes.count, Self.isHexDigit(bytes[index]) else {
                        throw ReceiverSettingsRecordError.invalidRecord
                    }
                    index += 1
                }
                return
            }
            guard [0x22, 0x2F, 0x5C, 0x62, 0x66, 0x6E, 0x72, 0x74].contains(escaped) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }

        private mutating func parseUnsignedInteger() throws -> UInt64 {
            guard index < bytes.count, Self.isDigit(bytes[index]) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            if bytes[index] == 0x30 {
                index += 1
                guard index == bytes.count || !Self.isDigit(bytes[index]) else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                return 0
            }
            var value: UInt64 = 0
            while index < bytes.count, Self.isDigit(bytes[index]) {
                let digit = UInt64(bytes[index] - 0x30)
                let multiplied = value.multipliedReportingOverflow(by: 10)
                let added = multiplied.partialValue.addingReportingOverflow(digit)
                guard !multiplied.overflow, !added.overflow else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                value = added.partialValue
                index += 1
            }
            return value
        }

        private mutating func consume(_ expected: UInt8) throws {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == expected else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            index += 1
        }

        private mutating func skipWhitespace() {
            while index < bytes.count,
                  bytes[index] == 0x20 || bytes[index] == 0x09
                    || bytes[index] == 0x0A || bytes[index] == 0x0D {
                index += 1
            }
        }

        private static func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }

        private static func isHexDigit(_ byte: UInt8) -> Bool {
            isDigit(byte)
                || (byte >= 0x41 && byte <= 0x46)
                || (byte >= 0x61 && byte <= 0x66)
        }
    }

    private enum StoredConnectionRecord {
        case v1(record: ConnectionRecordV1, raw: String)
        case v2(ReceiverConnectionRecordV2)
    }

    private static let recordPrefixV1 = "health-bridge-connection-v1:"
    private static let recordPrefixV2 = "health-bridge-connection-v2:"
    private let userDefaults: UserDefaults
    private let tokenStore: ReceiverTokenStoring
    private let preCutoverBackupStore: ReceiverTokenStoring
    private let synchronizeUserDefaults: () -> Bool
    private let receiverURLKey = "receiverURLString"
    private let receiverSettingsGenerationKey = "receiverSettingsGeneration"
    private let terminalCancellationGenerationKey = "receiverTerminalCancellationGeneration"

    public init(
        userDefaults: UserDefaults = .standard,
        tokenStore: ReceiverTokenStoring = KeychainReceiverTokenStore(),
        preCutoverBackupStore: ReceiverTokenStoring = KeychainReceiverTokenStore(
            account: "pre-v2-connection-record-backup"
        ),
        synchronize: (() -> Bool)? = nil
    ) {
        self.userDefaults = userDefaults
        self.tokenStore = tokenStore
        self.preCutoverBackupStore = preCutoverBackupStore
        self.synchronizeUserDefaults = synchronize ?? { userDefaults.synchronize() }
    }

    public var receiverURLString: String {
        if let stored = try? loadStoredConnectionRecord() {
            if let direct = directHTTPConfiguration(in: stored) {
                return direct.receiverURLString
            }
            if case .v2(let record) = stored, isPairedMailbox(record) {
                return ""
            }
            return Self.defaultReceiverURLString
        }
        return userDefaults.string(forKey: receiverURLKey) ?? Self.defaultReceiverURLString
    }

    // One credential read determines the route, binding and generation.
    // A protected-data error must never look like an unpaired connection.
    func directProcessingConnection(matchingLegacyIdentity identity: String? = nil) throws -> (binding: String, generation: String)? {
        guard let scope = try directUploadSnapshot() else { return nil }
        if let identity, identity != FileOutbox.legacyReceiverIdentity(
            receiverURLString: scope.direct.receiverURLString, bearerToken: scope.direct.bearerToken
        ) { return nil }
        return (scope.binding, scope.generation)
    }

    struct DirectUploadSnapshot: Equatable {
        let binding: String
        let generation: String
        let direct: DirectHTTPConnectionConfigurationV1
    }

    func directUploadSnapshot() throws -> DirectUploadSnapshot? {
        guard let stored = try loadStoredConnectionRecord() else { return nil }
        let record: ReceiverConnectionRecordV2
        switch stored {
        case .v1(let legacy, _): record = projectedV2(from: legacy)
        case .v2(let current): record = current
        }
        guard case .paired(activeTransport: .directHTTP) = record.activation,
              !record.localScope.bindingID.isEmpty,
              !Self.isImportedBinding(record.localScope.bindingID),
              let direct = directHTTPConfiguration(in: record), !direct.bearerToken.isEmpty else { return nil }
        return DirectUploadSnapshot(binding: record.localScope.bindingID, generation: "g\(record.localScope.generation)", direct: direct)
    }

    public var receiverSettingsGeneration: UInt64 {
        if let stored = try? loadStoredConnectionRecord() {
            return localScope(in: stored).generation
        }
        return UInt64(max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey)))
    }

    public var receiverSettingsGenerationToken: String {
        "g\(receiverSettingsGeneration)"
    }

    public var receiverBindingID: String? {
        guard let stored = try? loadStoredConnectionRecord(),
              !localScope(in: stored).bindingID.isEmpty else {
            return nil
        }
        if case .v2(let record) = stored, isPairedMailbox(record) {
            return record.localScope.bindingID
        }
        guard directHTTPConfiguration(in: stored)?.bearerToken.isEmpty == false else {
            return nil
        }
        return localScope(in: stored).bindingID
    }

    public var activeTransport: ReceiverTransportKind? {
        guard let record = try? currentConnectionRecordV2() else { return nil }
        guard case .paired(let activeTransport) = record.activation else { return nil }
        return activeTransport
    }

    @discardableResult
    public func ensureAtomicConnectionRecord() throws -> String? {
        if let stored = try loadStoredConnectionRecord() {
            let record: ReceiverConnectionRecordV2
            switch stored {
            case .v1(let legacy, _):
                record = projectedV2(from: legacy)
            case .v2(let current):
                try restorePreCutoverV1IfExactMatch(current)
                record = current
            }
            return (isPairedMailbox(record)
                || directHTTPConfiguration(in: record)?.bearerToken.isEmpty == false)
                ? record.localScope.bindingID
                : nil
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        if legacyToken.isEmpty, explicitLegacyURL == nil {
            return nil
        }
        guard !legacyToken.isEmpty,
              let explicitLegacyURL,
              !explicitLegacyURL.isEmpty else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        // Older app versions wrote URL and token separately. Even when both values
        // are present, there is no durable proof that they belong together. Never
        // send a legacy token to an unverifiable URL; require an explicit reset and
        // re-pair instead.
        throw ReceiverSettingsRecordError.legacyRecordRequiresRepair
    }

    public func currentConnectionRecordV2() throws -> ReceiverConnectionRecordV2? {
        _ = try ensureAtomicConnectionRecord()
        guard let stored = try loadStoredConnectionRecord() else { return nil }
        switch stored {
        case .v1(let legacy, _):
            return projectedV2(from: legacy)
        case .v2(let record):
            return record
        }
    }

    @discardableResult
    public func invalidateReceiverSettingsGeneration(expectedGeneration: String? = nil) throws -> String {
        let current = try authoritativeRecordForMutation()
        guard expectedGeneration == nil || expectedGeneration == "g\(current.localScope.generation)" else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: current.localScope.generation),
                bindingID: current.localScope.bindingID
            ),
            mailboxIdentity: current.mailboxIdentity,
            activation: current.activation,
            transportConfigurations: current.transportConfigurations
        )
        try persist(record)
        return "g\(record.localScope.generation)"
    }

    public func loadBearerToken() throws -> String {
        if let stored = try loadStoredConnectionRecord() {
            return directHTTPConfiguration(in: stored)?.bearerToken ?? ""
        }
        return try tokenStore.loadToken()
    }

    public func receiverSettingsAreCleared() throws -> Bool {
        if let stored = try loadStoredConnectionRecord() {
            switch stored {
            case .v1(let record, _):
                return record.receiverURLString == Self.defaultReceiverURLString
                    && record.bearerToken.isEmpty
                    && record.bindingID.isEmpty
            case .v2(let record):
                return record.activation == .unpaired
                    && record.transportConfigurations.isEmpty
                    && record.localScope.bindingID.isEmpty
            }
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        return legacyToken.isEmpty
            && (explicitLegacyURL == nil || explicitLegacyURL == Self.defaultReceiverURLString)
    }

    // Persist provenance with the binding across relaunch and private reset.
    // The descriptor-safe prefix plus UUID is 45 bytes. Direct UUIDs are 36
    // bytes. A 43-byte Mailbox binding can start with the same prefix.
    private static let importedBindingPrefix = "imported_"

    private static func isImportedBinding(_ binding: String) -> Bool {
        // Older imports used a dot, which is invalid in task descriptors.
        binding.hasPrefix("imported.")
            || (binding.hasPrefix(importedBindingPrefix) && binding.utf8.count == importedBindingPrefix.utf8.count + 36)
    }

    static func requireEnrolledBinding(_ binding: String) throws {
        guard !isImportedBinding(binding) else { throw ReceiverPairingStateError.enrollmentRequired }
    }

    // A saved import can be checked, replaced or disconnected. Only an
    // enrolled connection can authorize HealthKit reads and delivery.
    var healthUploadBindingID: String? {
        guard let binding = receiverBindingID, !Self.isImportedBinding(binding) else { return nil }
        return binding
    }

    public func saveImportedCredential(
        receiverURLString: String, bearerToken: String, expectedGeneration: String, rotateBindingID: Bool = false
    ) throws {
        try requireCurrentGeneration(expectedGeneration)
        guard try !receiverSettingsAreCleared() else { throw ReceiverPairingStateError.enrollmentRequired }
        try saveDirect(receiverURLString: receiverURLString, bearerToken: bearerToken,
                       rotateBindingID: rotateBindingID, imported: true)
    }

    public func save(
        receiverURLString: String, bearerToken: String, rotateBindingID: Bool = false
    ) throws {
        try saveDirect(receiverURLString: receiverURLString, bearerToken: bearerToken,
                       rotateBindingID: rotateBindingID, imported: false)
    }

    private func saveDirect(
        receiverURLString newReceiverURLString: String, bearerToken newBearerToken: String,
        rotateBindingID: Bool, imported: Bool
    ) throws {
        let previous = try authoritativeRecordForMutation()
        if case .paired(activeTransport: .mailbox) = previous.activation {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
        let previousDirect = directHTTPConfiguration(in: previous)
        let settingsChanged = rotateBindingID
            || previousDirect?.receiverURLString != newReceiverURLString
            || previousDirect?.bearerToken != newBearerToken
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: settingsChanged
                    ? try Self.nextGeneration(after: previous.localScope.generation)
                    : previous.localScope.generation,
                bindingID: settingsChanged || previous.localScope.bindingID.isEmpty
                ? (imported ? Self.importedBindingPrefix : "") + UUID().uuidString.lowercased()
                : previous.localScope.bindingID
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .paired(activeTransport: .directHTTP),
            transportConfigurations: [
                .directHTTP(
                    activation: .active,
                    configuration: DirectHTTPConnectionConfigurationV1(
                        receiverURLString: newReceiverURLString,
                        bearerToken: newBearerToken
                    )
                ),
            ]
        )
        try persist(record)
    }

    func requireNativePairingAdmission(expectedGeneration: String) throws {
        let record = try authoritativeRecordForMutation()
        guard terminalCancellationExpectedGeneration == nil else { throw CancellationError() }
        guard "g\(record.localScope.generation)" == expectedGeneration else { throw ReceiverSettingsGenerationError.staleGeneration }
        guard record.activation != .paired(activeTransport: .mailbox) else {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
    }

    func requireNativePairingAuthority(_ identity: MailboxConnectionIdentityV1, generation: String) throws {
        let record = try authoritativeRecordForMutation()
        if "g\(record.localScope.generation)" == generation, record.activation != .paired(activeTransport: .mailbox) { return }
        guard try nativePairingWasCommitted(identity, generation: generation) else { throw ReceiverSettingsGenerationError.staleGeneration }
    }

    func nativePairingWasCommitted(_ identity: MailboxConnectionIdentityV1, generation: String) throws -> Bool {
        let record = try authoritativeRecordForMutation()
        guard let prior = Self.nativePairingGeneration(generation), prior < UInt64(Int.max) else { return false }
        return record.activation == .paired(activeTransport: .mailbox)
            && record.mailboxIdentity == .available(identity)
            && record.localScope.bindingID == identity.opaqueBinding
            && record.localScope.generation == prior + 1
    }

    func saveNativeMailboxPairing(_ identity: MailboxConnectionIdentityV1, expectedGeneration: String) throws {
        guard terminalCancellationExpectedGeneration == nil else { throw CancellationError() }
        if try nativePairingWasCommitted(identity, generation: expectedGeneration) { return }
        let previous = try authoritativeRecordForMutation()
        guard "g\(previous.localScope.generation)" == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        guard previous.activation != .paired(activeTransport: .mailbox) else {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
        var configurations: [ReceiverTransportConfigurationV1] = []
        if let direct = directHTTPConfiguration(in: previous) {
            configurations.append(.directHTTP(activation: .inactive, configuration: direct))
        }
        configurations.append(.mailbox(activation: .active, configuration: MailboxConnectionConfigurationV1()))
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: previous.localScope.generation), bindingID: identity.opaqueBinding),
            mailboxIdentity: .available(identity), activation: .paired(activeTransport: .mailbox),
            transportConfigurations: configurations)
        try persist(record)
    }

    func clearCancelledNativePairing(_ identity: MailboxConnectionIdentityV1, generation: String) throws {
        // Never clear a pre-existing or later connection on behalf of an old request.
        guard try nativePairingWasCommitted(identity, generation: generation) else { return }
        try clearReceiverSettingsForTerminalCancellation(expectedGeneration: receiverSettingsGenerationToken)
    }

    private static func nativePairingGeneration(_ token: String) -> UInt64? {
        guard token.hasPrefix("g"), let value = UInt64(token.dropFirst()), "g\(value)" == token else { return nil }
        return value
    }

    public func saveMailboxPairing(
        receiverURLString: String,
        bearerToken: String,
        mailboxIdentity: MailboxConnectionIdentityV1,
        expectedGeneration: String
    ) throws {
        let previous = try authoritativeRecordForMutation()
        guard "g\(previous.localScope.generation)" == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        let direct = DirectHTTPConnectionConfigurationV1(
            receiverURLString: receiverURLString,
            bearerToken: bearerToken
        )
        if case .paired(activeTransport: .mailbox) = previous.activation {
            let expected = ReceiverConnectionRecordV2(
                localScope: previous.localScope,
                mailboxIdentity: .available(mailboxIdentity),
                activation: .paired(activeTransport: .mailbox),
                transportConfigurations: [
                    .directHTTP(activation: .inactive, configuration: direct),
                    .mailbox(
                        activation: .active,
                        configuration: MailboxConnectionConfigurationV1()
                    ),
                ]
            )
            guard previous == expected else {
                throw ReceiverSettingsRecordError
                    .transportSwitchRequiresCommittedEmptyOutbox
            }
            return
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: previous.localScope.generation),
                bindingID: mailboxIdentity.opaqueBinding
            ),
            mailboxIdentity: .available(mailboxIdentity),
            activation: .paired(activeTransport: .mailbox),
            transportConfigurations: [
                .directHTTP(activation: .inactive, configuration: direct),
                .mailbox(
                    activation: .active,
                    configuration: MailboxConnectionConfigurationV1()
                ),
            ]
        )
        try persist(record)
    }

    public func save(
        receiverURLString newReceiverURLString: String,
        bearerToken newBearerToken: String,
        expectedGeneration: String,
        rotateBindingID: Bool = false
    ) throws {
        try requireCurrentGeneration(expectedGeneration)
        try save(
            receiverURLString: newReceiverURLString,
            bearerToken: newBearerToken,
            rotateBindingID: rotateBindingID
        )
    }

    public func clearReceiverSettings() throws {
        let previous = try authoritativeRecordForMutation()
        if case .paired(activeTransport: .mailbox) = previous.activation {
            throw ReceiverSettingsRecordError.transportSwitchRequiresCommittedEmptyOutbox
        }
        let settingsChanged = previous.activation != .unpaired
            || !previous.transportConfigurations.isEmpty
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: settingsChanged
                    ? try Self.nextGeneration(after: previous.localScope.generation)
                    : previous.localScope.generation,
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try persist(record)
    }

    public func clearReceiverSettings(expectedGeneration: String) throws {
        try requireCurrentGeneration(expectedGeneration)
        try clearReceiverSettings()
    }

    public func committedReceiverRemovalCancellationGeneration() throws -> UInt64? {
        guard let cancellationGeneration = terminalCancellationExpectedGeneration else {
            return nil
        }
        if let stored = try loadStoredConnectionRecord() {
            guard case .v2(let record) = stored,
                  case .paired(activeTransport: .mailbox) = record.activation,
                  record.transportConfigurations.contains(where: {
                      $0.transport == .mailbox && $0.activation == .active
                  }),
                  record.transportConfigurations.allSatisfy({
                      $0.transport == .mailbox || $0.activation == .inactive
                  }),
                  cancellationGeneration == "g\(record.localScope.generation)" else {
                return nil
            }
            return record.localScope.generation
        }

        let legacyToken = try tokenStore.loadToken()
        guard legacyToken.isEmpty,
              let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey),
              explicitLegacyURL != Self.defaultReceiverURLString else {
            return nil
        }
        let generation = UInt64(
            max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey))
        )
        return cancellationGeneration == "g\(generation)" ? generation : nil
    }

    public func resetInvalidConnectionRecord() throws {
        var committedMailboxRemovalGeneration: UInt64?
        do {
            committedMailboxRemovalGeneration = try committedReceiverRemovalCancellationGeneration()
            if committedMailboxRemovalGeneration == nil {
                if try loadStoredConnectionRecord() != nil {
                    throw ReceiverSettingsRecordError.destructiveResetNotRequired
                }
                let legacyToken = try tokenStore.loadToken()
                let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
                if legacyToken.isEmpty, explicitLegacyURL == nil {
                    throw ReceiverSettingsRecordError.destructiveResetNotRequired
                }
                // Any legacy tuple is unverifiable because older app versions wrote
                // URL and token separately. It is safe to reset only after the caller
                // has put the app into explicit private-state recovery.
            }
        } catch ReceiverSettingsRecordError.invalidRecord {
            // A malformed prefixed atomic record is also confirmed invalid.
        } catch KeychainReceiverTokenStoreError.invalidData {
            // Empty or non-UTF8 Keychain data cannot be interpreted, but can be
            // overwritten by the explicit recovery action.
        }
        let mirroredGeneration = UInt64(max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey)))
        let replacementGeneration: UInt64
        if let committedMailboxRemovalGeneration {
            replacementGeneration = committedMailboxRemovalGeneration
        } else {
            var randomGeneration = UInt64.random(in: 1 ... UInt64(Int.max))
            while randomGeneration == mirroredGeneration {
                randomGeneration = UInt64.random(in: 1 ... UInt64(Int.max))
            }
            replacementGeneration = randomGeneration
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: replacementGeneration,
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try persist(record, preservingCurrentV1: false)
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    public func beginTerminalCancellationIntent(expectedGeneration: String) throws {
        userDefaults.set(expectedGeneration, forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    public var terminalCancellationExpectedGeneration: String? {
        userDefaults.string(forKey: terminalCancellationGenerationKey)
    }

    public func finishTerminalCancellationIntent() throws {
        let pendingGeneration = userDefaults.string(
            forKey: terminalCancellationGenerationKey
        )
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        guard synchronizeUserDefaults() else {
            if let pendingGeneration {
                userDefaults.set(
                    pendingGeneration,
                    forKey: terminalCancellationGenerationKey
                )
            }
            throw ReceiverSettingsRecordError.persistenceFailed
        }
    }

    func finishTerminalCancellationIntentAfterCommittedReceiverClear() throws {
        guard try receiverSettingsAreCleared() else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        userDefaults.removeObject(forKey: terminalCancellationGenerationKey)
        _ = synchronizeUserDefaults()
    }

    public func resolveTerminalCancellationForPrivateReset() throws {
        guard let cancellationGeneration = terminalCancellationExpectedGeneration else {
            return
        }
        if cancellationGeneration == receiverSettingsGenerationToken {
            try clearReceiverSettingsForTerminalCancellation(
                expectedGeneration: cancellationGeneration
            )
        }
        try finishTerminalCancellationIntent()
    }

    private func clearReceiverSettingsForTerminalCancellation(
        expectedGeneration: String
    ) throws {
        let previous = try authoritativeRecordForMutation()
        guard "g\(previous.localScope.generation)" == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        guard case .paired(activeTransport: .mailbox) = previous.activation else {
            try clearReceiverSettings(expectedGeneration: expectedGeneration)
            return
        }
        let record = ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: try Self.nextGeneration(after: previous.localScope.generation),
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
        try Self.validate(record)
        try persistV2(record, preservingCurrentV1: true)
    }

    private func loadStoredConnectionRecord() throws -> StoredConnectionRecord? {
        let raw = try tokenStore.loadToken()
        if raw.hasPrefix(Self.recordPrefixV2) {
            let encoded = String(raw.dropFirst(Self.recordPrefixV2.count))
            guard let data = Data(base64Encoded: encoded),
                  data.base64EncodedString() == encoded,
                  let record = try? JSONDecoder().decode(
                      ReceiverConnectionRecordV2.self,
                      from: data
                  ) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            try Self.validate(record)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let canonical = try? encoder.encode(record), canonical == data else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
            return .v2(record)
        }
        if raw.hasPrefix(Self.recordPrefixV1) {
            let record = try decodeStrictV1(raw)
            return .v1(record: record, raw: raw)
        }
        return nil
    }

    private func authoritativeRecordForMutation() throws -> ReceiverConnectionRecordV2 {
        if let stored = try loadStoredConnectionRecord() {
            switch stored {
            case .v1(let legacy, _):
                return projectedV2(from: legacy)
            case .v2(let record):
                return record
            }
        }
        let legacyToken = try tokenStore.loadToken()
        let explicitLegacyURL = userDefaults.string(forKey: receiverURLKey)
        if !legacyToken.isEmpty,
           let explicitLegacyURL,
           !explicitLegacyURL.isEmpty {
            throw ReceiverSettingsRecordError.legacyRecordRequiresRepair
        }
        guard legacyToken.isEmpty, explicitLegacyURL == nil else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        return ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: UInt64(
                    max(0, userDefaults.integer(forKey: receiverSettingsGenerationKey))
                ),
                bindingID: ""
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: .unpaired,
            transportConfigurations: []
        )
    }

    private func projectedV2(from legacy: ConnectionRecordV1) -> ReceiverConnectionRecordV2 {
        let isUnpaired = legacy.receiverURLString == Self.defaultReceiverURLString
            && legacy.bearerToken.isEmpty
            && legacy.bindingID.isEmpty
        return ReceiverConnectionRecordV2(
            localScope: ReceiverLocalConnectionScopeV1(
                generation: legacy.generation,
                bindingID: legacy.bindingID
            ),
            mailboxIdentity: .unavailable(.notProvisionedByLegacyHTTPPairing),
            activation: isUnpaired ? .unpaired : .paired(activeTransport: .directHTTP),
            transportConfigurations: isUnpaired
                ? []
                : [
                    .directHTTP(
                        activation: .active,
                        configuration: DirectHTTPConnectionConfigurationV1(
                            receiverURLString: legacy.receiverURLString,
                            bearerToken: legacy.bearerToken
                        )
                    ),
                ]
        )
    }

    private func restorePreCutoverV1IfExactMatch(
        _ current: ReceiverConnectionRecordV2
    ) throws {
        guard legacyV1Representation(of: current) != nil else {
            return
        }
        let raw = try preCutoverBackupStore.loadToken()
        guard !raw.isEmpty else { return }
        let legacy = try decodeStrictV1(raw)
        guard current == projectedV2(from: legacy) else { return }
        try tokenStore.saveToken(raw)
        mirror(current)
    }

    private func decodeStrictV1(_ raw: String) throws -> ConnectionRecordV1 {
        guard raw.hasPrefix(Self.recordPrefixV1) else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        let encoded = String(raw.dropFirst(Self.recordPrefixV1.count))
        guard let data = Data(base64Encoded: encoded),
              data.base64EncodedString() == encoded else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        var parser = StrictConnectionRecordV1JSONParser(data: data)
        let record = try parser.parse()
        try Self.validate(record)
        return record
    }

    private func persist(
        _ record: ReceiverConnectionRecordV2,
        preservingCurrentV1: Bool = true
    ) throws {
        try Self.validate(record)
        if let legacy = legacyV1Representation(of: record) {
            try persistV1(
                legacy,
                projection: record,
                inspectCurrent: preservingCurrentV1
            )
            return
        }
        try persistV2(record, preservingCurrentV1: preservingCurrentV1)
    }

    private func persistV1(
        _ legacy: ConnectionRecordV1,
        projection: ReceiverConnectionRecordV2,
        inspectCurrent: Bool
    ) throws {
        try Self.validate(legacy)
        let current = inspectCurrent ? try loadStoredConnectionRecord() : nil
        let existingBackup = try preCutoverBackupStore.loadToken()
        let currentRaw: String?
        if let current, case .v1(_, let raw) = current {
            currentRaw = raw
        } else {
            currentRaw = nil
        }

        let targetRaw: String
        if let current,
           case .v1(let currentLegacy, let raw) = current,
           projectedV2(from: currentLegacy) == projection {
            targetRaw = raw
        } else if !existingBackup.isEmpty,
                  let backupLegacy = try? decodeStrictV1(existingBackup),
                  projectedV2(from: backupLegacy) == projection {
            targetRaw = existingBackup
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(legacy)
            targetRaw = Self.recordPrefixV1 + data.base64EncodedString()
        }

        let primaryChanged = currentRaw != targetRaw
        let backupIsStale = !existingBackup.isEmpty && existingBackup != targetRaw
        if backupIsStale {
            try preCutoverBackupStore.saveToken("")
        }
        if primaryChanged {
            try tokenStore.saveToken(targetRaw)
        }
        guard primaryChanged || backupIsStale else { return }
        mirror(projection)
    }

    private func persistV2(
        _ record: ReceiverConnectionRecordV2,
        preservingCurrentV1: Bool
    ) throws {
        if preservingCurrentV1,
           case .v1(_, let raw) = try loadStoredConnectionRecord() {
            let existingBackup = try preCutoverBackupStore.loadToken()
            if existingBackup.isEmpty {
                try preCutoverBackupStore.saveToken(raw)
            } else if existingBackup != raw {
                throw ReceiverSettingsRecordError.persistenceFailed
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try tokenStore.saveToken(Self.recordPrefixV2 + data.base64EncodedString())
        mirror(record)
    }

    private func legacyV1Representation(
        of record: ReceiverConnectionRecordV2
    ) -> ConnectionRecordV1? {
        guard record.mailboxIdentity
                == .unavailable(.notProvisionedByLegacyHTTPPairing) else {
            return nil
        }
        switch record.activation {
        case .unpaired:
            guard record.transportConfigurations.isEmpty else { return nil }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: Self.defaultReceiverURLString,
                bearerToken: "",
                generation: record.localScope.generation,
                bindingID: ""
            )
        case .paired(activeTransport: .directHTTP):
            guard record.transportConfigurations.count == 1,
                  case .directHTTP(.active, let direct)
                    = record.transportConfigurations[0] else {
                return nil
            }
            return ConnectionRecordV1(
                version: 1,
                receiverURLString: direct.receiverURLString,
                bearerToken: direct.bearerToken,
                generation: record.localScope.generation,
                bindingID: record.localScope.bindingID
            )
        case .paired(activeTransport: .mailbox):
            return nil
        }
    }

    private func mirror(_ record: ReceiverConnectionRecordV2) {
        let direct = directHTTPConfiguration(in: record)
        if direct?.receiverURLString == nil
            || direct?.receiverURLString == Self.defaultReceiverURLString {
            userDefaults.removeObject(forKey: receiverURLKey)
        } else {
            userDefaults.set(direct?.receiverURLString, forKey: receiverURLKey)
        }
        userDefaults.set(Int(record.localScope.generation), forKey: receiverSettingsGenerationKey)
    }

    private static func validate(_ record: ConnectionRecordV1) throws {
        let isUnpaired = record.receiverURLString == defaultReceiverURLString
            && record.bearerToken.isEmpty
            && record.bindingID.isEmpty
        let isPaired = !record.receiverURLString.isEmpty
            && !record.bearerToken.isEmpty
            && !record.bindingID.isEmpty
        guard record.version == 1,
              record.generation <= UInt64(Int.max),
              isUnpaired || isPaired else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
    }

    private static func validate(_ record: ReceiverConnectionRecordV2) throws {
        guard record.version == 2,
              record.localScope.generation <= UInt64(Int.max),
              Set(record.transportConfigurations.map(\.transport)).count
                == record.transportConfigurations.count else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        for configuration in record.transportConfigurations {
            switch configuration {
            case .directHTTP(_, let direct):
                guard !direct.receiverURLString.isEmpty, !direct.bearerToken.isEmpty else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            case .mailbox(_, let mailbox):
                guard mailbox.protocolVersion == 1 else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
                guard case .available = record.mailboxIdentity else {
                    throw ReceiverSettingsRecordError.invalidRecord
                }
            }
        }
        if case .available(let identity) = record.mailboxIdentity {
            let identifiers = [
                identity.receiverID,
                identity.deviceID,
                identity.devicePrincipal,
                identity.deviceSigningKeyID,
                identity.deviceAgreementKeyID,
                identity.receiverSigningKeyID,
                identity.receiverAgreementKeyID,
                identity.receiverSigningPublicKey,
                identity.receiverAgreementPublicKey,
                identity.opaqueBinding,
            ]
            guard identity.connectionGeneration > 0,
                  identifiers.allSatisfy({ !$0.isEmpty }),
                  Data(hexV1: identity.receiverID)?.count == 16,
                  Data(hexV1: identity.deviceID)?.count == 16,
                  let receiverSigning = Data(
                      strictBase64URL: identity.receiverSigningPublicKey,
                      count: 32
                  ),
                  let receiverAgreement = Data(
                      strictBase64URL: identity.receiverAgreementPublicKey,
                      count: 32
                  ),
                  Data(strictBase64URL: identity.opaqueBinding, count: 32) != nil,
                  mailboxKeyIdentifier(
                      algorithm: "ed25519",
                      publicKey: receiverSigning
                  ) == identity.receiverSigningKeyID,
                  mailboxKeyIdentifier(
                      algorithm: "x25519",
                      publicKey: receiverAgreement
                  ) == identity.receiverAgreementKeyID else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }
        switch record.activation {
        case .unpaired:
            guard record.localScope.bindingID.isEmpty,
                  record.transportConfigurations.isEmpty else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        case .paired(let activeTransport):
            guard !record.localScope.bindingID.isEmpty,
                  record.transportConfigurations.filter({ $0.activation == .active }).count == 1,
                  record.transportConfigurations.contains(where: {
                      $0.transport == activeTransport && $0.activation == .active
                  }) else {
                throw ReceiverSettingsRecordError.invalidRecord
            }
        }
    }

    // Call only after stored-record validation, which checks identity keys,
    // a nonempty binding and exactly one matching active configuration.
    private func isPairedMailbox(_ record: ReceiverConnectionRecordV2) -> Bool {
        guard record.activation == .paired(activeTransport: .mailbox),
              case .available = record.mailboxIdentity else {
            return false
        }
        return true
    }

    private func localScope(in stored: StoredConnectionRecord) -> ReceiverLocalConnectionScopeV1 {
        switch stored {
        case .v1(let record, _):
            ReceiverLocalConnectionScopeV1(
                generation: record.generation,
                bindingID: record.bindingID
            )
        case .v2(let record): record.localScope
        }
    }

    private func directHTTPConfiguration(
        in stored: StoredConnectionRecord
    ) -> DirectHTTPConnectionConfigurationV1? {
        switch stored {
        case .v1(let record, _):
            guard !record.bearerToken.isEmpty else { return nil }
            return DirectHTTPConnectionConfigurationV1(
                receiverURLString: record.receiverURLString,
                bearerToken: record.bearerToken
            )
        case .v2(let record):
            return directHTTPConfiguration(in: record)
        }
    }

    private func directHTTPConfiguration(
        in record: ReceiverConnectionRecordV2
    ) -> DirectHTTPConnectionConfigurationV1? {
        for configuration in record.transportConfigurations {
            if case .directHTTP(_, let direct) = configuration {
                return direct
            }
        }
        return nil
    }

    private static func nextGeneration(after generation: UInt64) throws -> UInt64 {
        guard generation < UInt64(Int.max) else {
            throw ReceiverSettingsRecordError.invalidRecord
        }
        return generation + 1
    }

    private func requireCurrentGeneration(_ expectedGeneration: String) throws {
        guard receiverSettingsGenerationToken == expectedGeneration else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
    }
}
#endif
