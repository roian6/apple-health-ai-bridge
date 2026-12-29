import CryptoKit
import Foundation

// Apply protection before writing any sensitive bytes or making the file visible.
enum ProtectedSidecar {
    static func replace(
        _ url: URL, with bytes: Data, fileManager: FileManager,
        completeProtection: Bool = true, onRename: () -> Void = {}
    ) throws {
        let staged = url.appendingPathExtension("pending-write")
        if fileManager.fileExists(atPath: staged.path) { try fileManager.removeItem(at: staged) }
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if code == .EACCES || code == .EPERM {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
            throw POSIXError(code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? fileManager.removeItem(at: staged) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = staged
        try target.setResourceValues(values)
        #if os(iOS)
        let protection: FileProtectionType = completeProtection ? .complete : .completeUntilFirstUserAuthentication
        try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: staged.path)
        #endif
        try handle.write(contentsOf: bytes)
        guard fsync(handle.fileDescriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try handle.close()
        guard rename(staged.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        onRename()
        try syncDirectory(url.deletingLastPathComponent())
    }

    static func syncDirectory(_ url: URL) throws {
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

public final class FileOutbox {
    public struct ObservationOwner: Codable, Equatable, Sendable {
        fileprivate let binding: String
        fileprivate let installationDigest: String

        public init(installationID: String, receiverBindingID: String) throws {
            guard !installationID.isEmpty, !receiverBindingID.isEmpty else { throw SequenceError.invalidManifest }
            binding = receiverBindingID
            installationDigest = FileOutbox.sha256(Data(installationID.lowercased().utf8))
        }
    }

    private struct ObservationCheckpoint: Codable, Equatable {
        let owner: ObservationOwner
        let namespace: String
        var nextSequence: UInt64
        var issued: Bool
        var detached = false
    }

    public enum ObservationReset {
        case retained(ObservationOwner)
        case unpaired
    }

    private struct EnqueueTransactionJournal: Codable, Equatable {
        static let currentVersion = 2

        let version: Int
        var transactions: [EnqueueTransaction]
    }

    enum SequenceError: Error {
        case exhausted
        case invalidManifest
    }

    struct MissingObservationOrder: LocalizedError {
        var errorDescription: String? {
            "This connection has no verifiable observation order. Disconnect in Settings and use a fresh invitation or setup code."
        }
    }

    static let sequenceFilename = ".fifo-sequence"
    private static let clearIntentFilename = ".clear-intent"
    private static let terminalResetRequestFilename = ".terminal-reset-request"
    static let enqueueTransactionFilename = ".enqueue-transaction"
    static let mailboxEnvelopeIntentFilename = ".mailbox-envelope-intent"
    let directory: URL
    let fileManager: FileManager
    public private(set) var requiresLegacyDirectDrain = false
    // Rebuilt from the journal before each reconciliation. Preserve the
    // accepted prefix while holding every member of an interrupted publication.
    var oversizedEnqueue: [String: UInt64] = [:]
    var hasStagedSizeHold: Bool { !oversizedEnqueue.isEmpty }
    private var stagedDependencies: [String: (revision: NutritionPayloadRevision, keys: Set<String>)] = [:]
    #if !HEALTH_BRIDGE_MAILBOX_QA
    // The default outbox can open before the connection store. Resolve
    // untagged recovery against the live binding when it becomes available.
    weak var recoverySettingsStore: ReceiverSettingsStore?
    #endif
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var observeManifestRead: ((Int) -> Void)?
    var observeSeal: (() -> Void)?
    #endif
    var observeDirectPayloadHash: (Int) -> Void = { _ in }
    var observeMailboxArtifactHash: (Int) -> Void = { _ in }
    var verifiedMailboxArtifacts: [String: MailboxArtifactRevision] = [:]
    var verifiedMailboxRecords: [String: (key: Data, record: MailboxAckOutboxRecord)] = [:]
    private var decodedJournal: (bytes: Data, transactions: [EnqueueTransaction])?
    // A write hook can replace the file. The first read must compare the
    // bytes before pinning a revision, then release the encoded copy.
    var decodedManifest: (bytes: Data, value: SequenceManifest)? {
        didSet { if decodedManifest != nil { verifiedManifest = nil } }
    }
    var verifiedManifest: (revision: NutritionPayloadRevision, value: SequenceManifest)?
    var cleanQueue: (revision: UploadRevision, items: [FileOutboxItem])?
    var observeNutritionCodec: @Sendable () -> Void = {}
    var preparedNutritionPayloads: [String: PreparedNutritionPayload] = [:]
    var lastNutritionSelection: (binding: String, generation: String, itemIDs: Set<String>, support: NutritionSupport)?
    var nutritionSplitFault: (NutritionSplitBoundary) throws -> Void = { _ in }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    public weak var automaticSyncDiagnosticDraft: AutomaticSyncDiagnosticDraft?
    public var automaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore()

    public func noteDiagnosticEnqueue(_ items: [FileOutboxItem], complete: Bool, types: Set<String> = []) {
        guard let draft = automaticSyncDiagnosticDraft else { return }
        if complete, !items.isEmpty { automaticSyncDiagnosticStore.noteEvent(.enqueue) }
        let ids = items.compactMap { UUID(uuidString: String($0.id.suffix(36))) }
        if complete { automaticSyncDiagnosticStore.noteSealed(ids) }
        draft.noteQueued(itemIDs: ids, complete: complete, types: types)
        draft.checkpoint(using: automaticSyncDiagnosticStore)
    }

    @MainActor
    func noteDiagnosticFinalization(_ itemID: String, callback: ContinuousClock.Instant?) {
        // The first ACK in a chunked sequence may still be awaiting a sibling.
        // Inspect only the existing journal, without triggering reconciliation.
        guard automaticSyncDiagnosticStore.timingEnabled,
              let transactions = try? loadEnqueueTransactions(),
              !transactions.contains(where: { $0.entries.contains(where: { $0.id == itemID }) }) else { return }
        automaticSyncDiagnosticStore.noteFinalized(itemID, callback: callback)
    }

    public func noteDiagnosticDelivery(itemID: String, outcome: AutomaticSyncDeliveryOutcome) {
        guard let localID = UUID(uuidString: String(itemID.suffix(36))) else { return }
        automaticSyncDiagnosticDraft?.noteDelivery(itemID: localID, outcome: outcome)
        guard automaticSyncDiagnosticDraft?.defersPersistenceUntilObserverAcknowledgement != true else { return }
        _ = automaticSyncDiagnosticStore.noteDelivery(itemID: localID, outcome: outcome)
    }
    #endif

    public var directoryURL: URL { directory }
    public var clearIntentIsActive: Bool {
        fileManager.fileExists(atPath: clearIntentURL.path)
    }
    public var terminalResetRequestIsActive: Bool {
        fileManager.fileExists(atPath: terminalResetRequestURL.path)
    }
    public var destructiveRecoveryIsRequested: Bool {
        clearIntentIsActive || terminalResetRequestIsActive
    }

    public static func beginTerminalResetRequest(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        let requestURL = directory.appendingPathComponent(terminalResetRequestFilename)
        if !fileManager.fileExists(atPath: requestURL.path) {
            try Data("reset".utf8).write(to: requestURL, options: [.atomic])
        }
        try applySensitiveFileAttributes(to: requestURL, fileManager: fileManager)
    }

    public static func destructiveRecoveryIsRequested(
        directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        fileManager.fileExists(
            atPath: directory.appendingPathComponent(clearIntentFilename).path
        ) || fileManager.fileExists(
            atPath: directory.appendingPathComponent(terminalResetRequestFilename).path
        )
    }

    public static func beginDestructiveRecovery(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        let intentURL = directory.appendingPathComponent(clearIntentFilename)
        if !fileManager.fileExists(atPath: intentURL.path) {
            try Data("clear".utf8).write(to: intentURL, options: [.atomic])
        }
        try applySensitiveFileAttributes(to: intentURL, fileManager: fileManager)
    }

    public static func completeDestructiveRecovery(
        directory: URL,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDestructiveRecoveryResult {
        try completeDestructiveRecovery(
            directory: directory,
            fileManager: fileManager,
            allowsMailboxArtifacts: false
        )
    }

    public static func completeConfirmedTerminalReset(
        directory: URL,
        observationReset: ObservationReset? = nil,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDestructiveRecoveryResult {
        try completeDestructiveRecovery(
            directory: directory,
            fileManager: fileManager,
            allowsMailboxArtifacts: true,
            observationReset: observationReset
        )
    }

    private static func completeDestructiveRecovery(
        directory: URL,
        fileManager: FileManager,
        allowsMailboxArtifacts: Bool,
        observationReset: ObservationReset? = nil
    ) throws -> FileOutboxDestructiveRecoveryResult {
        let intentURL = directory.appendingPathComponent(clearIntentFilename)
        guard fileManager.fileExists(atPath: intentURL.path) else {
            throw FileOutboxClearIntentError.clearIntentRequired
        }
        if !allowsMailboxArtifacts,
           try mailboxArtifactReadiness(directory: directory, fileManager: fileManager) != .ready {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        let outbox = try FileOutbox(directory: directory, fileManager: fileManager)
        switch observationReset {
        case .retained(let owner):
            let checkpoint = try outbox.checkpointForReset(owner)
            var clean = SequenceManifest.empty
            clean.observationOwner = owner
            clean.observationNamespace = checkpoint.namespace
            clean.nextSequence = checkpoint.nextSequence
            // Replace the FIFO under the intent. Never leave a gap that could
            // be mistaken for a new installation after an interrupted clear.
            try outbox.persistManifest(clean)
        case .unpaired:
            try outbox.detachObservationOrder()
        case nil:
            // Legacy callers cannot discard a bound ordering fence.
            guard try outbox.loadObservationCheckpoint() == nil,
                  (try? outbox.loadManifest())?.observationNamespace == nil else {
                throw SequenceError.invalidManifest
            }
        }
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        var removedPayloadCount = 0
        for child in children where child.lastPathComponent != clearIntentFilename {
            if case .retained = observationReset, child.lastPathComponent == sequenceFilename { continue }
            if child.pathExtension == "json" {
                removedPayloadCount += 1
            }
            try fileManager.removeItem(at: child)
        }
        try outbox.finishClearIntent()
        return FileOutboxDestructiveRecoveryResult(
            outbox: outbox,
            removedPayloadCount: removedPayloadCount
        )
    }

    // The worker only examines immutable input. Recovery writes, if needed,
    // still belong to the existing gated outbox. Never create a second writer.
    private actor QueueReader {
        static let shared = QueueReader()

        func read(_ directory: URL, cached: SequenceManifest?,
                  written: (bytes: Data, value: SequenceManifest)?) throws -> (SequenceManifest, [FileOutboxItem])? {
            let reader = FileOutbox(reading: directory)
            let manifest: SequenceManifest
            if let cached {
                manifest = cached
            } else {
                let bytes = try Data(contentsOf: reader.sequenceURL)
                if let written, written.bytes == bytes {
                    manifest = written.value
                } else {
                    manifest = try JSONDecoder().decode(SequenceManifest.self, from: bytes)
                    try FileOutbox.validate(manifest)
                }
            }
            guard manifest.projectionIntervals == nil,
                  manifest.version == SequenceManifest.directOnlyVersion, manifest.entries.count <= 64,
                  manifest.nutritionSplits?.isEmpty != false,
                  manifest.entries.allSatisfy({ $0.directPayloadSHA256 != nil }) else { return nil }
            let transactions = try reader.loadEnqueueTransactions()
            guard transactions.allSatisfy({ $0.direct != nil && $0.directAcknowledgedIDs.isEmpty
                && $0.invalidatedSleepDigest == nil && $0.directSleepCleanupIntent == nil }) else { return nil }
            let entries = transactions.flatMap(\.entries).sorted { $0.sequence < $1.sequence }
            let ids = Set(entries.map(\.id))
            guard entries == manifest.entries.sorted(by: { $0.sequence < $1.sequence }),
                  manifest.directRetries?.keys.allSatisfy(ids.contains) != false,
                  manifest.probeDeferrals?.keys.allSatisfy(ids.contains) != false else { return nil }
            let files = try reader.fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            if manifest.projectionIndexSeal == nil, files.contains(where: { $0.lastPathComponent.hasPrefix(FileOutbox.indexPrefix) }) {
                throw SequenceError.invalidManifest
            }
            guard files.allSatisfy({ !FileOutbox.isEnvelopeArtifact($0) && $0.pathExtension != "staged" }),
                  Set(files.filter { $0.pathExtension == "json" }.map(reader.payloadID)) == ids else { return nil }
            return (manifest, try reader.pendingItems(in: manifest))
        }
    }

    private init(reading directory: URL) {
        self.directory = directory
        fileManager = .default
    }

    @MainActor
    func prepareDirectQueue() async throws {
        guard fileManager === FileManager.default, !hasStagedSizeHold else { return }
        let revision = try uploadRevision()
        guard let file = revision.manifest, revision != cleanQueue?.revision else { return }
        let cached = verifiedManifest.flatMap { $0.revision == file ? $0.value : nil }
        let result = try await QueueReader.shared.read(directory, cached: cached, written: decodedManifest)
        try Task.checkCancellation()
        guard try uploadRevision() == revision else { throw CancellationError() }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        if cached == nil { observeManifestRead?(Int(file.size)) }
        #endif
        guard let (manifest, items) = result else { return }
        if cached == nil { try Self.applySensitiveFileAttributes(to: sequenceURL, fileManager: fileManager) }
        guard try uploadRevision() == revision else { return }
        decodedManifest = nil
        verifiedManifest = (file, manifest)
        cleanQueue = (revision, items)
    }

    public init(directory: URL, fileManager: FileManager = .default) throws {
        self.directory = directory
        self.fileManager = fileManager
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        try hardenExistingPayloads()
        if clearIntentIsActive {
            try Self.applySensitiveFileAttributes(to: clearIntentURL, fileManager: fileManager)
        }
        if terminalResetRequestIsActive {
            try Self.applySensitiveFileAttributes(
                to: terminalResetRequestURL,
                fileManager: fileManager
            )
        }
        if destructiveRecoveryIsRequested { return }
        do {
            _ = try loadEnqueueTransactions()
            try recoverMailboxEnvelopeFinalizationIfNeeded()
            let manifest = try reconciledManifest()
            if manifest.projectionIndexSeal == SequenceManifest.noIndex { try retireProjectionIndexes(except: nil) }
        } catch FileOutboxCompatibilityError.unverifiedDirectLedger {
            // Keep the original queue intact for a verified drain on its writer.
            requiresLegacyDirectDrain = true
        }
    }

    // Keep only the ordering fence outside the resettable queue. No sample IDs,
    // intervals, anchors, credentials or delivery state belong in this file.
    var observationURL: URL {
        directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent).observation-order", isDirectory: true)
            .appendingPathComponent("checkpoint")
    }

    private func protectObservationFile(_ url: URL) throws {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw SequenceError.invalidManifest }
        if attributes[.posixPermissions] as? Int != 0o600 {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try Self.applySensitiveFileAttributes(to: url, fileManager: fileManager)
    }

    private func loadObservationCheckpoint() throws -> ObservationCheckpoint? {
        do {
            try protectObservationFile(observationURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        let bytes = try Data(contentsOf: observationURL)
        let json = bytes.dropFirst(SHA256.Digest.byteCount)
        guard bytes.prefix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: json)) else {
            throw SequenceError.invalidManifest
        }
        let checkpoint = try JSONDecoder().decode(ObservationCheckpoint.self, from: json)
        guard checkpoint.nextSequence > 0, UUID(uuidString: checkpoint.namespace) != nil,
              !checkpoint.owner.binding.isEmpty, Self.isSHA256(checkpoint.owner.installationDigest)
        else { throw SequenceError.invalidManifest }
        return checkpoint
    }

    private func saveObservationCheckpoint(_ checkpoint: ObservationCheckpoint) throws {
        let parent = observationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try fileManager.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw SequenceError.invalidManifest }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        try Self.applySensitiveFileAttributes(to: parent, fileManager: fileManager)
        let json = try JSONEncoder().encode(checkpoint)
        let bytes = Data(SHA256.hash(data: json)) + json
        let staged = parent.appendingPathComponent(UUID().uuidString + ".staged")
        defer { try? fileManager.removeItem(at: staged) }
        try bytes.write(to: staged, options: .withoutOverwriting)
        try protectObservationFile(staged)
        guard rename(staged.path, observationURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public func hasIssuedObservation() throws -> Bool {
        try loadObservationCheckpoint()?.issued == true
    }

    private func detachObservationOrder() throws {
        guard var saved = try loadObservationCheckpoint(), !saved.detached else { return }
        saved.detached = true
        try saveObservationCheckpoint(saved)
    }

    // Called only with an authoritative connection read and upload admission
    // closed. A new binding is a boundary only after the old queue has drained.
    func prepareObservationOrder(for owner: ObservationOwner?, freshInstallation: Bool = false) throws {
        try requireUploadAdmission()
        guard var manifest = try loadManifest() else { throw SequenceError.invalidManifest }
        var saved = try loadObservationCheckpoint()
        if let previous = manifest.observationOwner, let saved, previous != saved.owner {
            throw SequenceError.invalidManifest
        }
        let priorOwner = manifest.observationOwner ?? saved?.owner
        if owner == nil || (priorOwner != nil && priorOwner?.binding != owner?.binding) {
            guard priorOwner != nil || manifest.observationNamespace != nil else { return }
            // A local credential rotation does not change the Receiver's
            // installation principal. Never mint a second order for it.
            if let owner, let priorOwner {
                guard let saved, !saved.issued ||
                        (freshInstallation && priorOwner.installationDigest != owner.installationDigest)
                else { throw SequenceError.invalidManifest }
            }
            guard manifest.entries.allSatisfy({ $0.deliveryState?.phase == .committedFinalized }),
                  try payloadFileURLs().isEmpty, try loadEnqueueTransactions().isEmpty else {
                throw SequenceError.invalidManifest
            }
            manifest.observationOwner = nil
            manifest.observationNamespace = nil
            manifest.projectionIntervals = nil
            manifest.projectionIndex = nil
            manifest.projectionIndexSeal = SequenceManifest.noIndex
            manifest.projectionRepairs = nil
            manifest.projectionHistory = nil
            manifest.projectionCompleted = nil
            manifest.rawStepsTurn = nil
            manifest.offeredDailyTurn = nil
            manifest.dailyQuantityTurns = nil
            #if !HEALTH_BRIDGE_MAILBOX_QA
            manifest.projectionProbes = nil
            #endif
            if owner != nil { try validateLegacyOrder(manifest, owner: nil, namespace: nil) }
            try detachObservationOrder()
            try persistManifest(manifest)
            try retireProjectionIndexes(except: nil)
            if let owner {
                let initial = ObservationCheckpoint(owner: owner, namespace: UUID().uuidString.lowercased(),
                                                    nextSequence: manifest.nextSequence, issued: false)
                try saveObservationCheckpoint(initial)
                saved = initial
            }
        }
        guard let owner else { return }
        let checkpoint = try observationCheckpoint(for: owner, manifest: manifest, saved: saved, freshInstallation: freshInstallation)
        if saved != checkpoint { try saveObservationCheckpoint(checkpoint) }
        // A queue with no observations may contain unrelated recovery
        // evidence. Leave its bytes intact until the first reservation.
        guard manifest.observationNamespace != nil || manifest.observationOwner != nil else { return }
        if manifest.observationOwner != owner || manifest.observationNamespace != checkpoint.namespace
            || manifest.nextSequence < checkpoint.nextSequence {
            manifest.observationOwner = owner
            manifest.observationNamespace = checkpoint.namespace
            manifest.nextSequence = checkpoint.nextSequence
            try persistManifest(manifest)
        }
    }

    // A pre-checkpoint namespace was global to the queue. Only actual
    // observations (not a newly queued, unrelated payload) attest its owner.
    private func validateLegacyOrder(
        _ manifest: SequenceManifest, owner: ObservationOwner?, namespace: String?
    ) throws {
        var witnessed = false
        func verifyKey(_ key: String, components: Int = 3) throws {
            let fields = key.components(separatedBy: "\n")
            guard let owner, fields.count == components, fields.first == owner.binding,
                  fields.allSatisfy({ !$0.isEmpty }) else { throw SequenceError.invalidManifest }
            witnessed = true
        }
        func verifySequence(_ sequence: UInt64) throws {
            guard sequence > 0, sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        }
        for key in try projectionIntervals(in: manifest).keys { try verifyKey(key, components: 4) }
        for (key, _) in manifest.projectionHistory ?? [:] { try verifyKey(key) }
        for table in [manifest.projectionRepairs, manifest.projectionCompleted] {
            for (key, intervals) in table ?? [:] {
                try verifyKey(key)
                for interval in intervals { try verifySequence(interval.sequence) }
            }
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        for (key, probes) in manifest.projectionProbes ?? [:] {
            try verifyKey(key)
            if let probe = probes.outstanding { try verifySequence(probe.sequence) }
            if let probe = probes.acknowledged { try verifySequence(probe.sequence) }
        }
        #endif
        func verifyPayload(_ bytes: Data, binding: String?) throws {
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
            for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix("daily_projection_observation:") {
                let order = try JSONDecoder().decode(DailyProjectionObservationOrder.self, from: Data(cursor.cursorValue.utf8))
                guard let owner, let namespace, binding == owner.binding, order.namespace == namespace else {
                    throw SequenceError.invalidManifest
                }
                try verifySequence(order.sequence)
                witnessed = true
            }
        }
        var bindings: [String: String] = [:]
        for entry in manifest.entries + (try loadEnqueueTransactions()).flatMap(\.entries) {
            if let owner, entry.receiverIdentity != owner.binding { throw SequenceError.invalidManifest }
            bindings[entry.id] = entry.receiverIdentity
        }
        for split in manifest.nutritionSplits ?? [] {
            for data in [split.supportedPayload, split.remainderPayload].compactMap({ $0 }) {
                try verifyPayload(data, binding: split.receiverIdentity)
            }
        }
        for url in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where ["json", "staged"].contains(url.pathExtension) {
            let binding = bindings[payloadID(for: url)]
            if let owner, binding != owner.binding { throw SequenceError.invalidManifest }
            try verifyPayload(Data(contentsOf: url), binding: binding)
        }
        guard witnessed == (namespace != nil) else { throw SequenceError.invalidManifest }
    }

    // A pre-limit writer persisted its journal before advancing the FIFO.
    // Count complete unpublished sequences for migration only. A reset can
    // reopen the journal before normal recovery has classified oversized work.
    private func legacyNextSequence(_ manifest: SequenceManifest, owner: ObservationOwner) throws -> UInt64 {
        let published = Dictionary(uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) })
        var next = manifest.nextSequence
        for transaction in try loadEnqueueTransactions() {
            // Published transactions can remain in the journal awaiting ACK.
            if transaction.entries.allSatisfy({ entry in
                published[entry.id].map { Self.hasSameCollectionIdentity($0, entry) } == true
            }) { continue }
            guard transaction.directAcknowledgedIDs.isEmpty, transaction.invalidatedSleepDigest == nil,
                  transaction.mailboxDailyProjectionWork == nil, transaction.stepsRawAndDailyCoverage != true,
                  transaction.checkpoints.allSatisfy({ $0.receiverIdentity == owner.binding }) else {
                throw SequenceError.invalidManifest
            }
            var sawStaged = false
            for entry in transaction.entries {
                guard entry.receiverIdentity == owner.binding, published[entry.id] == nil,
                      entry.sequence == next, next < UInt64.max, Self.isSafeItemID(entry.id),
                      entry.id.hasPrefix(String(format: "%020llu-", next)),
                      entry.mailboxBinding == nil, entry.deliveryState == nil, entry.dailyProjectionGrant == nil else {
                    throw SequenceError.invalidManifest
                }
                // A crash can leave a renamed prefix followed by staged files.
                let staged = stagedPayloadURL(for: entry.id)
                let final = finalPayloadURL(for: entry.id)
                let isStaged = fileManager.fileExists(atPath: staged.path)
                let url = isStaged ? staged : final
                guard isStaged != fileManager.fileExists(atPath: final.path), !sawStaged || isStaged,
                      try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular else {
                    throw SequenceError.invalidManifest
                }
                if transaction.direct != nil { _ = try verifiedDirectBytes(url, entry: entry, transaction: transaction) }
                sawStaged = isStaged
                next += 1
            }
        }
        if manifest.entries.isEmpty, next == manifest.nextSequence { throw MissingObservationOrder() }
        // Validated FIFO sequences are unique, positive and below nextSequence.
        // A missing slot could be an earlier observation reservation.
        guard manifest.nextSequence == UInt64(manifest.entries.count) + 1,
              manifest.rawStepsTurn == nil, manifest.offeredDailyTurn == nil,
              manifest.dailyQuantityTurns?.isEmpty != false,
              manifest.mailboxDailyProjectionTurns?.isEmpty != false,
              manifest.entries.allSatisfy({ $0.receiverIdentity == owner.binding }) else {
            throw SequenceError.invalidManifest
        }
        return next
    }

    private func observationCheckpoint(
        for owner: ObservationOwner, manifest: SequenceManifest?, saved: ObservationCheckpoint?,
        freshInstallation: Bool = false
    ) throws -> ObservationCheckpoint {
        guard manifest?.observationOwner == nil || manifest?.observationOwner == owner,
              saved == nil || saved?.owner == owner else { throw SequenceError.invalidManifest }
        if var saved {
            guard !saved.detached, manifest?.observationNamespace == nil || manifest?.observationNamespace == saved.namespace else {
                throw SequenceError.invalidManifest
            }
            saved.nextSequence = max(saved.nextSequence, manifest?.nextSequence ?? 0)
            return saved
        }
        // Only an intact pre-migration FIFO can establish a checkpoint. Once
        // marked, losing the external file must never mint a replacement.
        guard let manifest, manifest.observationOwner == nil else { throw SequenceError.invalidManifest }
        var nextSequence = manifest.nextSequence
        if manifest.observationNamespace == nil {
            if !freshInstallation { nextSequence = try legacyNextSequence(manifest, owner: owner) }
            // A Direct Workout ACK can persist empty projection tables. Only
            // proven fresh enrollment may treat these as absent. Any key,
            // even one with no intervals, remains evidence of a prior order.
            func absent<Table: Collection>(_ table: Table?) -> Bool {
                guard let table else { return true }
                return freshInstallation && table.isEmpty
            }
            guard try absent(manifest.projectionIndex == nil ? manifest.projectionIntervals : projectionIntervals(in: manifest)),
                  absent(manifest.projectionRepairs),
                  absent(manifest.projectionHistory), absent(manifest.projectionCompleted)
            else { throw SequenceError.invalidManifest }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            guard absent(manifest.projectionProbes) else { throw SequenceError.invalidManifest }
            #endif
        }
        try validateLegacyOrder(manifest, owner: owner, namespace: manifest.observationNamespace)
        let namespace = manifest.observationNamespace ?? UUID().uuidString.lowercased()
        guard UUID(uuidString: namespace) != nil,
              manifest.observationNamespace == nil || manifest.nextSequence > 1 else { throw SequenceError.invalidManifest }
        return ObservationCheckpoint(owner: owner, namespace: namespace, nextSequence: nextSequence,
                                     issued: manifest.observationNamespace != nil)
    }

    @discardableResult
    private func checkpointForReset(_ owner: ObservationOwner) throws -> ObservationCheckpoint {
        guard destructiveRecoveryIsRequested else { throw FileOutboxClearIntentError.clearIntentRequired }
        // A corrupt FIFO can still be discarded if the independent checkpoint
        // proves the last reservation. Without either authority, stay closed.
        let manifest = try? loadManifest()
        let saved = try loadObservationCheckpoint()
        let checkpoint = try observationCheckpoint(for: owner, manifest: manifest, saved: saved)
        if saved != checkpoint { try saveObservationCheckpoint(checkpoint) }
        return checkpoint
    }

    public func prepareObservationReset(retaining owner: ObservationOwner) throws {
        try checkpointForReset(owner)
    }

    public func reserveDailyProjectionObservation(
        for owner: ObservationOwner? = nil, directTypes: [String] = []
    ) throws -> DailyProjectionObservationOrder {
        try requireUploadAdmission()
        var manifest = try reconciledManifest()
        if hasStagedSizeHold {
            guard let owner, !directTypes.isEmpty, !manifest.isMailbox,
                  let held = try stagedDirectTypes(for: owner.binding),
                  held.isDisjoint(with: directTypes) else { throw BatchSizeError.oversizedPendingUpload }
            try skipStagedSequences(in: &manifest)
        }
        let saved = try loadObservationCheckpoint()
        if let bound = owner ?? manifest.observationOwner ?? saved?.owner {
            #if !HEALTH_BRIDGE_MAILBOX_QA
            try ReceiverSettingsStore.requireEnrolledBinding(bound.binding)
            #endif
            guard let saved else { throw SequenceError.invalidManifest }
            var checkpoint = try observationCheckpoint(for: bound, manifest: manifest, saved: saved)
            guard checkpoint.nextSequence < UInt64.max else { throw SequenceError.exhausted }
            manifest.observationOwner = bound
            manifest.nextSequence = checkpoint.nextSequence
            manifest.observationNamespace = checkpoint.namespace
            // Publish the high-water mark first. A failed FIFO write may skip
            // an order but can never reissue one after restart or reset.
            checkpoint.nextSequence += 1
            checkpoint.issued = true
            try saveObservationCheckpoint(checkpoint)
        } else if manifest.observationNamespace == nil {
            // The unbound Core API cannot authorize adopting or replacing
            // an observation found in an older queued batch either.
            try validateLegacyOrder(manifest, owner: nil, namespace: nil)
        }
        guard manifest.nextSequence < UInt64.max else { throw SequenceError.exhausted }
        let namespace = manifest.observationNamespace ?? UUID().uuidString.lowercased()
        let order = DailyProjectionObservationOrder(namespace: namespace, sequence: manifest.nextSequence)
        manifest.observationNamespace = namespace
        manifest.nextSequence += 1
        try persistManifest(manifest)
        return order
    }

    public func beginClearIntent() throws {
        if clearIntentIsActive { return }
        guard try Self.mailboxArtifactReadiness(directory: directory, fileManager: fileManager) == .ready else {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        try Data("clear".utf8).write(to: clearIntentURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: clearIntentURL, fileManager: fileManager)
    }

    public func clearPendingWhileIntentIsActive() throws -> Int {
        guard clearIntentIsActive else {
            throw FileOutboxClearIntentError.clearIntentRequired
        }
        guard try Self.mailboxArtifactReadiness(directory: directory, fileManager: fileManager) == .ready else {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        let payloadURLs = try payloadFileURLs()
        for transaction in try loadEnqueueTransactions() {
            for entry in transaction.entries {
                try removeIfExists(stagedPayloadURL(for: entry.id))
            }
        }
        try removeIfExists(enqueueTransactionURL)
        if var manifest = try loadManifest(), !manifest.isMailbox,
           manifest.version == SequenceManifest.nutritionDirectVersion
            || manifest.entries.contains(where: { $0.directPayloadSHA256 != nil }) {
            let splitIDs = Set((manifest.nutritionSplits ?? []).flatMap {
                [$0.parentID, $0.supportedID, $0.remainderID]
            })
            manifest.entries.removeAll { $0.directPayloadSHA256 != nil || splitIDs.contains($0.id) }
            manifest.nutritionSplits = nil
            manifest.version = SequenceManifest.directOnlyVersion
            // Retire recovery intent before payload deletion. The clear marker
            // keeps admission closed if deletion is interrupted.
            try persistManifest(manifest)
        }
        for url in payloadURLs {
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
        _ = try reconciledManifest()
        return payloadURLs.count
    }

    public func finishClearIntent() throws {
        if fileManager.fileExists(atPath: clearIntentURL.path) {
            try fileManager.removeItem(at: clearIntentURL)
        }
    }

    public func clearPending() throws -> Int {
        try beginClearIntent()
        let count = try clearPendingWhileIntentIsActive()
        try finishClearIntent()
        return count
    }

    public func pendingCursorCheckpoint() throws -> FileOutboxCursorCheckpoint? {
        try pendingCursorCheckpoints().first
    }

    public func pendingCursorCheckpoints() throws -> [FileOutboxCursorCheckpoint] {
        try pendingProgressHolds(intersecting: []).cursorCheckpoints
    }

    public func hasPendingGenerationRetirements(
        _ retirements: [String: Int]
    ) throws -> Bool {
        guard !retirements.isEmpty else { return false }
        _ = try reconciledManifest()
        return try loadEnqueueTransactions().contains {
            guard let held = $0.finalizationRecord?.eligiblePendingGenerationRetirements else { return false }
            return retirements.allSatisfy { held[$0.key] == $0.value }
        }
    }

    public func hasPendingGenerationRetirement(
        typeCode: String,
        generation: Int
    ) throws -> Bool {
        guard !typeCode.isEmpty, generation > 0 else { return false }
        _ = try reconciledManifest()
        return try loadEnqueueTransactions().contains {
            $0.finalizationRecord?.eligiblePendingGenerationRetirements[typeCode] == generation
        }
    }

    public func pendingGenerationRetirementTypeCodes(
        intersecting typeCodes: Set<String>
    ) throws -> Set<String> {
        guard !typeCodes.isEmpty else { return [] }
        return try pendingProgressHolds(intersecting: typeCodes).generationRetirementTypeCodes
    }

    public func pendingProgressHolds(
        intersecting typeCodes: Set<String>,
        receiverIdentity: String? = nil
    ) throws -> FileOutboxPendingProgressHolds {
        _ = try reconciledManifest()
        var heldTypeCodes: Set<String> = []
        var pendingProjectionTypeCodes: Set<String> = []
        var cursorCheckpoints: [FileOutboxCursorCheckpoint] = []
        for transaction in try loadEnqueueTransactions() {
            let belongsToReceiver = receiverIdentity.map { identity in
                transaction.entries.contains { $0.receiverIdentity == identity }
            } ?? true
            for checkpoint in transaction.checkpoints
                where receiverIdentity.map({ checkpoint.receiverIdentity == $0 }) != false {
                cursorCheckpoints.append(checkpoint)
            }
            if belongsToReceiver,
               let retirements = transaction.finalizationRecord?.eligiblePendingGenerationRetirements {
                heldTypeCodes.formUnion(typeCodes.filter { retirements[$0] != nil })
            }
            if belongsToReceiver, case .projection(let turn) = transaction.mailboxDailyProjectionWork,
               typeCodes.contains(turn.typeCode) {
                pendingProjectionTypeCodes.insert(turn.typeCode)
            }
        }
        return FileOutboxPendingProgressHolds(
            generationRetirementTypeCodes: heldTypeCodes,
            cursorCheckpoints: cursorCheckpoints,
            pendingProjectionTypeCodes: pendingProjectionTypeCodes
        )
    }

    public func mailboxDailyProjectionTurn(
        typeCode: String, receiverIdentity: String, connectionGeneration: String
    ) throws -> MailboxDailyProjectionTurn? {
        try loadManifest()?.mailboxDailyProjectionTurns?.first {
            $0.typeCode == typeCode && $0.receiverIdentity == receiverIdentity
                && $0.connectionGeneration == connectionGeneration
        }
    }

    public func acknowledgeFinalizationRecord(
        _ record: FileOutboxFinalizationRecord
    ) throws {
        try acknowledgeFinalizationRecord(record, recovery: .immediate)
    }

    func acknowledgeFinalizationRecord(
        _ record: FileOutboxFinalizationRecord,
        recovery: FileOutboxFinalizationRecovery,
        finalizeProgress: ((FileOutboxFinalizationRecord) throws -> Void)? = nil
    ) throws {
        try requireUploadAdmission()
        var transactions = try loadEnqueueTransactions()
        guard let transactionIndex = transactions.firstIndex(where: {
            $0.finalizationRecord == record
        }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        guard try canFinalizeNutritionIndependentTransaction(transactionIndex, in: transactions) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        let transaction = transactions[transactionIndex]
        if transaction.direct != nil {
            guard finalizeProgress != nil, transaction.directAcknowledgedIDs == Set(record.itemIDs) else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
        }
        guard transaction.directSleepCleanupIntent == nil, !transaction.hasUncheckedDirectSleepAcknowledgment else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        guard var manifest = try loadManifest() else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        try Self.validate(manifest)
        let manifestEntries = Dictionary(
            uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) }
        )
        let directAcknowledgedIDs = transaction.directAcknowledgedIDs
        guard transaction.entries.allSatisfy({ entry in
            if manifest.nutritionSplits?.contains(where: { $0.parentID == entry.id }) == true {
                return nutritionCollectionAccepted(entry.id, in: manifest, includingVerifiedACK: true)
            }
            if directAcknowledgedIDs.contains(entry.id) {
                return true
            }
            guard let current = manifestEntries[entry.id],
                  Self.hasSameCollectionIdentity(current, entry),
                  !fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path)
            else {
                return false
            }
            return fileManager.fileExists(atPath: finalPayloadURL(for: entry.id).path)
                || current.deliveryState?.phase == .committedFinalized
        }) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        var manifestChanged = false
        var progressAlreadyFinalized = false
        let intent = transaction.projectionIntent
        guard transaction.entries.allSatisfy({ entry in
            let current = manifestEntries[entry.id]
            return entry.dailyProjectionIntent == intent && current?.dailyProjectionIntent == intent
                && (directAcknowledgedIDs.contains(entry.id) || current?.rawCheckpointBinding == entry.rawCheckpointBinding)
        }), intent == nil || directAcknowledgedIDs.isEmpty else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        if let work = transaction.mailboxDailyProjectionWork, directAcknowledgedIDs.isEmpty {
            guard let last = transaction.entries.last, let owner = manifestEntries[last.id]?.deliveryState?.ownership,
                  transaction.entries.allSatisfy({ entry in
                      guard let current = manifestEntries[entry.id] else { return false }
                      return entry.receiverIdentity == owner.receiverBindingID && current.deliveryState?.ownership == owner
                          && Self.hasAcceptedMailboxReceipt(current)
                  }) else { throw FileOutboxCursorCheckpointError.pendingCommit }
            let turns = manifest.mailboxDailyProjectionTurns ?? []
            switch work {
            case let .raw(typeCode, generation, connection):
                guard let checkpoint = transaction.cursorCheckpoint,
                      Self.rawProjectionLane(typeCode, checkpoint: checkpoint) == typeCode,
                      let accepted = manifestEntries[last.id], let receipt = accepted.deliveryState?.committedReceipt else {
                    throw FileOutboxCursorCheckpointError.checkpointMismatch
                }
                guard let binding = accepted.rawCheckpointBinding else {
                    let url = finalPayloadURL(for: last.id)
                    if accepted.deliveryState?.phase == .committedFinalized && !fileManager.fileExists(atPath: url.path) {
                        progressAlreadyFinalized = true
                    } else {
                        let payload = try MailboxRegularFileReader.read(url, maximumBytes: Int64(DeliveryProtocolV1.maxPayloadBytes))
                        let original = try Self.rawCheckpointBinding(for: payload, lane: typeCode, checkpoint: checkpoint)
                        guard original.payloadSHA256 == receipt.payloadSHA256 else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
                    }
                    break
                }
                guard binding.matches(checkpoint), binding.payloadSHA256 == receipt.payloadSHA256 else {
                    throw FileOutboxCursorCheckpointError.checkpointMismatch
                }
                guard connection == owner.receiverGeneration else { break }
                let next = MailboxDailyProjectionTurn(
                    typeCode: typeCode, observerGeneration: generation, receiverIdentity: owner.receiverBindingID,
                    connectionGeneration: connection, rawItemID: last.id
                )
                if turns.contains(next) {
                    let grant = manifestEntries[last.id]?.dailyProjectionGrant
                    guard grant?.sourceKey == checkpoint.sourceKey, grant?.cursorKind == checkpoint.cursorKind else {
                        throw FileOutboxCursorCheckpointError.checkpointMismatch
                    }
                } else {
                    var updated = turns
                    if let previous = updated.firstIndex(where: { $0.typeCode == typeCode && $0.receiverIdentity == next.receiverIdentity }) {
                        let previousID = updated.remove(at: previous).rawItemID
                        guard let index = manifest.entries.firstIndex(where: { $0.id == previousID }) else {
                            throw FileOutboxCursorCheckpointError.checkpointMismatch
                        }
                        manifest.entries[index].dailyProjectionGrant = nil
                    }
                    guard let index = manifest.entries.firstIndex(where: { $0.id == last.id }) else {
                        throw FileOutboxCursorCheckpointError.pendingCommit
                    }
                    manifest.entries[index].dailyProjectionGrant = DailyProjectionGrant(
                        typeCode: typeCode, observerGeneration: generation, sourceKey: checkpoint.sourceKey,
                        cursorKind: checkpoint.cursorKind, receipt: receipt
                    )
                    manifest.mailboxDailyProjectionTurns = updated + [next]
                    manifestChanged = true
                }
            case .projection(let turn):
                guard let intent, transaction.entries.count == 1,
                      owner.receiverBindingID == turn.receiverIdentity, owner.receiverGeneration == turn.connectionGeneration,
                      let index = manifest.entries.firstIndex(where: { $0.id == turn.rawItemID }),
                      let grant = manifest.entries[index].dailyProjectionGrant,
                      let receipt = manifestEntries[last.id]?.deliveryState?.committedReceipt else {
                    throw FileOutboxCursorCheckpointError.checkpointMismatch
                }
                let proof = DailyProjectionConsumption(
                    intent: intent, projectionItemID: last.id, projectionReceipt: receipt, rawReceipt: grant.receipt
                )
                if let consumed = grant.consumption {
                    guard consumed == proof else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
                    progressAlreadyFinalized = true
                } else {
                    guard turns.contains(turn) else { throw FileOutboxCursorCheckpointError.checkpointMismatch }
                    manifest.entries[index].dailyProjectionGrant?.consumption = proof
                    let remaining = turns.filter { $0 != turn }
                    manifest.mailboxDailyProjectionTurns = remaining.isEmpty ? nil : remaining
                    manifestChanged = true
                }
            }
        }
        if manifestChanged { try Self.validate(manifest) }
        if !progressAlreadyFinalized {
            guard finalizeProgress != nil || transaction.mailboxDailyProjectionWork == nil else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            try finalizeProgress?(record)
        }
        if manifestChanged { try persistManifest(manifest) }
        transactions.remove(at: transactionIndex)
        try persistEnqueueTransactions(transactions)
        switch recovery {
        case .deferred:
            break
        case .immediate:
            try recoverNutritionSplits()
        }
    }

    public func acknowledgeCursorCheckpoint(
        _ checkpoint: FileOutboxCursorCheckpoint
    ) throws {
        guard let record = try loadEnqueueTransactions().lazy
            .compactMap(\.finalizationRecord)
            .first(where: { $0.cursorCheckpoint == checkpoint }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        try acknowledgeFinalizationRecord(record)
    }

    // The unpublished group owns every sequence number, including a prefix
    // already renamed by an older writer. Never install it just to skip it.
    func skipStagedSequences(in manifest: inout SequenceManifest) throws {
        guard let last = oversizedEnqueue.values.max() else { return }
        guard last < UInt64.max else { throw SequenceError.exhausted }
        manifest.nextSequence = max(manifest.nextSequence, last + 1)
    }

    // Recovery already verifies a sealed ledger. For legacy groups require
    // an inventory for every member, and invalidate it if any file changes.
    func stagedKeys(for transaction: EnqueueTransaction) throws -> Set<String>? {
        guard transaction.directAcknowledgedIDs.isEmpty, transaction.mailboxDailyProjectionWork == nil,
              transaction.directSleepCleanupIntent == nil else { return nil }
        var keys = transaction.direct?.keys ?? []
        if transaction.direct == nil {
            for entry in transaction.entries {
                let staged = stagedPayloadURL(for: entry.id)
                let final = finalPayloadURL(for: entry.id)
                let isStaged = fileManager.fileExists(atPath: staged.path)
                guard isStaged != fileManager.fileExists(atPath: final.path) else { return nil }
                let url = isStaged ? staged : final
                let revision = try NutritionPayloadRevision(url)
                if let cached = stagedDependencies[entry.id], cached.revision == revision {
                    keys.formUnion(cached.keys)
                    continue
                }
                guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: url)),
                      let inventory = PreparedNutritionPayload.blockedKeys(batch),
                      try NutritionPayloadRevision(url) == revision else { return nil }
                if stagedDependencies.count >= 64 { stagedDependencies.removeAll() }
                stagedDependencies[entry.id] = (revision, inventory)
                keys.formUnion(inventory)
            }
        }
        for checkpoint in transaction.checkpoints { keys.insert("cursor:" + checkpoint.cursorKind) }
        for (type, _) in transaction.pendingGenerationRetirements ?? [:] { keys.insert("type:" + type) }
        return keys
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func hardenExistingPayloads() throws {
        for fileURL in try payloadFileURLs() {
            try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        }
    }

    var sequenceURL: URL {
        directory.appendingPathComponent(Self.sequenceFilename)
    }

    private var clearIntentURL: URL {
        directory.appendingPathComponent(Self.clearIntentFilename)
    }

    private var terminalResetRequestURL: URL {
        directory.appendingPathComponent(Self.terminalResetRequestFilename)
    }

    private var enqueueTransactionURL: URL {
        directory.appendingPathComponent(Self.enqueueTransactionFilename)
    }

    var mailboxEnvelopeIntentURL: URL {
        directory.appendingPathComponent(Self.mailboxEnvelopeIntentFilename)
    }

    func stagedPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("staged")
    }

    func finalPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("json")
    }

    public func requireUploadAdmission() throws {
        if destructiveRecoveryIsRequested {
            throw FileOutboxClearIntentError.clearInProgress
        }
        if requiresLegacyDirectDrain { throw FileOutboxCompatibilityError.unverifiedDirectLedger }
    }

    func payloadFileURLs() throws -> [URL] {
        try fileManager
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    func payloadID(for fileURL: URL) -> String {
        fileURL.deletingPathExtension().lastPathComponent
    }

    func persistEnqueueTransactions(
        _ transactions: [EnqueueTransaction],
        onPublished: () -> Void = {}
    ) throws {
        guard !transactions.isEmpty else {
            try removeIfExists(enqueueTransactionURL)
            return
        }
        try validateEnqueueTransactions(transactions)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let journal = EnqueueTransactionJournal(
            version: EnqueueTransactionJournal.currentVersion,
            transactions: transactions
        )
        try encoder.encode(journal).write(
            to: enqueueTransactionURL,
            options: [.atomic]
        )
        onPublished()
        try Self.applySensitiveFileAttributes(
            to: enqueueTransactionURL,
            fileManager: fileManager
        )
    }

    func loadEnqueueTransactions() throws -> [EnqueueTransaction] {
        guard fileManager.fileExists(atPath: enqueueTransactionURL.path) else {
            return []
        }
        let bytes = try Data(contentsOf: enqueueTransactionURL)
        if let decodedJournal, decodedJournal.bytes == bytes { return decodedJournal.transactions }
        let transactions = try Self.decodeEnqueueTransactions(bytes)
        if transactions.contains(where: { $0.version == EnqueueTransaction.legacyDirectVersion && $0.direct != nil }) {
            throw FileOutboxCompatibilityError.unverifiedDirectLedger
        }
        try validateEnqueueTransactions(transactions)
        decodedJournal = (bytes, transactions)
        return transactions
    }

    static func decodeEnqueueTransactions(at url: URL) throws -> [EnqueueTransaction] {
        try decodeEnqueueTransactions(Data(contentsOf: url))
    }

    private static func decodeEnqueueTransactions(_ data: Data) throws -> [EnqueueTransaction] {
        let decoder = JSONDecoder()
        if let journal = try? decoder.decode(EnqueueTransactionJournal.self, from: data) {
            guard journal.version == EnqueueTransactionJournal.currentVersion else {
                throw SequenceError.invalidManifest
            }
            return journal.transactions
        }
        return [try decoder.decode(EnqueueTransaction.self, from: data)]
    }

    func removeIfExists(_ fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    struct UploadRevision: Equatable, Sendable {
        let directory: NutritionPayloadRevision
        let manifest: NutritionPayloadRevision?
        let journal: NutritionPayloadRevision?
    }

    func uploadRevision() throws -> UploadRevision {
        try requireUploadAdmission()
        return try UploadRevision(
            directory: NutritionPayloadRevision(directory),
            manifest: fileManager.fileExists(atPath: sequenceURL.path) ? NutritionPayloadRevision(sequenceURL) : nil,
            journal: fileManager.fileExists(atPath: enqueueTransactionURL.path) ? NutritionPayloadRevision(enqueueTransactionURL) : nil
        )
    }

    static let indexPrefix = ".projection-intervals-"

    func projectionIntervals(in manifest: SequenceManifest) throws -> [String: ProjectionInterval] {
        guard let digest = manifest.projectionIndex else { return manifest.projectionIntervals ?? [:] }
        let url = directory.appendingPathComponent(Self.indexPrefix + digest)
        let bytes = try Data(contentsOf: url)
        guard Self.sha256(bytes) == digest else { throw SequenceError.invalidManifest }
        let intervals = try JSONDecoder().decode([String: ProjectionInterval].self, from: bytes)
        // Only a verified generation can supersede other indexed files.
        try retireProjectionIndexes(except: digest)
        return intervals
    }

    func publishProjectionIndex(
        _ intervals: [String: ProjectionInterval], in manifest: inout SequenceManifest
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(intervals)
        let digest = Self.sha256(bytes)
        let url = directory.appendingPathComponent(Self.indexPrefix + digest)
        try ProtectedSidecar.replace(url, with: bytes, fileManager: fileManager)
        manifest.projectionIntervals = nil
        manifest.projectionIndex = digest
        manifest.projectionIndexSeal = Self.sha256(Data(digest.utf8))
        try persistManifest(manifest)
        try retireProjectionIndexes(except: digest)
    }

    // A crash on either side of the FIFO rename can leave an unreferenced
    // generation. Only the authoritative FIFO determines which one survives.
    private func retireProjectionIndexes(except current: String?) throws {
        let names = try fileManager.contentsOfDirectory(atPath: directory.path)
        if let current, !names.contains(Self.indexPrefix + current) { throw SequenceError.invalidManifest }
        var synced = false
        for name in names where name.hasPrefix(Self.indexPrefix) {
            let url = directory.appendingPathComponent(name)
            let basename = url.deletingPathExtension().lastPathComponent
            let digest = String(basename.dropFirst(Self.indexPrefix.count))
            guard Self.isSHA256(digest) else { continue }
            if url.pathExtension == "pending-write" || (url.pathExtension.isEmpty && digest != current) {
                // Also cover reopening after a failed directory sync.
                if !synced {
                    try ProtectedSidecar.syncDirectory(directory)
                    synced = true
                }
                try fileManager.removeItem(at: url)
            }
        }
    }

    func loadManifest() throws -> SequenceManifest? {
        guard fileManager.fileExists(atPath: sequenceURL.path) else {
            verifiedManifest = nil
            // Never mistake a lost order file for first launch and retire its history.
            if try fileManager.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasPrefix(Self.indexPrefix) }) {
                throw SequenceError.invalidManifest
            }
            return nil
        }
        var revision = try NutritionPayloadRevision(sequenceURL)
        if let verifiedManifest, verifiedManifest.revision == revision { return verifiedManifest.value }
        let bytes = try Data(contentsOf: sequenceURL)
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        observeManifestRead?(bytes.count)
        #endif
        var manifest = try JSONDecoder().decode(SequenceManifest.self, from: bytes)
        try Self.validate(manifest)
        let current = try NutritionPayloadRevision(sequenceURL)
        if current != revision {
            // Darwin can update only ctime just after a synced rename. Accept
            // that change only after a second identical read under a stable
            // revision. Replacements and content changes still cancel.
            guard current.device == revision.device, current.inode == revision.inode,
                  current.modifiedSeconds == revision.modifiedSeconds,
                  current.modifiedNanoseconds == revision.modifiedNanoseconds,
                  current.size == revision.size else { throw CancellationError() }
            let reread = try Data(contentsOf: sequenceURL)
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            observeManifestRead?(reread.count)
            #endif
            guard reread == bytes, try NutritionPayloadRevision(sequenceURL) == current else { throw CancellationError() }
            revision = current
        }
        if manifest.projectionIndexSeal == nil, manifest.projectionIntervals == nil,
           try fileManager.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasPrefix(Self.indexPrefix) }) {
            throw SequenceError.invalidManifest
        }
        if let intervals = manifest.projectionIntervals, !destructiveRecoveryIsRequested {
            try publishProjectionIndex(intervals, in: &manifest)
            return manifest
        }
        try Self.applySensitiveFileAttributes(to: sequenceURL, fileManager: fileManager)
        verifiedManifest = (revision, manifest)
        return manifest
    }

    func persistManifest(
        _ manifest: SequenceManifest, onAtomicWrite: () -> Void = {}
    ) throws {
        try Self.validate(manifest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(manifest)
        // Preserve the existing visibility callback even on a directory sync
        // failure. Do not retire prior generations until the rename is durable.
        try ProtectedSidecar.replace(sequenceURL, with: bytes, fileManager: fileManager,
                                     completeProtection: false, onRename: onAtomicWrite)
        // Keep post-publication verification in the enqueue transaction. A
        // protection failure here must still surface even if a later flush succeeds.
        try Self.applySensitiveFileAttributes(to: sequenceURL, fileManager: fileManager)
        decodedManifest = (bytes, manifest)
    }

    static func validate(_ manifest: SequenceManifest) throws {
        let ids = manifest.entries.map(\.id)
        let sequences = manifest.entries.map(\.sequence)
        let mailboxBindings = manifest.entries.compactMap(\.mailboxBinding)
        let deliveryStates = manifest.entries.compactMap(\.deliveryState)
        guard manifest.validIndexReference,
              (1 ... SequenceManifest.nutritionMailboxVersion).contains(manifest.version),
              manifest.nextSequence > 0,
              ids.allSatisfy(isSafeItemID),
              Set(ids).count == ids.count,
              Set(sequences).count == sequences.count,
              sequences.allSatisfy({ $0 > 0 }),
              (sequences.max().map { manifest.nextSequence > $0 } ?? true),
              (manifest.isMailbox
                  ? !mailboxBindings.isEmpty || !deliveryStates.isEmpty
                  : mailboxBindings.isEmpty && deliveryStates.isEmpty),
              manifest.entries.allSatisfy({ entry in
                  let bindingIsValid = entry.mailboxBinding.map { binding in
                      isSHA256(binding.payloadSHA256)
                      && isSHA256(binding.envelopeSHA256)
                      && binding.envelopeFilename == "\(entry.id).hbe"
                  } ?? true
                  return bindingIsValid && deliveryStateIsValid(for: entry)
              }) else {
            throw SequenceError.invalidManifest
        }
        try validateDailyProjectionTurns(in: manifest)
        let splits = manifest.nutritionSplits ?? []
        let parentIDs = Set(splits.map(\.parentID))
        let childIDs = splits.flatMap { [$0.supportedID, $0.remainderID] }
        guard splits.isEmpty || manifest.version >= SequenceManifest.nutritionDirectVersion,
              parentIDs.count == splits.count,
              Set(childIDs).count == childIDs.count,
              parentIDs.isDisjoint(with: childIDs) else {
            throw FileOutboxNutritionError.invalidSplit
        }
        for split in splits {
            let parent = manifest.entries.first { $0.id == split.parentID }
            guard isSafeItemID(split.parentID), !split.receiverIdentity.isEmpty,
                  isSHA256(split.parentSHA256), isSHA256(split.supportedSHA256),
                  isSHA256(split.remainderSHA256),
                  split.retiringParent ? split.completed : parent?.receiverIdentity == split.receiverIdentity,
                  parent?.directPayloadSHA256 == nil, parent?.mailboxBinding == nil,
                  parent?.deliveryState == nil || parent?.deliveryState?.phase == .collected,
                  (split.supportedPayload == nil) == (split.remainderPayload == nil),
                  split.supportedPayload == nil || (!split.supportedAccepted && !split.remainderAccepted),
                  split.cursors.allSatisfy({ !$0.sourceKey.isEmpty && !$0.cursorKind.isEmpty }) else {
                throw FileOutboxNutritionError.invalidSplit
            }
            for (id, digest, accepted) in [
                (split.supportedID, split.supportedSHA256, split.supportedAccepted),
                (split.remainderID, split.remainderSHA256, split.remainderAccepted),
            ] {
                let child = manifest.entries.first { $0.id == id }
                guard isSafeItemID(id), child?.directPayloadSHA256 == nil,
                      child?.receiverIdentity == split.receiverIdentity || (accepted && child == nil),
                      child?.mailboxBinding?.payloadSHA256 == nil || child?.mailboxBinding?.payloadSHA256 == digest else {
                    throw FileOutboxNutritionError.invalidSplit
                }
            }
        }
    }

    static func legacyReceiverIdentity(
        receiverURLString: String,
        bearerToken: String
    ) -> String {
        let material = Data("\(receiverURLString)\u{0}\(bearerToken)".utf8)
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
        let existingResourceValues = try url.resourceValues(
            forKeys: [.isExcludedFromBackupKey]
        )
        if existingResourceValues.isExcludedFromBackup != true {
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var mutableURL = url
            try mutableURL.setResourceValues(resourceValues)
        }

        #if os(iOS)
        let existingAttributes = try fileManager.attributesOfItem(atPath: url.path)
        if existingAttributes[.protectionKey] as? FileProtectionType
            != .completeUntilFirstUserAuthentication {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        }
        #endif
    }
}
