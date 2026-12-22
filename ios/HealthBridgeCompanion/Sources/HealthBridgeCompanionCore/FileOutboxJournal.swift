import Foundation

extension FileOutbox {
    private struct ManifestVersion: Decodable {
        let version: Int
        let hasDetachedIndex: Bool

        private enum CodingKeys: String, CodingKey { case version, projectionIndex, projectionIndexSeal }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            version = try fields.decode(Int.self, forKey: .version)
            // A damaged reference must not mask a Mailbox version hold.
            hasDetachedIndex = fields.contains(.projectionIndex) || (fields.contains(.projectionIndexSeal)
                && (try? fields.decode(String.self, forKey: .projectionIndexSeal)) != SequenceManifest.noIndex)
        }
    }

    private struct OrphanPayload {
        let id: String
        let modificationDate: Date
    }

    public func enqueue(
        _ payload: Data,
        receiverIdentity: String
    ) throws -> FileOutboxItem {
        guard let item = try enqueueSequence([payload], receiverIdentity: receiverIdentity).first else {
            throw SequenceError.invalidManifest
        }
        return item
    }

    public func enqueueSequence(
        _ payloads: [Data],
        receiverIdentity: String,
        cursorCheckpoint: FileOutboxCursorCheckpoint? = nil,
        pendingGenerationRetirements: [String: Int] = [:],
        stepsRawAndDailyCoverage: Bool? = nil,
        mailboxDailyProjectionWork: MailboxDailyProjectionWork? = nil,
        direct: DirectUploadLedger? = nil
    ) throws -> [FileOutboxItem] {
        guard !payloads.isEmpty else { return [] }
        let prepared = try prepareEnqueueTransaction(
            payloads,
            receiverIdentity: receiverIdentity,
            cursorCheckpoint: cursorCheckpoint,
            pendingGenerationRetirements: pendingGenerationRetirements,
            stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
            mailboxDailyProjectionWork: mailboxDailyProjectionWork,
            direct: direct,
            stagedPayloadCount: payloads.count
        )
        let items = try commitEnqueueTransaction(
            prepared.transaction,
            manifest: prepared.manifest
        )
        #if !HEALTH_BRIDGE_MAILBOX_QA
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        observeSeal?()
        #endif
        noteDiagnosticEnqueue(items, complete: true, types: direct?.types ?? [])
        #endif
        return items
    }

    func stageEnqueueSequenceForTesting(
        _ payloads: [Data],
        receiverIdentity: String,
        stagedPayloadCount: Int
    ) throws {
        _ = try prepareEnqueueTransaction(
            payloads,
            receiverIdentity: receiverIdentity,
            cursorCheckpoint: nil,
            pendingGenerationRetirements: [:],
            stagedPayloadCount: stagedPayloadCount
        )
    }

    public func enqueueIfAbsent(
        _ payload: Data,
        receiverIdentity: String,
        pendingGenerationRetirements: [String: Int] = [:],
        direct: DirectUploadLedger? = nil
    ) throws -> FileOutboxEnqueueResult {
        try requireUploadAdmission()
        try BatchPayloadLimit.check([payload], mailbox: false)
        for item in try pendingItems() {
            guard item.receiverIdentity == receiverIdentity else { continue }
            if try Data(contentsOf: item.fileURL) == payload {
                return FileOutboxEnqueueResult(item: item, wasInserted: false)
            }
        }
        if direct != nil || !pendingGenerationRetirements.isEmpty {
            guard let item = try enqueueSequence(
                [payload],
                receiverIdentity: receiverIdentity,
                pendingGenerationRetirements: pendingGenerationRetirements, direct: direct
            ).first else {
                throw SequenceError.invalidManifest
            }
            return FileOutboxEnqueueResult(item: item, wasInserted: true)
        }
        return FileOutboxEnqueueResult(
            item: try enqueue(payload, receiverIdentity: receiverIdentity),
            wasInserted: true
        )
    }

    @discardableResult
    public func migrateLegacyHashedReceiverIdentities(
        currentReceiverURLString: String?,
        currentBearerToken: String?,
        currentBindingID: String?
    ) throws -> Int {
        var manifest = try reconciledManifest()
        let expectedLegacyIdentity: String?
        if let currentReceiverURLString,
           let currentBearerToken,
           !currentBearerToken.isEmpty,
           let currentBindingID,
           !currentBindingID.isEmpty {
            expectedLegacyIdentity = Self.legacyReceiverIdentity(
                receiverURLString: currentReceiverURLString,
                bearerToken: currentBearerToken
            )
        } else {
            expectedLegacyIdentity = nil
        }
        guard expectedLegacyIdentity != nil else {
            return 0
        }
        var migratedCount = 0
        for index in manifest.entries.indices {
            guard let identity = manifest.entries[index].receiverIdentity,
                  Self.isLegacyHashedReceiverIdentity(identity) else {
                continue
            }
            manifest.entries[index].receiverIdentity = identity == expectedLegacyIdentity
                ? currentBindingID
                : nil
            migratedCount += 1
        }
        if migratedCount > 0 {
            try persistManifest(manifest)
        }
        return migratedCount
    }

    public func downgradeReadiness() throws -> FileOutboxDowngradeReadiness {
        try Self.downgradeReadiness(directory: directory, fileManager: fileManager)
    }

    public static func downgradeReadiness(
        directory: URL,
        fileManager: FileManager = .default
    ) throws -> FileOutboxDowngradeReadiness {
        let readiness = try mailboxArtifactReadiness(directory: directory, fileManager: fileManager, forDowngrade: true)
        guard readiness == .ready else { return readiness }
        let journalURL = directory.appendingPathComponent(enqueueTransactionFilename)
        guard fileManager.fileExists(atPath: journalURL.path) else { return .ready }
        let transactions = try decodeEnqueueTransactions(at: journalURL)
        if transactions.contains(where: { $0.mailboxDailyProjectionWork != nil }) {
            return .hold(.finalizationIntent)
        }
        // A legacy reader could release an unchecked Sleep ACK even with a readable cursor.
        if transactions.contains(where: { $0.directSleepCleanupIntent != nil || $0.hasUncheckedDirectSleepAcknowledgment }) {
            return .hold(.finalizationIntent)
        }
        if transactions.contains(where: { $0.direct != nil }) {
            return .hold(.incompatibleEnqueueJournal)
        }
        // V3 rejects ACKs without a cursor or retirement.
        if transactions.contains(where: {
            !$0.directAcknowledgedIDs.isEmpty && $0.cursorCheckpoint == nil
                && $0.pendingGenerationRetirements?.isEmpty != false
        }) {
            return .hold(.incompatibleEnqueueJournal)
        }
        return .ready
    }

    static func mailboxArtifactReadiness(
        directory: URL,
        fileManager: FileManager,
        forDowngrade: Bool = false
    ) throws -> FileOutboxDowngradeReadiness {
        let manifestURL = directory.appendingPathComponent(sequenceFilename)
        if fileManager.fileExists(atPath: manifestURL.path) {
            let header = try? JSONDecoder().decode(
                ManifestVersion.self,
                from: Data(contentsOf: manifestURL)
            )
            if let header, header.version >= SequenceManifest.mailboxVersion,
               header.version != SequenceManifest.nutritionDirectVersion {
                return .hold(.v4Manifest)
            }
            // A legacy v3 writer would silently discard the index reference.
            if forDowngrade, header?.hasDetachedIndex == true {
                return .hold(.projectionIndex)
            }
        }
        if fileManager.fileExists(
            atPath: directory.appendingPathComponent(mailboxEnvelopeIntentFilename).path
        ) {
            return .hold(.finalizationIntent)
        }
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        if forDowngrade, children.contains(where: { $0.lastPathComponent.hasPrefix(indexPrefix) }) {
            return .hold(.projectionIndex)
        }
        if children.contains(where: { isEnvelopeArtifact($0) }) {
            return .hold(.envelopeArtifact)
        }
        return .ready
    }

    public static func assertReadableByLegacyV3Reader(
        directory: URL,
        fileManager: FileManager = .default
    ) throws {
        let manifestURL = directory.appendingPathComponent(sequenceFilename)
        if fileManager.fileExists(atPath: manifestURL.path) {
            guard let header = try? JSONDecoder().decode(
                ManifestVersion.self,
                from: Data(contentsOf: manifestURL)
            ), header.version <= SequenceManifest.directOnlyVersion else {
                throw FileOutboxMailboxError.legacyReaderCannotOpen
            }
        }
        guard try downgradeReadiness(directory: directory, fileManager: fileManager) == .ready else {
            throw FileOutboxMailboxError.legacyReaderCannotOpen
        }
    }

    private func prepareEnqueueTransaction(
        _ payloads: [Data],
        receiverIdentity: String,
        cursorCheckpoint: FileOutboxCursorCheckpoint?,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        mailboxDailyProjectionWork: MailboxDailyProjectionWork? = nil,
        direct: DirectUploadLedger? = nil,
        stagedPayloadCount: Int
    ) throws -> (transaction: EnqueueTransaction, manifest: SequenceManifest) {
        try requireUploadAdmission()
        #if !HEALTH_BRIDGE_MAILBOX_QA
        try ReceiverSettingsStore.requireEnrolledBinding(receiverIdentity)
        #endif
        try BatchPayloadLimit.check(payloads, mailbox: mailboxDailyProjectionWork != nil)
        guard (0 ... payloads.count).contains(stagedPayloadCount) else {
            throw SequenceError.invalidManifest
        }
        var manifest = try reconciledManifest()
        var transactions = try loadEnqueueTransactions()
        if hasStagedSizeHold {
            guard let direct, !manifest.isMailbox, mailboxDailyProjectionWork == nil,
                  let held = try stagedBlockers(in: transactions, binding: receiverIdentity),
                  held.isDisjoint(with: direct.keys),
                  pendingGenerationRetirements.keys.allSatisfy({ !held.contains("type:" + $0) }) else {
                throw BatchSizeError.oversizedPendingUpload
            }
            try skipStagedSequences(in: &manifest)
        }
        guard pendingGenerationRetirements.allSatisfy({
            !$0.key.isEmpty && $0.value > 0
        }) else {
            throw SequenceError.invalidManifest
        }
        let projectionIntent: DailyProjectionIntent?
        var rawBinding: RawCheckpointBinding?
        var work = mailboxDailyProjectionWork
        switch work {
        case let .raw(type, generation, connection):
            guard let checkpoint = cursorCheckpoint, let lane = Self.rawProjectionLane(type, checkpoint: checkpoint),
                  let payload = payloads.last else { throw SequenceError.invalidManifest }
            rawBinding = try Self.rawCheckpointBinding(for: payload, lane: lane, checkpoint: checkpoint)
            work = .raw(typeCode: lane, observerGeneration: generation, connectionGeneration: connection)
            projectionIntent = nil
        case .projection(let turn):
            guard payloads.count == 1, let payload = payloads.first, manifest.mailboxDailyProjectionTurns?.contains(turn) == true,
                  !transactions.contains(where: { $0.projectionIntent?.turn == turn || $0.canReplace(turn, in: manifest) }) else {
                throw FileOutboxCursorCheckpointError.checkpointMismatch
            }
            let intent = DailyProjectionIntent(turn: turn, cursorCheckpoint: cursorCheckpoint, retirements: pendingGenerationRetirements)
            try intent.validatePayload(payload)
            projectionIntent = intent
        case nil:
            projectionIntent = nil
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        try direct?.validate(payloads: payloads)
        #else
        guard direct == nil else { throw SequenceError.invalidManifest }
        #endif
        var entries: [SequenceEntry] = []
        for index in payloads.indices {
            let sequence = manifest.nextSequence
            guard sequence < UInt64.max else { throw SequenceError.exhausted }
            let id = String(
                format: "%020llu-%@",
                sequence,
                UUID().uuidString.lowercased()
            )
            entries.append(
                SequenceEntry(
                    sequence: sequence,
                    id: id,
                    receiverIdentity: receiverIdentity,
                    mailboxBinding: nil,
                    deliveryState: nil,
                    nutritionOrderingVersion: 1,
                    directPayloadSHA256: direct == nil ? nil : Self.sha256(payloads[index]),
                    dailyProjectionIntent: projectionIntent,
                    rawCheckpointBinding: index == payloads.count - 1 ? rawBinding : nil
                )
            )
            manifest.nextSequence = sequence + 1
        }
        var transaction = EnqueueTransaction(
            version: direct == nil ? EnqueueTransaction.currentVersion : EnqueueTransaction.directVersion,
            direct: direct,
            entries: entries,
            cursorCheckpoint: cursorCheckpoint,
            pendingGenerationRetirements: pendingGenerationRetirements.isEmpty
                ? nil
                : pendingGenerationRetirements,
            stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
            mailboxDailyProjectionWork: work,
            directAcknowledgedItemIDs: nil
        )
        transaction.integritySHA256 = try transaction.integrityDigest()
        transactions.append(transaction)
        try persistEnqueueTransactions(transactions)
        for (entry, payload) in zip(entries, payloads).prefix(stagedPayloadCount) {
            let stagedURL = stagedPayloadURL(for: entry.id)
            try payload.write(to: stagedURL, options: [.atomic])
            try Self.applySensitiveFileAttributes(
                to: stagedURL,
                fileManager: fileManager
            )
        }
        return (transaction, manifest)
    }

    private func commitEnqueueTransaction(
        _ transaction: EnqueueTransaction,
        manifest initialManifest: SequenceManifest
    ) throws -> [FileOutboxItem] {
        guard transaction.supportedVersion,
              !transaction.entries.isEmpty else {
            throw SequenceError.invalidManifest
        }
        var manifest = initialManifest
        var knownIDs = Set(manifest.entries.map(\.id))
        let directAcknowledgedIDs = transaction.directAcknowledgedIDs
        for entry in transaction.entries {
            guard entry.sequence < UInt64.max else {
                throw SequenceError.exhausted
            }
            manifest.nextSequence = max(manifest.nextSequence, entry.sequence + 1)
            if directAcknowledgedIDs.contains(entry.id) {
                try removeIfExists(stagedPayloadURL(for: entry.id))
                try removeIfExists(finalPayloadURL(for: entry.id))
                manifest.entries.removeAll { $0.id == entry.id }
                knownIDs.remove(entry.id)
                continue
            }
            let stagedURL = stagedPayloadURL(for: entry.id)
            let finalURL = finalPayloadURL(for: entry.id)
            let existing = manifest.entries.first { $0.id == entry.id }
            if fileManager.fileExists(atPath: stagedURL.path) {
                try publishStagedPayload(entryID: entry.id, stagedURL: stagedURL, finalURL: finalURL)
            }
            guard fileManager.fileExists(atPath: finalURL.path)
                || existing?.deliveryState?.phase == .committedFinalized else {
                throw SequenceError.invalidManifest
            }
            if fileManager.fileExists(atPath: finalURL.path) {
                try Self.applySensitiveFileAttributes(
                    to: finalURL,
                    fileManager: fileManager
                )
            }
            if knownIDs.insert(entry.id).inserted {
                manifest.entries.append(entry)
            }
        }
        try persistManifest(manifest)
        if transaction.finalizationRecord == nil {
            try removeEnqueueTransaction(transaction)
        }
        return transaction.entries
            .filter { !directAcknowledgedIDs.contains($0.id) }
            .map { entry in
            FileOutboxItem(
                id: entry.id,
                fileURL: finalPayloadURL(for: entry.id),
                receiverIdentity: entry.receiverIdentity,
                mailboxBinding: entry.mailboxBinding,
                deliveryState: entry.deliveryState
            )
        }
    }

    private func publishStagedPayload(entryID: String, stagedURL: URL, finalURL: URL) throws {
        try Self.applySensitiveFileAttributes(to: stagedURL, fileManager: fileManager)
        if fileManager.fileExists(atPath: finalURL.path) {
            let conflictURL = directory.appendingPathComponent(
                ".recovery-conflict-\(entryID)-\(UUID().uuidString.lowercased())"
            )
            try fileManager.moveItem(at: finalURL, to: conflictURL)
        }
        try fileManager.moveItem(at: stagedURL, to: finalURL)
    }

    func validateEnqueueTransactions(
        _ transactions: [EnqueueTransaction]
    ) throws {
        guard !transactions.isEmpty else {
            throw SequenceError.invalidManifest
        }
        var allEntryIDs: Set<String> = []
        var allSequences: Set<UInt64> = []
        var previousLastSequence: UInt64?
        for transaction in transactions {
            let entryIDs = Set(transaction.entries.map(\.id))
            let sequences = Set(transaction.entries.map(\.sequence))
            let acknowledgedIDs = transaction.directAcknowledgedIDs
            if transaction.entries.contains(where: { $0.rawCheckpointBinding != nil }) {
                guard case .raw = transaction.mailboxDailyProjectionWork, let checkpoint = transaction.cursorCheckpoint,
                      transaction.entries.dropLast().allSatisfy({ $0.rawCheckpointBinding == nil }),
                      transaction.entries.last?.rawCheckpointBinding?.matches(checkpoint) == true else {
                    throw SequenceError.invalidManifest
                }
            }
            guard transaction.entries.allSatisfy({ $0.dailyProjectionIntent == transaction.projectionIntent }) else {
                throw SequenceError.invalidManifest
            }
            switch transaction.mailboxDailyProjectionWork {
            case let .raw(typeCode, generation, connection):
                guard Self.isSafeTurnIdentifier(typeCode), generation > 0, Self.isSafeTurnIdentifier(connection),
                      let checkpoint = transaction.cursorCheckpoint,
                      Self.rawProjectionLane(typeCode, checkpoint: checkpoint) == typeCode,
                      Self.isSafeTurnIdentifier(checkpoint.receiverIdentity),
                      transaction.entries.allSatisfy({ $0.receiverIdentity == checkpoint.receiverIdentity }),
                      transaction.pendingGenerationRetirements?.isEmpty != false else {
                    throw SequenceError.invalidManifest
                }
            case .projection(let turn):
                guard transaction.projectionIntent?.hasValidProgress == true, transaction.entries.count == 1, acknowledgedIDs.isEmpty,
                      Self.isSafeItemID(turn.rawItemID), turn.observerGeneration > 0,
                      Self.isSafeTurnIdentifier(turn.receiverIdentity),
                      Self.isSafeTurnIdentifier(turn.typeCode), Self.isSafeTurnIdentifier(turn.connectionGeneration),
                      transaction.entries.allSatisfy({ $0.receiverIdentity == turn.receiverIdentity }) else {
                    throw SequenceError.invalidManifest
                }
            case nil:
                break
            }
            if let intent = transaction.directSleepCleanupIntent {
                // An intent owns one unchecked ACK, not the status of its siblings.
                guard !intent.journalID.isEmpty, !intent.receiverBindingID.isEmpty, !intent.receiverGeneration.isEmpty,
                      transaction.uncheckedDirectAcknowledgmentIDs.contains(intent.itemID),
                      transaction.entries.allSatisfy({ $0.receiverIdentity == intent.receiverBindingID }),
                      transaction.cursorCheckpoint.map({ $0.receiverIdentity == intent.receiverBindingID }) != false else {
                    throw SequenceError.invalidManifest
                }
            }
            if transaction.direct == nil, transaction.cursorCheckpoint == nil,
               transaction.pendingGenerationRetirements?.isEmpty != false,
               !acknowledgedIDs.isEmpty {
                guard transaction.entries.count == 1, acknowledgedIDs == entryIDs else {
                    throw SequenceError.invalidManifest
                }
            }
            if let digest = transaction.invalidatedSleepDigest {
                guard Self.isSHA256(digest), transaction.permitsSleepInvalidation else { throw SequenceError.invalidManifest }
            }
            if transaction.direct == nil {
                guard transaction.integritySHA256 == nil,
                      transaction.entries.allSatisfy({ $0.directPayloadSHA256 == nil }) else {
                    throw SequenceError.invalidManifest
                }
            }
            if let ledger = transaction.direct {
                guard try transaction.integritySHA256 == transaction.integrityDigest(),
                      transaction.entries.allSatisfy({ $0.directPayloadSHA256.map(Self.isSHA256) == true }),
                      !ledger.connection.isEmpty, !ledger.members.isEmpty,
                      let binding = transaction.entries.first?.receiverIdentity,
                      transaction.entries.allSatisfy({ $0.receiverIdentity == binding && $0.mailboxBinding == nil && $0.deliveryState == nil }),
                      transaction.mailboxDailyProjectionWork == nil,
                      ledger.members.allSatisfy({ !$0.type.isEmpty && ledger.keys.contains("type:" + $0.type) }),
                      ledger.checkpoints.first == transaction.cursorCheckpoint,
                      ledger.checkpoints.count <= 1 || (transaction.entries.count == 1 && ledger.checkpoints.allSatisfy {
                          $0.coreLaneUploadProof == nil && $0.workoutHistoryStart == nil
                      }),
                      Set(ledger.checkpoints.map(\.cursorKind)).count == ledger.checkpoints.count,
                      ledger.checkpoints.allSatisfy({ $0.receiverIdentity == binding && ledger.keys.contains("cursor:" + $0.cursorKind) }),
                      transaction.pendingGenerationRetirements?.allSatisfy({ type, generation in
                          ledger.members.contains { $0.type == type && $0.generation == generation }
                      }) != false else { throw SequenceError.invalidManifest }
            }
            guard transaction.supportedVersion,
                  !transaction.entries.isEmpty,
                  entryIDs.count == transaction.entries.count,
                  sequences.count == transaction.entries.count,
                  acknowledgedIDs.isSubset(of: entryIDs),
                  Set(transaction.directSleepCheckedItemIDs ?? []).isSubset(of: acknowledgedIDs),
                  transaction.pendingGenerationRetirements?.allSatisfy({
                      !$0.key.isEmpty && $0.value > 0
                  }) != false,
                  acknowledgedIDs.isEmpty || transaction.finalizationRecord != nil,
                  allEntryIDs.isDisjoint(with: entryIDs),
                  allSequences.isDisjoint(with: sequences),
                  transaction.entries.map(\.sequence) == transaction.entries.map(\.sequence).sorted(),
                  previousLastSequence.map({ $0 < transaction.entries[0].sequence }) != false else {
                throw SequenceError.invalidManifest
            }
            allEntryIDs.formUnion(entryIDs)
            allSequences.formUnion(sequences)
            previousLastSequence = transaction.entries.last?.sequence
        }
    }

    private func removeEnqueueTransaction(_ transaction: EnqueueTransaction) throws {
        var transactions = try loadEnqueueTransactions()
        guard let index = transactions.firstIndex(of: transaction) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        transactions.remove(at: index)
        try persistEnqueueTransactions(transactions)
    }

    private func recoveryByteLimit(for transaction: EnqueueTransaction, manifest: SequenceManifest) -> Int {
        if transaction.mailboxDailyProjectionWork != nil || manifest.isMailbox {
            return DeliveryProtocolV1.maxPayloadBytes
        }
        if transaction.direct != nil { return BatchPayloadLimit.direct }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if let direct = try? recoverySettingsStore?.directProcessingConnection(),
           transaction.entries.allSatisfy({ $0.receiverIdentity == direct.binding }) {
            return BatchPayloadLimit.direct
        }
        #endif
        // A first Mailbox enqueue has no envelope or manifest route yet.
        // Only bytes valid on both routes can be promoted without proof.
        return DeliveryProtocolV1.maxPayloadBytes
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    // A pre-binding Direct writer can crash before any entry reaches the
    // manifest. Rebind the entire unpublished journal before the first rename.
    private func migrateStagedDirectIdentity(
        _ transaction: EnqueueTransaction, published: [String: SequenceEntry]
    ) -> EnqueueTransaction {
        guard transaction.direct == nil, transaction.mailboxDailyProjectionWork == nil,
              transaction.directAcknowledgedIDs.isEmpty, transaction.invalidatedSleepDigest == nil,
              let identity = transaction.entries.first?.receiverIdentity, Self.isLegacyHashedReceiverIdentity(identity),
              transaction.entries.allSatisfy({
                  published[$0.id] == nil && $0.receiverIdentity == identity && $0.mailboxBinding == nil && $0.deliveryState == nil
              }),
              transaction.cursorCheckpoint.map({ $0.receiverIdentity == identity }) != false,
              let direct = try? recoverySettingsStore?.directProcessingConnection(matchingLegacyIdentity: identity)
        else { return transaction }
        var entries = transaction.entries
        for index in entries.indices { entries[index].receiverIdentity = direct.binding }
        let checkpoint = transaction.cursorCheckpoint.map {
            FileOutboxCursorCheckpoint(
                receiverIdentity: direct.binding, sourceKey: $0.sourceKey, cursorKind: $0.cursorKind,
                cursorValue: $0.cursorValue, coreLaneUploadProof: $0.coreLaneUploadProof, workoutHistoryStart: $0.workoutHistoryStart
            )
        }
        return EnqueueTransaction(
            version: transaction.version, entries: entries, cursorCheckpoint: checkpoint,
            pendingGenerationRetirements: transaction.pendingGenerationRetirements,
            stepsRawAndDailyCoverage: transaction.stepsRawAndDailyCoverage
        )
    }
    #endif

    private func recoverEnqueueTransactionsIfNeeded() throws {
        var transactions = try loadEnqueueTransactions()
        oversizedEnqueue.removeAll()
        guard !transactions.isEmpty else { return }
        let loadedManifest = try loadManifest()
        var manifest = loadedManifest ?? .empty
        var manifestEntries = Dictionary(
            uniqueKeysWithValues: manifest.entries.map { ($0.id, $0) }
        )
        if !destructiveRecoveryIsRequested {
            for entry in transactions.flatMap(\.entries) {
                if let current = manifestEntries[entry.id],
                   current.dailyProjectionIntent != entry.dailyProjectionIntent || current.rawCheckpointBinding != entry.rawCheckpointBinding
                    || current.directPayloadSHA256 != entry.directPayloadSHA256 {
                    throw SequenceError.invalidManifest
                }
            }
        }
        var unreadableEvidence: Set<String> = []
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if !destructiveRecoveryIsRequested {
            let checked = transactions.map { transaction in
                let current = manifest.isMailbox ? transaction : migrateStagedDirectIdentity(transaction, published: manifestEntries)
                return recoverLegacyDirectStepsChecks(current, manifestEntries: manifestEntries, unreadableEvidence: &unreadableEvidence)
            }
            if checked != transactions {
                // Keep the classification durable before unlinking the only
                // surviving evidence, including across a second restart.
                try persistEnqueueTransactions(checked)
                transactions = checked
            }
        }
        #endif
        var sequenceOwners = Dictionary(
            uniqueKeysWithValues: manifest.entries.map { ($0.sequence, $0.id) }
        )
        var removedIDs: Set<String> = []
        var additions: [SequenceEntry] = []
        var retainedTransactions: [EnqueueTransaction] = []
        for transaction in transactions {
            let payloads = transaction.entries.map { entry in
                (
                    entry: entry,
                    staged: fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path),
                    final: fileManager.fileExists(atPath: finalPayloadURL(for: entry.id).path)
                )
            }
            var acknowledgedIDs = transaction.directAcknowledgedIDs
            if !destructiveRecoveryIsRequested {
                for payload in payloads where transaction.direct != nil {
                    let id = payload.entry.id
                    if payload.staged {
                        _ = try verifiedDirectBytes(stagedPayloadURL(for: id), entry: payload.entry, transaction: transaction)
                    }
                    // A published, unleased entry needs no payload I/O to list.
                    // Verify unfinished publication and held Sleep evidence here.
                    // Other ACKs verify at the point of coverage publication below.
                    if payload.final, transaction.directSleepCleanupIntent?.itemID == id
                        || (manifestEntries[id] == nil && !acknowledgedIDs.contains(id)) {
                        _ = try verifiedDirectBytes(finalPayloadURL(for: id), entry: payload.entry, transaction: transaction)
                    }
                }
                if let digest = transaction.invalidatedSleepDigest, let payload = payloads.first {
                    let id = payload.entry.id
                    guard !payload.staged else { throw SequenceError.invalidManifest }
                    if payload.final {
                        try verifyDigest(finalPayloadURL(for: id), digest)
                        try removeIfExists(finalPayloadURL(for: id))
                    }
                    removedIDs.insert(id)
                    continue
                }
            }
            if let cleanupItemID = transaction.directSleepCleanupIntent?.itemID,
               payloads.contains(where: { $0.entry.id == cleanupItemID && ($0.final || $0.staged) }) {
                // This ACK prevents further sends, but its payload still owns the
                // FIFO position until the scoped journal cleanup completes.
                acknowledgedIDs.remove(cleanupItemID)
            }
            let isApplied = !destructiveRecoveryIsRequested
                && payloads.allSatisfy { payload in
                    let entry = payload.entry
                    guard manifest.nextSequence > entry.sequence, !payload.staged else {
                        return false
                    }
                    if acknowledgedIDs.contains(entry.id) {
                        return manifestEntries[entry.id] == nil && !payload.final
                    }
                    guard let current = manifestEntries[entry.id],
                          Self.hasSameCollectionIdentity(current, entry) else {
                        return false
                    }
                    return payload.final || current.deliveryState?.phase == .committedFinalized
                }
            if isApplied {
                if transaction.finalizationRecord != nil {
                    retainedTransactions.append(transaction)
                }
                continue
            }
            let allPayloadsAreRecoverable = !clearIntentIsActive
                && payloads.allSatisfy { payload in
                    acknowledgedIDs.contains(payload.entry.id)
                        || payload.staged || payload.final
                        || manifestEntries[payload.entry.id]?.deliveryState?.phase == .committedFinalized
                }
            if allPayloadsAreRecoverable {
                // Older writers may have staged an entire over-limit sequence
                // or renamed a prefix before crashing. Check the whole group
                // before the first rename. ACK cleanup never re-admits bytes.
                let unfinished = payloads.contains {
                    $0.staged || ($0.final && manifestEntries[$0.entry.id] == nil
                        && !acknowledgedIDs.contains($0.entry.id))
                }
                if unfinished, !destructiveRecoveryIsRequested {
                    let limit = recoveryByteLimit(for: transaction, manifest: manifest)
                    let oversized = try payloads.contains { payload in
                        let id = payload.entry.id
                        guard !transaction.directAcknowledgedIDs.contains(id),
                              manifestEntries[id]?.deliveryState?.phase != .committedFinalized else { return false }
                        let url = payload.staged ? stagedPayloadURL(for: id) : finalPayloadURL(for: id)
                        return try NutritionPayloadRevision(url).size > limit
                    }
                    if oversized {
                        for entry in transaction.entries { oversizedEnqueue[entry.id] = entry.sequence }
                        retainedTransactions.append(transaction)
                        continue
                    }
                }
                let additionsStart = additions.endIndex
                for payload in payloads {
                    let entry = payload.entry
                    guard entry.sequence < UInt64.max else { throw SequenceError.exhausted }
                    manifest.nextSequence = max(manifest.nextSequence, entry.sequence + 1)
                    let stagedURL = stagedPayloadURL(for: entry.id)
                    let finalURL = finalPayloadURL(for: entry.id)
                    if acknowledgedIDs.contains(entry.id) {
                        if unreadableEvidence.contains(entry.id) { continue }
                        #if !HEALTH_BRIDGE_MAILBOX_QA
                        // The atomic ACK is the commit point. Publish all daily scopes
                        // before unlink, so any interrupted replay can safely repeat it.
                        if transaction.direct != nil, payload.final, let binding = entry.receiverIdentity {
                            let revision = try NutritionPayloadRevision(finalURL)
                            let bytes = try verifiedDirectBytes(finalURL, entry: entry, transaction: transaction)
                            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes)
                            try applyCoverage(batch, receiverBindingID: binding, to: &manifest)
                            if entry.id == transaction.entries.last?.id, let ledger = transaction.direct {
                                for member in ledger.members where Self.projectsDailyActivity(member.type) {
                                    guard let generation = member.generation else { continue }
                                    let proof = RawProjectionTurn(binding: binding, connection: ledger.connection, generation: generation)
                                    if member.coverage != nil {
                                        if manifest.dailyQuantityTurns?[member.type] == proof {
                                            manifest.dailyQuantityTurns?[member.type] = nil
                                        }
                                        if member.type == "steps" {
                                            if manifest.rawStepsTurn == proof { manifest.rawStepsTurn = nil }
                                            manifest.offeredDailyTurn = nil
                                        }
                                    } else if batch.sync.cursors.contains(where: {
                                        $0.cursorKind == DailyProjectionObservation.cursorPrefix + member.type
                                            || (member.type == "steps" && $0.cursorKind == StepCountSyncBatchFactory.anchoredCursorKind)
                                    }) {
                                        if manifest.dailyQuantityTurns == nil { manifest.dailyQuantityTurns = [:] }
                                        manifest.dailyQuantityTurns?[member.type] = proof
                                        if member.type == "steps" { manifest.rawStepsTurn = nil }
                                    }
                                }
                            }
                            try persistManifest(manifest)
                            guard try NutritionPayloadRevision(finalURL) == revision else { throw CancellationError() }
                        }
                        #endif
                        try removeIfExists(stagedURL)
                        try removeIfExists(finalURL)
                        if let removed = manifestEntries.removeValue(forKey: entry.id) {
                            sequenceOwners.removeValue(forKey: removed.sequence)
                            removedIDs.insert(entry.id)
                        }
                        continue
                    }
                    if payload.staged {
                        try publishStagedPayload(entryID: entry.id, stagedURL: stagedURL, finalURL: finalURL)
                    }
                    let hasFinalPayload = fileManager.fileExists(atPath: finalURL.path)
                    guard hasFinalPayload
                        || manifestEntries[entry.id]?.deliveryState?.phase == .committedFinalized else {
                        throw SequenceError.invalidManifest
                    }
                    if hasFinalPayload {
                        try Self.applySensitiveFileAttributes(to: finalURL, fileManager: fileManager)
                    }
                    if manifestEntries[entry.id] == nil {
                        guard entry.sequence > 0, Self.isSafeItemID(entry.id) else {
                            throw SequenceError.invalidManifest
                        }
                        manifestEntries[entry.id] = entry
                        additions.append(entry)
                    }
                }
                for entry in additions[additionsStart...] {
                    guard sequenceOwners[entry.sequence] == nil else {
                        throw SequenceError.invalidManifest
                    }
                    sequenceOwners[entry.sequence] = entry.id
                }
                if transaction.finalizationRecord != nil {
                    retainedTransactions.append(transaction)
                }
                continue
            }
            // Missing staged bytes can roll back only before publication. A
            // published member may already have been sent, even without an ACK.
            if !transaction.directAcknowledgedIDs.isEmpty || (!destructiveRecoveryIsRequested &&
                payloads.contains(where: { $0.final || manifestEntries[$0.entry.id] != nil })) {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }

            for entry in transaction.entries {
                try removeIfExists(stagedPayloadURL(for: entry.id))
                try removeIfExists(finalPayloadURL(for: entry.id))
                if let removed = manifestEntries.removeValue(forKey: entry.id) {
                    sequenceOwners.removeValue(forKey: removed.sequence)
                    removedIDs.insert(entry.id)
                }
            }
        }
        manifest.entries.removeAll { removedIDs.contains($0.id) }
        manifest.entries.append(contentsOf: additions)
        if manifest != loadedManifest {
            try persistManifest(manifest)
        }
        // Journal pruning must follow the manifest durability boundary, including
        // when a later transaction fails after earlier payloads have moved.
        if retainedTransactions != transactions {
            try persistEnqueueTransactions(retainedTransactions)
        }
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    private func recoverLegacyDirectStepsChecks(
        _ transaction: EnqueueTransaction, manifestEntries: [String: SequenceEntry], unreadableEvidence: inout Set<String>
    ) -> EnqueueTransaction {
        let unchecked = transaction.uncheckedDirectAcknowledgmentIDs
        guard !unchecked.isEmpty, transaction.finalizationRecord?.isDirectSleepRecord == true else {
            return transaction
        }
        var checked = transaction
        for entry in transaction.entries where unchecked.contains(entry.id) {
            guard transaction.directSleepCleanupIntent?.itemID != entry.id,
                  let binding = entry.receiverIdentity, !binding.isEmpty,
                  transaction.entries.allSatisfy({ $0.receiverIdentity == binding }),
                  transaction.cursorCheckpoint.map({ $0.receiverIdentity == binding }) != false,
                  let current = manifestEntries[entry.id], Self.hasSameCollectionIdentity(current, entry),
                  current.mailboxBinding == nil, entry.mailboxBinding == nil,
                  current.deliveryState == nil, entry.deliveryState == nil,
                  !fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path) else { continue }
            do {
                if try legacyPayloadIsStepsOnly(finalPayloadURL(for: entry.id)) {
                    checked = checked.recordingDirectAcknowledgment(for: entry.id, sleepChecked: true)
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch {
                unreadableEvidence.insert(entry.id)
            }
        }
        return checked
    }

    private func legacyPayloadIsStepsOnly(_ url: URL) throws -> Bool {
        let file = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard let regular = file.isRegularFile, let symlink = file.isSymbolicLink else { throw CocoaError(.fileReadUnknown) }
        guard regular, !symlink else { return false }
        let bytes = try Data(contentsOf: url)
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes),
              batch.schemaID == "health_bridge.batch.v1", batch.schemaVersion == "1.0.0",
              batch.healthTypes == [.steps], batch.workouts.isEmpty, batch.sleepSessions.isEmpty,
              batch.samples.allSatisfy({ $0.typeCode == HealthBridgeHealthType.steps.typeCode }),
              batch.deletedRecords.allSatisfy({ $0.recordFamily == "sample" }),
              !batch.sync.cursors.isEmpty else { return false }
        return batch.sync.cursors.allSatisfy {
            $0.cursorKind == StepCountSyncBatchFactory.anchoredCursorKind
                || $0.cursorKind == StepCountSyncBatchFactory.foregroundDailyCursorKind
                || $0.cursorKind == DailyProjectionObservation.cursorPrefix + HealthBridgeHealthType.steps.typeCode
        }
    }
    #endif

    func reconciledManifest() throws -> SequenceManifest {
        // Hold all recovery, including orphan adoption, until terminal reset proceeds.
        if destructiveRecoveryIsRequested {
            return try loadManifest() ?? .empty
        }
        if requiresLegacyDirectDrain { throw FileOutboxCompatibilityError.unverifiedDirectLedger }
        if let cleanQueue, let verifiedManifest, try uploadRevision() == cleanQueue.revision,
           verifiedManifest.revision == cleanQueue.revision.manifest { return verifiedManifest.value }
        cleanQueue = nil
        try recoverNutritionSplits()
        try recoverEnqueueTransactionsIfNeeded()
        let loadedManifest = try loadManifest()
        var manifest = loadedManifest ?? .empty
        try Self.validate(manifest)
        if manifest.version < SequenceManifest.directOnlyVersion {
            manifest.version = SequenceManifest.directOnlyVersion
        }
        if manifest.isMailbox {
            for index in manifest.entries.indices
                where manifest.entries[index].deliveryState == nil {
                manifest.entries[index].deliveryState = .stable(
                    manifest.entries[index].mailboxBinding == nil ? .collected : .encrypted,
                    ownership: nil
                )
            }
        }
        for entry in manifest.entries
            where entry.deliveryState?.phase == .committedFinalized {
            try retireCommittedArtifacts(for: entry, fault: { _ in })
        }
        if let acknowledged = try loadManifest() {
            manifest.projectionRepairs = acknowledged.projectionRepairs
            manifest.projectionHistory = acknowledged.projectionHistory
            manifest.projectionCompleted = acknowledged.projectionCompleted
            #if !HEALTH_BRIDGE_MAILBOX_QA
            manifest.projectionProbes = acknowledged.projectionProbes
            #endif
        }
        let payloadURLs = try payloadFileURLs()
        let payloadIDs = Set(payloadURLs.map(payloadID))
        let sealed = manifest.entries.filter { $0.directPayloadSHA256 != nil }
        if !sealed.isEmpty {
            let journalIDs = try directSealedItemIDs()
            guard sealed.allSatisfy({ journalIDs.contains($0.id) }) else { throw SequenceError.invalidManifest }
        }

        if manifest.entries.contains(where: {
            !payloadIDs.contains($0.id)
                && $0.deliveryState?.phase != .committedFinalized
                && ($0.mailboxBinding != nil || $0.deliveryState != nil)
        }) {
            throw FileOutboxMailboxError.finalizationConflict
        }
        manifest.entries.removeAll {
            $0.mailboxBinding == nil
                && $0.deliveryState == nil
                && !payloadIDs.contains($0.id)
        }
        let knownIDs = Set(manifest.entries.map(\.id))
        let orphanIDs = try payloadURLs
            .map { fileURL -> OrphanPayload in
                let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
                let modificationDate = attributes[.modificationDate] as? Date
                    ?? attributes[.creationDate] as? Date
                    ?? .distantPast
                return OrphanPayload(
                    id: payloadID(for: fileURL),
                    modificationDate: modificationDate
                )
            }
            .filter { !knownIDs.contains($0.id) && oversizedEnqueue[$0.id] == nil }
            .sorted { lhs, rhs in
                if lhs.modificationDate == rhs.modificationDate {
                    return lhs.id < rhs.id
                }
                return lhs.modificationDate < rhs.modificationDate
            }
            .map(\.id)

        for id in orphanIDs {
            let sequence = manifest.nextSequence
            guard sequence < UInt64.max else { throw SequenceError.exhausted }
            manifest.entries.append(
                SequenceEntry(
                    sequence: sequence,
                    id: id,
                    receiverIdentity: nil,
                    mailboxBinding: nil,
                    deliveryState: manifest.isMailbox
                        ? .stable(.collected, ownership: nil)
                        : nil,
                    rawCheckpointBinding: nil
                )
            )
            manifest.nextSequence = sequence + 1
        }

        if manifest.directRetries != nil || manifest.probeDeferrals != nil {
            var ids = Set(manifest.entries.map(\.id))
            for split in manifest.nutritionSplits ?? [] {
                if split.supportedAccepted { ids.remove(split.supportedID) }
                if split.remainderAccepted { ids.remove(split.remainderID) }
            }
            manifest.directRetries = manifest.directRetries?.filter { ids.contains($0.key) }
            manifest.probeDeferrals = manifest.probeDeferrals?.filter { ids.contains($0.key) }
        }
        try Self.validate(manifest)
        try validateEnvelopeArtifacts(for: manifest)
        if manifest != loadedManifest {
            try persistManifest(manifest)
        }
        return manifest
    }

    static func rawCheckpointBinding(
        for payload: Data, lane: String, checkpoint: FileOutboxCursorCheckpoint
    ) throws -> RawCheckpointBinding {
        #if HEALTH_BRIDGE_MAILBOX_QA
        throw SequenceError.invalidManifest
        #else
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
        guard batch.healthTypes.count == 1, let type = batch.healthTypes.first?.typeCode,
              GenericQuantityCoveragePolicy.canonicalTypeCode(for: type) == lane else { throw SequenceError.invalidManifest }
        let anchors = batch.sync.cursors.filter { rawProjectionLane(lane, sourceKey: $0.sourceKey, cursorKind: $0.cursorKind) == lane }
        guard anchors.count == 1, let anchor = anchors.first, anchor.sourceKey == checkpoint.sourceKey,
              anchor.cursorKind == checkpoint.cursorKind, anchor.cursorValue == checkpoint.cursorValue else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        return RawCheckpointBinding(
            cursorKind: anchor.cursorKind, cursorValueSHA256: sha256(Data(anchor.cursorValue.utf8)), payloadSHA256: sha256(payload)
        )
        #endif
    }

    static func rawProjectionLane(_ typeCode: String, checkpoint: FileOutboxCursorCheckpoint?) -> String? {
        guard let checkpoint, !checkpoint.cursorValue.isEmpty,
              checkpoint.coreLaneUploadProof == nil, checkpoint.workoutHistoryStart == nil else { return nil }
        return rawProjectionLane(typeCode, sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind)
    }

    private static func rawProjectionLane(_ typeCode: String, sourceKey: String, cursorKind: String) -> String? {
        #if HEALTH_BRIDGE_MAILBOX_QA
        return nil
        #else
        let canonical = GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)
        guard let lane = HealthKitTypeCatalog.entry(for: canonical), lane.objectKind == .quantity,
              !lane.usesDedicatedSyncLane, lane.aggregation == .sum,
              HealthKitTypeCatalog.healthType(from: lane).category == .activity,
              sourceKey == HealthBridgeAppleHealthSource.phone.sourceKey,
              cursorKind == GenericQuantitySyncBatchFactory.anchoredCursorKind(for: canonical)
                || cursorKind == GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: canonical)
        else { return nil }
        return canonical
        #endif
    }

    static func validateDailyProjectionTurns(in manifest: SequenceManifest) throws {
        let turns = manifest.mailboxDailyProjectionTurns ?? []
        var activeByRaw: [String: MailboxDailyProjectionTurn] = [:]
        var lanesByReceiver: [String: Set<String>] = [:]
        for turn in turns {
            guard activeByRaw.updateValue(turn, forKey: turn.rawItemID) == nil,
                  lanesByReceiver[turn.receiverIdentity, default: []].insert(turn.typeCode).inserted
            else { throw SequenceError.invalidManifest }
        }
        var projectionsByRaw: [String: SequenceEntry] = [:]
        for entry in manifest.entries {
            guard let intent = entry.dailyProjectionIntent else { continue }
            guard entry.receiverIdentity == intent.turn.receiverIdentity,
                  entry.deliveryState?.phase != .committedFinalized,
                  entry.deliveryState?.ownership.map({
                      $0.receiverBindingID == intent.turn.receiverIdentity && $0.receiverGeneration == intent.turn.connectionGeneration
                  }) != false,
                  intent.hasValidProgress,
                  projectionsByRaw.updateValue(entry, forKey: intent.turn.rawItemID) == nil
            else { throw SequenceError.invalidManifest }
        }
        for raw in manifest.entries {
            if let binding = raw.rawCheckpointBinding {
                guard isSHA256(binding.cursorValueSHA256), isSHA256(binding.payloadSHA256),
                      raw.mailboxBinding.map({ $0.payloadSHA256 == binding.payloadSHA256 }) != false else {
                    throw SequenceError.invalidManifest
                }
            }
            guard let grant = raw.dailyProjectionGrant else { continue }
            guard grant.observerGeneration > 0, isSafeTurnIdentifier(grant.typeCode),
                  let binding = raw.rawCheckpointBinding, grant.cursorKind == binding.cursorKind,
                  grant.receipt.payloadSHA256 == binding.payloadSHA256,
                  rawProjectionLane(grant.typeCode, sourceKey: grant.sourceKey, cursorKind: grant.cursorKind) == grant.typeCode,
                  let owner = raw.deliveryState?.ownership, isSafeTurnIdentifier(owner.receiverBindingID),
                  isSafeTurnIdentifier(owner.receiverGeneration), raw.receiverIdentity == owner.receiverBindingID,
                  hasAcceptedMailboxReceipt(raw), grant.receipt == raw.deliveryState?.committedReceipt
            else { throw SequenceError.invalidManifest }
            let expected = MailboxDailyProjectionTurn(
                typeCode: grant.typeCode, observerGeneration: grant.observerGeneration,
                receiverIdentity: owner.receiverBindingID, connectionGeneration: owner.receiverGeneration, rawItemID: raw.id
            )
            let active = activeByRaw.removeValue(forKey: raw.id)
            let projection = projectionsByRaw.removeValue(forKey: raw.id)
            if let projection {
                guard projection.sequence > raw.sequence, projection.dailyProjectionIntent?.turn == expected else {
                    throw SequenceError.invalidManifest
                }
            }
            if let consumed = grant.consumption {
                guard active == nil, let projection, consumed.projectionItemID == projection.id,
                      consumed.intent == projection.dailyProjectionIntent, consumed.rawReceipt == grant.receipt,
                      projection.deliveryState?.ownership == owner, hasAcceptedMailboxReceipt(projection),
                      consumed.projectionReceipt.envelopeID != consumed.rawReceipt.envelopeID,
                      consumed.projectionReceipt == projection.deliveryState?.committedReceipt
                else { throw SequenceError.invalidManifest }
            } else if active != expected {
                throw SequenceError.invalidManifest
            }
        }
        guard activeByRaw.isEmpty && projectionsByRaw.isEmpty else { throw SequenceError.invalidManifest }
    }

    static func hasAcceptedMailboxReceipt(_ entry: SequenceEntry) -> Bool {
        guard let state = entry.deliveryState, state.phase == .ackVerified || state.phase == .committedFinalized,
              let receipt = state.committedReceipt, receipt.envelopeID.count == 16 else { return false }
        return receipt.payloadSHA256 == entry.mailboxBinding?.payloadSHA256
    }

    private static func isSafeTurnIdentifier(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func deliveryStateIsValid(for entry: SequenceEntry) -> Bool {
        guard let state = entry.deliveryState else { return true }
        guard state.isStructurallyValid,
              state.ownership?.receiverBindingID == entry.receiverIdentity
                || state.ownership == nil else {
            return false
        }
        switch state.phase {
        case .collected:
            return entry.mailboxBinding == nil
        case .encrypted, .published, .providerObserved, .ackVerified,
             .committedFinalized, .retryableFailure, .terminalFailure:
            return entry.mailboxBinding != nil
        }
    }

    static func hasSameCollectionIdentity(
        _ lhs: SequenceEntry,
        _ rhs: SequenceEntry
    ) -> Bool {
        lhs.id == rhs.id
            && lhs.sequence == rhs.sequence
            && lhs.receiverIdentity == rhs.receiverIdentity
    }

    static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    static func isSafeItemID(_ id: String) -> Bool {
        !id.isEmpty && id == URL(fileURLWithPath: id).lastPathComponent
    }

    private static func isLegacyHashedReceiverIdentity(_ identity: String) -> Bool {
        identity.utf8.count == 64 && identity.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }
}
