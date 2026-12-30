import Foundation

extension FileOutbox {
    struct MailboxEnvelopeFinalizationIntent: Codable, Equatable {
        static let currentVersion = 1

        let version: Int
        let itemID: String
        let payloadSHA256: String
        let envelopeSHA256: String
        let stagedFilename: String
        let envelopeFilename: String
    }

    func pendingFIFOHeadSnapshot(
        receiverIdentity: String
    ) throws -> FileOutboxFIFOHeadSnapshot? {
        try requireUploadAdmission()
        guard !fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        guard var manifest = try loadManifest() else { return nil }
        let loadedManifest = manifest
        let transactions = try loadEnqueueTransactions()
        guard let index = try pendingFIFOHeadIndex(
            in: manifest,
            transactions: transactions
        ) else { return nil }
        let headSequence = manifest.entries[index].sequence
        try validateNoEarlierUnappliedTransactions(
            before: headSequence,
            manifest: manifest,
            transactions: transactions
        )
        guard manifest.entries[index].receiverIdentity == receiverIdentity else {
            return nil
        }
        let adoptsDeliveryState = manifest.isMailbox
            && manifest.entries[index].deliveryState == nil
        if adoptsDeliveryState {
            manifest.entries[index].deliveryState = .stable(
                manifest.entries[index].mailboxBinding == nil ? .collected : .encrypted,
                ownership: nil
            )
        }
        let entry = manifest.entries[index]
        let item = try validateFIFOHeadArtifacts(entry)
        if adoptsDeliveryState {
            guard try loadManifest() == loadedManifest else { throw CancellationError() }
            try persistManifest(manifest)
        }
        return FileOutboxFIFOHeadSnapshot(
            sequence: entry.sequence,
            item: item
        )
    }

    func item(
        for snapshot: FileOutboxFIFOHeadSnapshot
    ) throws -> FileOutboxItem {
        try validatedFIFOHeadSnapshot(snapshot).item
    }

    // Directory timestamps alone cannot detect an in-place edit to a bound file.
    func cleanQueueIsCurrent() throws -> Bool {
        guard let cleanQueue, !destructiveRecoveryIsRequested,
              try uploadRevision() == cleanQueue.revision else { return false }
        for item in cleanQueue.items {
            guard let binding = item.mailboxBinding else { continue }
            guard let revision = try? MailboxArtifactRevision(payload: item.fileURL, binding: binding),
                  verifiedMailboxArtifacts[item.id] == revision else { return false }
        }
        return true
    }

    public func pendingItems() throws -> [FileOutboxItem] {
        if let cleanQueue, try cleanQueueIsCurrent() { return cleanQueue.items }
        cleanQueue = nil
        let start = try? uploadRevision()
        let manifest = try reconciledManifest()
        let items = try pendingItems(in: manifest)
        // Cache only settled queues. Never skip split, staged or intent recovery.
        if let start, fileManager === FileManager.default, !destructiveRecoveryIsRequested,
           try uploadRevision() == start,
           items.count <= 64, oversizedEnqueue.isEmpty, manifest.nutritionSplits?.isEmpty != false {
            if manifest.isMailbox {
                if !fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path),
                   items.allSatisfy({ $0.mailboxBinding != nil && verifiedMailboxArtifacts[$0.id] != nil }),
                   try loadEnqueueTransactions().allSatisfy({ $0.direct == nil }) {
                    cleanQueue = (start, items)
                }
            } else if items.count == manifest.entries.count,
                      manifest.entries.allSatisfy({ $0.directPayloadSHA256 != nil }),
                      try loadEnqueueTransactions().allSatisfy({ $0.direct != nil && $0.directAcknowledgedIDs.isEmpty
                          && $0.invalidatedSleepDigest == nil && $0.directSleepCleanupIntent == nil }) {
                cleanQueue = (start, items)
            }
        }
        return items
    }

    // Staged files cannot be leased, but still count as pending work for
    // connection changes and UI. ACK recovery needs the readable prefix
    // even after its last payload has been removed.
    func pendingQueueSnapshot() throws -> (items: [FileOutboxItem], count: Int) {
        let items = try pendingItems()
        return (items, items.count + oversizedEnqueue.count)
    }

    // Route this synchronous operation from one reconciled manifest.
    func readMailboxPublicationRoute(
        itemID: String
    ) throws -> (state: FileOutboxDeliveryStateV1?, pendingItem: FileOutboxItem?) {
        guard Self.isSafeItemID(itemID) else { return (nil, nil) }
        let manifest = try reconciledManifest()
        let state = manifest.entries.first(where: { $0.id == itemID })?.deliveryState
        let pending = state?.phase == .published
            ? try pendingItems(in: manifest).first(where: { $0.id == itemID })
            : nil
        return (state, pending)
    }

    func pendingItemsForNutritionValidation() throws -> [FileOutboxItem] {
        try requireUploadAdmission()
        guard let manifest = try loadManifest() else { throw CancellationError() }
        let known = Set(manifest.entries.map(\.id))
        guard try payloadFileURLs().allSatisfy({
            let id = payloadID(for: $0)
            return known.contains(id) || oversizedEnqueue[id] != nil
        }) else {
            throw CancellationError()
        }
        return try pendingItems(in: manifest)
    }

    func pendingItems(in manifest: SequenceManifest) throws -> [FileOutboxItem] {
        let payloadIDs = Set(try payloadFileURLs().map { payloadID(for: $0) })
        let transactions = destructiveRecoveryIsRequested ? [] : try loadEnqueueTransactions()
        let evidenceIDs = transactions.reduce(into: Set<String>()) { ids, transaction in
            guard transaction.hasUncheckedDirectSleepAcknowledgment else { return }
            ids.formUnion(transaction.uncheckedDirectAcknowledgmentIDs.filter {
                $0 != transaction.directSleepCleanupIntent?.itemID
            })
        }
        let barrier = oversizedEnqueue.values.min()
        let admitted = try entriesBeyondStagedHold(in: manifest, transactions: transactions)
        return manifest.entries
            .sorted { $0.sequence < $1.sequence }
            .filter { entry in barrier.map { entry.sequence < $0 || admitted.contains(entry.id) } ?? true }
            .compactMap { entry -> FileOutboxItem? in
                guard payloadIDs.contains(entry.id), !evidenceIDs.contains(entry.id) else { return nil }
                let fileURL = directory
                    .appendingPathComponent(entry.id)
                    .appendingPathExtension("json")
                return FileOutboxItem(
                    id: entry.id,
                    fileURL: fileURL,
                    receiverIdentity: entry.receiverIdentity,
                    mailboxBinding: entry.mailboxBinding,
                    deliveryState: entry.deliveryState
                )
            }
    }

    func nutritionCursors(for item: FileOutboxItem, including cursors: Set<NutritionCursorKey>) throws -> Set<NutritionCursorKey> {
        var heldCursors = cursors
        for transaction in try loadEnqueueTransactions()
            where transaction.entries.contains(where: { $0.id == item.id }) {
            if let checkpoint = transaction.cursorCheckpoint {
                heldCursors.insert(NutritionCursorKey(
                    sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind
                ))
            }
        }
        return heldCursors
    }

    func prepareNutritionProjection(
        for item: FileOutboxItem, payloads: (Data, Data), cursors: Set<NutritionCursorKey>,
        mailbox: Bool = false
    ) throws {
        var manifest = try reconciledManifest()
        guard let entry = manifest.entries.first(where: { $0.id == item.id }),
              let identity = entry.receiverIdentity else {
            throw ReceiverOutboxIdentityError.missingReceiverIdentity
        }
        guard oversizedEnqueue.values.min().map({ entry.sequence < $0 }) ?? true,
              !(manifest.nutritionSplits ?? []).contains(where: { $0.parentID == item.id }),
              entry.nutritionOrderingVersion == 1,
              entry.nutritionProjectionPrepared != true else { return }
        // Do not install either child unless both fit this route. Selection
        // will keep the original and its dependent cursors on hold.
        let limit = BatchPayloadLimit.bytes(mailbox: mailbox)
        guard payloads.0.count <= limit, payloads.1.count <= limit else { return }
        guard entry.directPayloadSHA256 == nil, try !directSealedItemIDs().contains(item.id),
              entry.mailboxBinding == nil,
              entry.deliveryState == nil || entry.deliveryState?.phase == .collected,
              !(try hasEnvelopeArtifact(for: item.id)),
              try loadMailboxEnvelopeFinalizationIntent() == nil else {
            throw FileOutboxNutritionError.invalidSplit
        }
        guard let prepared = try preparedNutritionPayload(for: item) else { throw CancellationError() }
        try skipStagedSequences(in: &manifest)
        var childIDs: [String] = []
        for _ in 0..<2 {
            let sequence = manifest.nextSequence
            guard sequence < UInt64.max else { throw SequenceError.exhausted }
            let id = String(format: "%020llu-%@", sequence, UUID().uuidString.lowercased())
            manifest.entries.append(SequenceEntry(
                sequence: sequence, id: id, receiverIdentity: identity,
                mailboxBinding: nil, deliveryState: nil, nutritionOrderingVersion: 1, rawCheckpointBinding: nil
            ))
            manifest.nextSequence += 1
            childIDs.append(id)
        }
        let heldCursors = try nutritionCursors(for: item, including: cursors)
        let split = NutritionSplit(
            parentID: item.id, receiverIdentity: identity,
            parentSHA256: Self.sha256(try Data(contentsOf: item.fileURL)),
            supportedID: childIDs[0], supportedSHA256: Self.sha256(payloads.0),
            remainderID: childIDs[1], remainderSHA256: Self.sha256(payloads.1),
            cursors: heldCursors, supportedPayload: payloads.0, remainderPayload: payloads.1
        )
        manifest.version = manifest.isMailbox
            ? SequenceManifest.nutritionMailboxVersion : SequenceManifest.nutritionDirectVersion
        manifest.nutritionSplits = (manifest.nutritionSplits ?? []) + [split]
        // The atomic manifest is the installation intent. No child is selectable
        // until both exact payloads have been installed and the intent cleared.
        try persistManifest(manifest)
        try nutritionSplitFault(.intentPersisted)
        try recoverNutritionSplits()
        preparedNutritionPayloads[split.supportedID] = PreparedNutritionPayload(
            revision: try NutritionPayloadRevision(finalPayloadURL(for: split.supportedID)),
            containsNutrition: false, mayContainSleep: prepared.mayContainSleep,
            permitsSupported: true, projection: nil,
            remainder: nil, cursors: []
        )
        preparedNutritionPayloads[split.remainderID] = PreparedNutritionPayload(
            revision: try NutritionPayloadRevision(finalPayloadURL(for: split.remainderID)),
            containsNutrition: true, mayContainSleep: prepared.mayContainSleep,
            permitsSupported: prepared.permitsSupported,
            projection: nil, remainder: nil, cursors: prepared.cursors
        )
    }

    func nutritionPendingGroups(
        for receiverIdentity: String, admittedItemIDs: Set<String>?
    ) throws -> [NutritionPendingGroup] {
        guard let manifest = try loadManifest() else { return [] }
        let splits = manifest.nutritionSplits ?? []
        guard splits.allSatisfy({
            $0.supportedPayload == nil && $0.remainderPayload == nil && !$0.retiringParent
        }) else { throw CancellationError() }
        let items = try pendingItemsForNutritionValidation()
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let children = Set(splits.flatMap { [$0.supportedID, $0.remainderID] })
        var groups: [NutritionPendingGroup] = []
        for item in try pendingItemsBeforeDirectSleepCleanup(items).prefix(while: { $0.receiverIdentity == receiverIdentity }) {
            // Bound selection by the logical parent; its prepared children can
            // have later physical FIFO IDs without becoming newly admitted work.
            if children.contains(item.id) { continue }
            if let admittedItemIDs, !admittedItemIDs.contains(item.id) { break }
            if let split = splits.first(where: { $0.parentID == item.id }) {
                guard split.supportedAccepted || byID[split.supportedID] != nil,
                      split.remainderAccepted || byID[split.remainderID] != nil else {
                    throw FileOutboxNutritionError.invalidSplit
                }
                groups.append(.split(
                    supported: split.supportedAccepted ? nil : byID[split.supportedID],
                    remainder: split.remainderAccepted ? nil : byID[split.remainderID],
                    cursors: split.cursors
                ))
            } else {
                let entry = manifest.entries.first { $0.id == item.id }
                groups.append(.original(
                    item, permitsSplit: entry?.nutritionOrderingVersion == 1
                        && entry?.nutritionProjectionPrepared != true
                ))
            }
        }
        return groups
    }

    func nutritionCollectionOwner(_ itemID: String) throws -> String {
        try loadManifest()?.nutritionSplits?.first(where: {
            $0.supportedID == itemID || $0.remainderID == itemID
        })?.parentID ?? itemID
    }

    func nutritionCollectionAccepted(
        _ parentID: String, in manifest: SequenceManifest, includingVerifiedACK: Bool
    ) -> Bool {
        guard let split = manifest.nutritionSplits?.first(where: { $0.parentID == parentID }) else {
            return false
        }
        func accepted(_ id: String, recorded: Bool) -> Bool {
            if recorded { return true }
            guard includingVerifiedACK else { return false }
            let phase = manifest.entries.first { $0.id == id }?.deliveryState?.phase
            return phase == .ackVerified || phase == .committedFinalized
        }
        return accepted(split.supportedID, recorded: split.supportedAccepted)
            && accepted(split.remainderID, recorded: split.remainderAccepted)
    }

    func recordNutritionChildAcceptance(
        itemID: String,
        receiverIdentity: String,
        recovery: FileOutboxFinalizationRecovery = .immediate,
        onNewAcceptance: () -> Void = {}
    ) throws {
        guard var manifest = try loadManifest(),
              let index = manifest.nutritionSplits?.firstIndex(where: {
                  $0.supportedID == itemID || $0.remainderID == itemID
              }),
               var splits = manifest.nutritionSplits else { return }
        guard splits[index].receiverIdentity == receiverIdentity else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        let alreadyAccepted: Bool
        if splits[index].supportedID == itemID {
            alreadyAccepted = splits[index].supportedAccepted
            splits[index].supportedAccepted = true
        } else {
            alreadyAccepted = splits[index].remainderAccepted
            splits[index].remainderAccepted = true
        }
        manifest.nutritionSplits = splits
        manifest.directRetries?[itemID] = nil
        try persistManifest(manifest) {
            if !alreadyAccepted { onNewAcceptance() }
        }
        try nutritionSplitFault(.acceptancePersisted)
        switch recovery {
        case .deferred:
            break
        case .immediate:
            try recoverNutritionSplits()
        }
    }

    func recoverNutritionSplits() throws {
        guard var manifest = try loadManifest(),
              var splits = manifest.nutritionSplits, !splits.isEmpty else { return }
        let transactions = try loadEnqueueTransactions()
        let sealed = Set(transactions.filter { $0.direct != nil }.flatMap { $0.entries.map(\.id) })
        guard splits.allSatisfy({ !sealed.contains($0.parentID) }) else { throw FileOutboxNutritionError.invalidSplit }
        for index in splits.indices {
            var split = splits[index]
            if manifest.entries.first(where: { $0.id == split.supportedID })?.deliveryState?.phase == .committedFinalized {
                split.supportedAccepted = true
            }
            if manifest.entries.first(where: { $0.id == split.remainderID })?.deliveryState?.phase == .committedFinalized {
                split.remainderAccepted = true
            }
            if !split.retiringParent {
                guard Self.sha256(try Data(contentsOf: finalPayloadURL(for: split.parentID)))
                    == split.parentSHA256 else { throw FileOutboxNutritionError.invalidSplit }
            }
            for (id, payload, digest, accepted) in [
                (split.supportedID, split.supportedPayload, split.supportedSHA256, split.supportedAccepted),
                (split.remainderID, split.remainderPayload, split.remainderSHA256, split.remainderAccepted),
            ] {
                guard let payload else {
                    if !accepted {
                        guard Self.sha256(try Data(contentsOf: finalPayloadURL(for: id))) == digest else {
                            throw FileOutboxNutritionError.invalidSplit
                        }
                    }
                    continue
                }
                guard Self.sha256(payload) == digest else { throw FileOutboxNutritionError.invalidSplit }
                let url = finalPayloadURL(for: id)
                if fileManager.fileExists(atPath: url.path) {
                    guard Self.sha256(try Data(contentsOf: url)) == digest else {
                        throw FileOutboxNutritionError.invalidSplit
                    }
                } else {
                    try payload.write(to: url, options: [.atomic])
                    try Self.applySensitiveFileAttributes(to: url, fileManager: fileManager)
                }
                try nutritionSplitFault(id == split.supportedID ? .supportedPayloadInstalled : .remainderPayloadInstalled)
            }
            split.supportedPayload = nil
            split.remainderPayload = nil
            splits[index] = split
        }
        if manifest.nutritionSplits != splits {
            manifest.nutritionSplits = splits
            try persistManifest(manifest)
            try nutritionSplitFault(.manifestCommitted)
        }
        for split in splits {
            for (id, accepted) in [
                (split.supportedID, split.supportedAccepted),
                (split.remainderID, split.remainderAccepted),
            ] where accepted && manifest.entries.first(where: { $0.id == id })?.mailboxBinding == nil {
                try removeIfExists(finalPayloadURL(for: id))
            }
            guard split.completed,
                  !transactions.contains(where: { $0.entries.contains(where: { $0.id == split.parentID }) }) else {
                continue
            }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            try acknowledgeProjectionPayload(itemID: split.parentID, receiverBindingID: split.receiverIdentity)
            guard let refreshed = try loadManifest() else { throw FileOutboxNutritionError.invalidSplit }
            manifest = refreshed
            #endif
            guard let index = manifest.nutritionSplits?.firstIndex(where: { $0.parentID == split.parentID }) else {
                throw FileOutboxNutritionError.invalidSplit
            }
            manifest.nutritionSplits?[index].retiringParent = true
            try persistManifest(manifest)
            try nutritionSplitFault(.retirementPersisted)
            try removeIfExists(finalPayloadURL(for: split.parentID))
            try nutritionSplitFault(.parentRemoved)
            manifest.entries.removeAll { $0.id == split.parentID }
            manifest.nutritionSplits?.remove(at: index)
            try persistManifest(manifest)
        }
    }

    public func finalizeMailboxEnvelope(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String
    ) throws -> FileOutboxMailboxBindingV1 {
        try finalizeMailboxEnvelope(
            itemID: itemID,
            envelope: envelope,
            expectedPayloadSHA256: expectedPayloadSHA256,
            stopAfter: nil
        )
    }

    func finalizeMailboxEnvelopeForTesting(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String,
        through boundary: FileOutboxEnvelopeFinalizationBoundary
    ) throws -> FileOutboxMailboxBindingV1 {
        try finalizeMailboxEnvelope(
            itemID: itemID,
            envelope: envelope,
            expectedPayloadSHA256: expectedPayloadSHA256,
            stopAfter: boundary
        )
    }

    public func mailboxBinding(for itemID: String) throws -> FileOutboxMailboxBindingV1? {
        guard Self.isSafeItemID(itemID) else { return nil }
        return try reconciledManifest().entries.first(where: { $0.id == itemID })?
            .mailboxBinding
    }

    public func deliveryState(for itemID: String) throws -> FileOutboxDeliveryStateV1? {
        guard Self.isSafeItemID(itemID) else { return nil }
        return try reconciledManifest().entries.first(where: { $0.id == itemID })?
            .deliveryState
    }

    func deliveryState(
        for itemID: String,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot
    ) throws -> FileOutboxDeliveryStateV1? {
        guard itemID == fifoHeadSnapshot.item.id else { return nil }
        return try validatedFIFOHeadSnapshot(fifoHeadSnapshot).item.deliveryState
    }

    func recoveredMailboxFinalizationIDs(
        matching expectedOwnership: [String: OutboxDeliveryOwnershipV1]
    ) throws -> Set<String> {
        try requireUploadAdmission()
        // Reconciliation must finish artifact cleanup before a tombstone is recovery proof.
        let manifest = try reconciledManifest()
        return Set(manifest.entries.compactMap { entry in
            guard let expected = expectedOwnership[entry.id],
                  entry.receiverIdentity == expected.receiverBindingID,
                  let state = entry.deliveryState, state.phase == .committedFinalized,
                  state.ownership == expected,
                  let binding = entry.mailboxBinding,
                  state.committedReceipt?.payloadSHA256 == binding.payloadSHA256 else { return nil }
            return entry.id
        })
    }

    func compareAndSetDeliveryState(
        itemID: String,
        expected: FileOutboxDeliveryStateV1?,
        updated: FileOutboxDeliveryStateV1,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot? = nil
    ) throws -> FileOutboxDeliveryStateV1 {
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), updated.isStructurallyValid else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        var manifest: SequenceManifest
        let index: Int
        if let fifoHeadSnapshot {
            let validated = try validatedFIFOHeadSnapshot(fifoHeadSnapshot)
            guard validated.item.id == itemID else {
                throw FileOutboxMailboxError.itemNotFound
            }
            manifest = validated.manifest
            index = validated.index
        } else {
            manifest = try reconciledManifest()
            guard let located = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
                throw FileOutboxMailboxError.itemNotFound
            }
            index = located
        }
        let entry = manifest.entries[index]
        guard entry.deliveryState == expected else {
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
        guard let ownership = updated.ownership else {
            if updated.phase != .collected && updated.phase != .encrypted {
                throw FileOutboxMailboxError.invalidDeliveryState
            }
            manifest.entries[index].deliveryState = updated
            manifest.useMailboxVersion()
            try persistManifest(manifest)
            return updated
        }
        guard entry.receiverIdentity == ownership.receiverBindingID else {
            throw FileOutboxMailboxError.deliveryOwnershipMismatch
        }
        if updated.phase != .collected, entry.mailboxBinding == nil {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        manifest.entries[index].deliveryState = updated
        manifest.useMailboxVersion()
        try persistManifest(manifest)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        switch updated.phase {
        case .published, .providerObserved:
            noteDiagnosticDelivery(itemID: itemID, outcome: .mailboxAckPending)
        case .ackVerified, .committedFinalized:
            noteDiagnosticDelivery(itemID: itemID, outcome: .accepted)
        case .retryableFailure:
            noteDiagnosticDelivery(itemID: itemID, outcome: .failed)
        case .terminalFailure:
            noteDiagnosticDelivery(itemID: itemID, outcome: .rejected)
        case .collected, .encrypted:
            break
        }
        #endif
        return updated
    }

    func finalizationRecordReadyForDelivery(
        itemID: String,
        ownership: OutboxDeliveryOwnershipV1,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot? = nil
    ) throws -> FileOutboxFinalizationRecord? {
        let ownerID = try nutritionCollectionOwner(itemID)
        let transactions = try loadEnqueueTransactions()
        guard let transactionIndex = transactions.firstIndex(where: {
            $0.entries.contains(where: { $0.id == ownerID })
        }) else {
            return nil
        }
        guard try canFinalizeNutritionIndependentTransaction(transactionIndex, in: transactions) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        let transaction = transactions[transactionIndex]
        guard let finalizationRecord = transaction.finalizationRecord,
              transaction.entries.allSatisfy({
                  $0.receiverIdentity == ownership.receiverBindingID
              }),
              finalizationRecord.cursorCheckpoint?.receiverIdentity
                == ownership.receiverBindingID || finalizationRecord.cursorCheckpoint == nil,
              transaction.entries.contains(where: { $0.id == ownerID }) else {
            return nil
        }
        let manifest = if let fifoHeadSnapshot {
            try validatedFIFOHeadSnapshot(fifoHeadSnapshot).manifest
        } else {
            try reconciledManifest()
        }
        let states = Dictionary(
            uniqueKeysWithValues: manifest.entries.compactMap { entry in
                entry.deliveryState.map { (entry.id, $0.phase) }
            }
        )
        guard transaction.entries.allSatisfy({
            states[$0.id] == .ackVerified || states[$0.id] == .committedFinalized
                || nutritionCollectionAccepted($0.id, in: manifest, includingVerifiedACK: true)
        }) else {
            return nil
        }
        return finalizationRecord
    }

    @MainActor
    func finalizeCommittedMailboxDelivery(
        itemID: String,
        expected: FileOutboxDeliveryStateV1,
        committed: FileOutboxDeliveryStateV1,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot? = nil,
        fault: (FileOutboxCommittedFinalizationBoundary) throws -> Void,
        onNewFinalization: @MainActor () -> Void
    ) throws -> FileOutboxDeliveryStateV1 {
        try requireUploadAdmission()
        guard expected.phase == .ackVerified,
              committed.phase == .committedFinalized,
              expected.ownership == committed.ownership,
              expected.committedReceipt == committed.committedReceipt else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        var manifest: SequenceManifest
        let index: Int
        if let fifoHeadSnapshot {
            let validated = try validatedFIFOHeadSnapshot(fifoHeadSnapshot)
            guard validated.item.id == itemID else {
                throw FileOutboxMailboxError.itemNotFound
            }
            manifest = validated.manifest
            index = validated.index
        } else {
            manifest = try reconciledManifest()
            guard let located = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
                throw FileOutboxMailboxError.itemNotFound
            }
            index = located
        }
        if let intent = manifest.entries[index].dailyProjectionIntent {
            guard let rawIndex = manifest.entries.firstIndex(where: { $0.id == intent.turn.rawItemID }),
                  manifest.entries[rawIndex].dailyProjectionGrant?.consumption?.projectionItemID == itemID,
                  try !loadEnqueueTransactions().contains(where: { $0.entries.contains { $0.id == itemID } }) else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            manifest.entries[rawIndex].dailyProjectionGrant = nil
            manifest.entries[index].dailyProjectionIntent = nil
        }
        if manifest.entries[index].deliveryState == committed {
            try retireCommittedArtifacts(for: manifest.entries[index], fault: fault)
            return committed
        }
        guard manifest.entries[index].deliveryState == expected,
              manifest.entries[index].mailboxBinding != nil else {
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
        manifest.entries[index].deliveryState = committed
        try persistManifest(manifest) { onNewFinalization() }
        try fault(.statePersisted)
        try retireCommittedArtifacts(for: manifest.entries[index], fault: fault)
        if let identity = manifest.entries[index].receiverIdentity {
            try recordNutritionChildAcceptance(
                itemID: itemID,
                receiverIdentity: identity,
                recovery: fifoHeadSnapshot == nil ? .immediate : .deferred
            )
        }
        return committed
    }

    public func mailboxBoundItemsForAckScanning() throws -> [FileOutboxItem] {
        if fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path) {
            throw FileOutboxMailboxError.finalizationConflict
        }
        guard fileManager.fileExists(atPath: sequenceURL.path) else {
            return []
        }
        let bytes = try MailboxRegularFileReader.read(
            sequenceURL,
            maximumBytes: 64 * 1024 * 1024
        )
        let manifest: SequenceManifest
        if let decodedManifest, decodedManifest.bytes == bytes {
            manifest = decodedManifest.value
        } else {
            manifest = try JSONDecoder().decode(SequenceManifest.self, from: bytes)
        }
        decodedManifest = nil
        try Self.validate(manifest)
        return manifest.entries
            .sorted { $0.sequence < $1.sequence }
            .compactMap { entry in
                guard let binding = entry.mailboxBinding else { return nil }
                return FileOutboxItem(
                    id: entry.id,
                    fileURL: finalPayloadURL(for: entry.id),
                    receiverIdentity: entry.receiverIdentity,
                    mailboxBinding: binding,
                    deliveryState: entry.deliveryState
                )
            }
    }

    private func finalizeMailboxEnvelope(
        itemID: String,
        envelope: Data,
        expectedPayloadSHA256: String,
        stopAfter: FileOutboxEnvelopeFinalizationBoundary?
    ) throws -> FileOutboxMailboxBindingV1 {
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), Self.isSHA256(expectedPayloadSHA256) else {
            throw FileOutboxMailboxError.invalidDigest
        }
        var manifest = try reconciledManifest()
        guard let entryIndex = manifest.entries.firstIndex(where: { $0.id == itemID }) else {
            throw FileOutboxMailboxError.itemNotFound
        }
        let payloadURL = finalPayloadURL(for: itemID)
        let payload = try Data(contentsOf: payloadURL)
        let payloadSHA256 = Self.sha256(payload)
        guard payloadSHA256 == expectedPayloadSHA256 else {
            throw FileOutboxMailboxError.payloadDigestMismatch
        }
        let envelopeSHA256 = Self.sha256(envelope)
        let finalURL = finalEnvelopeURL(for: itemID)
        let stagedURL = stagedEnvelopeURL(for: itemID)
        let binding = FileOutboxMailboxBindingV1(
            payloadSHA256: payloadSHA256,
            envelopeSHA256: envelopeSHA256,
            envelopeFilename: finalURL.lastPathComponent
        )
        if let existing = manifest.entries[entryIndex].mailboxBinding {
            guard existing == binding,
                  fileManager.fileExists(atPath: finalURL.path),
                  Self.sha256(try Data(contentsOf: finalURL)) == envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            return existing
        }
        guard !(try hasEnvelopeArtifact(for: itemID)) else {
            throw FileOutboxMailboxError.finalizationConflict
        }

        let intent = MailboxEnvelopeFinalizationIntent(
            version: MailboxEnvelopeFinalizationIntent.currentVersion,
            itemID: itemID,
            payloadSHA256: payloadSHA256,
            envelopeSHA256: envelopeSHA256,
            stagedFilename: stagedURL.lastPathComponent,
            envelopeFilename: finalURL.lastPathComponent
        )
        try persistMailboxEnvelopeFinalizationIntent(intent)
        if stopAfter == .intentPersisted { return binding }

        do {
            try envelope.write(to: stagedURL, options: [.withoutOverwriting])
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileWriteFileExistsError {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try Self.applySensitiveFileAttributes(to: stagedURL, fileManager: fileManager)
        if stopAfter == .stagedEnvelopePersisted { return binding }

        guard !fileManager.fileExists(atPath: finalURL.path) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try fileManager.moveItem(at: stagedURL, to: finalURL)
        try hardenFinalEnvelope(finalURL)
        if stopAfter == .envelopeFinalized { return binding }

        manifest.entries[entryIndex].mailboxBinding = binding
        manifest.entries[entryIndex].deliveryState = try Self.encryptedDeliveryState(
            manifest.entries[entryIndex].deliveryState
        )
        manifest.useMailboxVersion()
        try persistManifest(manifest)
        if stopAfter == .manifestBound { return binding }

        try removeIfExists(mailboxEnvelopeIntentURL)
        return binding
    }

    func recoverMailboxEnvelopeFinalizationIfNeeded() throws {
        guard let intent = try loadMailboxEnvelopeFinalizationIntent() else { return }
        guard !clearIntentIsActive else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        let loadedManifest = try loadManifest()
        var manifest = loadedManifest ?? .empty
        guard let entryIndex = manifest.entries.firstIndex(where: { $0.id == intent.itemID }) else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
        let payloadURL = finalPayloadURL(for: intent.itemID)
        guard fileManager.fileExists(atPath: payloadURL.path),
              Self.sha256(try Data(contentsOf: payloadURL)) == intent.payloadSHA256 else {
            throw FileOutboxMailboxError.payloadDigestMismatch
        }
        let stagedURL = directory.appendingPathComponent(intent.stagedFilename)
        let finalURL = directory.appendingPathComponent(intent.envelopeFilename)
        let stagedExists = fileManager.fileExists(atPath: stagedURL.path)
        let finalExists = fileManager.fileExists(atPath: finalURL.path)
        guard !(stagedExists && finalExists) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        if !stagedExists && !finalExists {
            try removeIfExists(mailboxEnvelopeIntentURL)
            return
        }
        if stagedExists {
            guard Self.sha256(try Data(contentsOf: stagedURL)) == intent.envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            try fileManager.moveItem(at: stagedURL, to: finalURL)
        }
        guard Self.sha256(try Data(contentsOf: finalURL)) == intent.envelopeSHA256 else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try hardenFinalEnvelope(finalURL)
        let binding = FileOutboxMailboxBindingV1(
            payloadSHA256: intent.payloadSHA256,
            envelopeSHA256: intent.envelopeSHA256,
            envelopeFilename: intent.envelopeFilename
        )
        if let existing = manifest.entries[entryIndex].mailboxBinding, existing != binding {
            throw FileOutboxMailboxError.finalizationConflict
        }
        manifest.entries[entryIndex].mailboxBinding = binding
        manifest.entries[entryIndex].deliveryState = try Self.encryptedDeliveryState(
            manifest.entries[entryIndex].deliveryState
        )
        manifest.useMailboxVersion()
        try persistManifest(manifest)
        try removeIfExists(mailboxEnvelopeIntentURL)
    }

    private func persistMailboxEnvelopeFinalizationIntent(
        _ intent: MailboxEnvelopeFinalizationIntent
    ) throws {
        try Self.validate(intent)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(intent).write(
                to: mailboxEnvelopeIntentURL,
                options: [.withoutOverwriting]
            )
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileWriteFileExistsError {
            throw FileOutboxMailboxError.finalizationConflict
        }
        try Self.applySensitiveFileAttributes(
            to: mailboxEnvelopeIntentURL,
            fileManager: fileManager
        )
    }

    func loadMailboxEnvelopeFinalizationIntent()
        throws -> MailboxEnvelopeFinalizationIntent? {
        guard fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path) else {
            return nil
        }
        guard let intent = try? JSONDecoder().decode(
            MailboxEnvelopeFinalizationIntent.self,
            from: Data(contentsOf: mailboxEnvelopeIntentURL)
        ) else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
        try Self.validate(intent)
        return intent
    }

    private static func validate(_ intent: MailboxEnvelopeFinalizationIntent) throws {
        guard intent.version == MailboxEnvelopeFinalizationIntent.currentVersion,
              isSafeItemID(intent.itemID),
              isSHA256(intent.payloadSHA256),
              isSHA256(intent.envelopeSHA256),
              intent.stagedFilename == "\(intent.itemID).hbe-staged",
              intent.envelopeFilename == "\(intent.itemID).hbe" else {
            throw FileOutboxMailboxError.invalidFinalizationIntent
        }
    }

    func validateEnvelopeArtifacts(for manifest: SequenceManifest) throws {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        let artifacts = children.filter { Self.isEnvelopeArtifact($0) }
        guard !artifacts.contains(where: { $0.pathExtension == "hbe-staged" }) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        let expectedFilenames = Set(
            manifest.entries.compactMap { entry in
                entry.deliveryState?.phase == .committedFinalized
                    ? nil
                    : entry.mailboxBinding?.envelopeFilename
            }
        )
        let actualFilenames = Set(artifacts.map(\.lastPathComponent))
        guard expectedFilenames == actualFilenames else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        for entry in manifest.entries {
            if entry.deliveryState?.phase == .committedFinalized { continue }
            guard let binding = entry.mailboxBinding else { continue }
            try verifyMailboxArtifacts(id: entry.id, binding: binding)
        }
    }

    struct MailboxArtifactRevision: Equatable {
        let binding: FileOutboxMailboxBindingV1
        let payload: NutritionPayloadRevision
        let envelope: NutritionPayloadRevision

        init(payload url: URL, binding: FileOutboxMailboxBindingV1) throws {
            self.binding = binding
            payload = try NutritionPayloadRevision(url, requireRegularFile: true)
            envelope = try NutritionPayloadRevision(
                url.deletingLastPathComponent().appendingPathComponent(binding.envelopeFilename),
                requireRegularFile: true
            )
        }
    }

    // Keep metadata only. A cold open, new binding or changed file requires both
    // digests again. Pin the revisions across the reads, after hardening.
    func verifyMailboxArtifacts(id: String, binding: FileOutboxMailboxBindingV1) throws {
        let payload = finalPayloadURL(for: id)
        let envelope = directory.appendingPathComponent(binding.envelopeFilename)
        guard binding.envelopeFilename == "\(id).hbe",
              let revision = try? MailboxArtifactRevision(payload: payload, binding: binding) else {
            throw FileOutboxMailboxError.finalizationConflict
        }
        if verifiedMailboxArtifacts[id] == revision { return }
        verifiedMailboxRecords[id] = nil
        try hardenFinalEnvelope(envelope)
        do {
            let before = try MailboxArtifactRevision(payload: payload, binding: binding)
            func digest(_ url: URL, limit: Int64) throws -> String {
                let bytes = try MailboxRegularFileReader.read(url, maximumBytes: limit)
                observeMailboxArtifactHash(bytes.count)
                return Self.sha256(bytes)
            }
            guard try digest(payload, limit: Int64(DeliveryProtocolV1.maxPayloadBytes)) == binding.payloadSHA256,
                  try digest(envelope, limit: MailboxLayoutV1.maximumDeliveryBytes) == binding.envelopeSHA256,
                  try MailboxArtifactRevision(payload: payload, binding: binding) == before else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            if fileManager === FileManager.default { verifiedMailboxArtifacts[id] = before }
        } catch {
            throw FileOutboxMailboxError.finalizationConflict
        }
    }

    func hasEnvelopeArtifact(for itemID: String) throws -> Bool {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        return children.contains { fileURL in
            Self.isEnvelopeArtifact(fileURL)
                && (fileURL.lastPathComponent == "\(itemID).hbe"
                    || fileURL.lastPathComponent == "\(itemID).hbe-staged")
        }
    }

    static func isEnvelopeArtifact(_ fileURL: URL) -> Bool {
        fileURL.pathExtension == "hbe" || fileURL.pathExtension == "hbe-staged"
    }

    private func stagedEnvelopeURL(for itemID: String) -> URL {
        directory.appendingPathComponent(itemID).appendingPathExtension("hbe-staged")
    }

    private func finalEnvelopeURL(for itemID: String) -> URL {
        directory.appendingPathComponent(itemID).appendingPathExtension("hbe")
    }

    private static func encryptedDeliveryState(
        _ state: FileOutboxDeliveryStateV1?
    ) throws -> FileOutboxDeliveryStateV1 {
        guard let state else {
            return .stable(.encrypted, ownership: nil)
        }
        switch state.phase {
        case .collected:
            return .stable(.encrypted, ownership: state.ownership)
        case .encrypted:
            return state
        case .published, .providerObserved, .ackVerified, .committedFinalized,
             .retryableFailure, .terminalFailure:
            throw FileOutboxMailboxError.deliveryTransitionConflict
        }
    }

    func retireCommittedArtifacts(
        for entry: SequenceEntry,
        fault: (FileOutboxCommittedFinalizationBoundary) throws -> Void
    ) throws {
        guard entry.deliveryState?.phase == .committedFinalized,
              let binding = entry.mailboxBinding,
              binding.envelopeFilename == "\(entry.id).hbe" else {
            throw FileOutboxMailboxError.invalidDeliveryState
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if let identity = entry.receiverIdentity {
            try acknowledgeProjectionPayload(itemID: entry.id, receiverBindingID: identity)
        }
        #endif
        verifiedMailboxArtifacts[entry.id] = nil
        verifiedMailboxRecords[entry.id] = nil
        try removeIfExists(finalPayloadURL(for: entry.id))
        try fault(.payloadRetired)
        try removeIfExists(directory.appendingPathComponent(binding.envelopeFilename))
        try fault(.envelopeRetired)
    }

    private func hardenFinalEnvelope(_ fileURL: URL) throws {
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try fileManager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fileURL.path)
    }

    private func pendingFIFOHeadIndices(
        in manifest: SequenceManifest,
        transactions: [EnqueueTransaction]
    ) throws -> [Int] {
        var evidenceIDs: Set<String> = []
        for transaction in transactions where transaction.hasUncheckedDirectSleepAcknowledgment {
            evidenceIDs.formUnion(transaction.uncheckedDirectAcknowledgmentIDs.filter {
                $0 != transaction.directSleepCleanupIntent?.itemID
            })
        }
        let barrier = transactions.compactMap { transaction in
            transaction.directSleepCleanupIntent.flatMap { intent in
                transaction.entries.first { $0.id == intent.itemID }?.sequence
            }
        }.min()
        let selectableIndices = manifest.entries.indices
            .sorted { manifest.entries[$0].sequence < manifest.entries[$1].sequence }
            .filter { index in
                let entry = manifest.entries[index]
                return entry.deliveryState?.phase != .committedFinalized
                    && !evidenceIDs.contains(entry.id)
            }
        let admittedIndices = selectableIndices.filter { index in
            barrier.map { manifest.entries[index].sequence < $0 } != false
        }
        return try logicalNutritionPendingFIFOHeadIndices(
            admittedIndices,
            selectableIndices: Set(selectableIndices),
            in: manifest
        )
    }

    private func logicalNutritionPendingFIFOHeadIndices(
        _ admittedIndices: [Int],
        selectableIndices: Set<Int>,
        in manifest: SequenceManifest
    ) throws -> [Int] {
        let splits = manifest.nutritionSplits ?? []
        guard !splits.isEmpty else { return admittedIndices }
        let indexByID = Dictionary(
            uniqueKeysWithValues: manifest.entries.indices.map {
                (manifest.entries[$0].id, $0)
            }
        )
        let childIDs = Set(splits.flatMap { [$0.supportedID, $0.remainderID] })
        var ordered: [Int] = []
        for index in admittedIndices {
            let entry = manifest.entries[index]
            guard !childIDs.contains(entry.id) else { continue }
            guard let split = splits.first(where: { $0.parentID == entry.id }) else {
                ordered.append(index)
                continue
            }
            guard split.supportedPayload == nil,
                  split.remainderPayload == nil,
                  !split.retiringParent else {
                return ordered
            }
            guard let supportedIndex = indexByID[split.supportedID],
                  let remainderIndex = indexByID[split.remainderID] else {
                throw FileOutboxNutritionError.invalidSplit
            }
            let supportedCommitted = manifest.entries[supportedIndex]
                .deliveryState?.phase == .committedFinalized
            if !split.supportedAccepted && !supportedCommitted {
                guard selectableIndices.contains(supportedIndex) else { return ordered }
                ordered.append(supportedIndex)
                continue
            }
            let remainderCommitted = manifest.entries[remainderIndex]
                .deliveryState?.phase == .committedFinalized
            if !split.remainderAccepted && !remainderCommitted {
                let remainder = manifest.entries[remainderIndex]
                guard remainder.mailboxBinding != nil || remainder.deliveryState != nil else {
                    return ordered
                }
                guard selectableIndices.contains(remainderIndex) else { return ordered }
                ordered.append(remainderIndex)
            }
        }
        return ordered
    }

    private func pendingFIFOHeadIndex(
        in manifest: SequenceManifest,
        transactions: [EnqueueTransaction]
    ) throws -> Int? {
        try pendingFIFOHeadIndices(in: manifest, transactions: transactions).first
    }

    private func validateNoEarlierUnappliedTransactions(
        before sequence: UInt64,
        manifest: SequenceManifest,
        transactions: [EnqueueTransaction]
    ) throws {
        var logicalSequence = sequence
        if let child = manifest.entries.first(where: { $0.sequence == sequence }),
           let split = manifest.nutritionSplits?.first(where: { $0.supportedID == child.id || $0.remainderID == child.id }),
           let parent = manifest.entries.first(where: { $0.id == split.parentID }) {
            logicalSequence = parent.sequence
        }
        let manifestIDs = Set(manifest.entries.map(\.id))
        guard transactions.allSatisfy({ transaction in
            transaction.entries.allSatisfy { entry in
                entry.sequence > logicalSequence
                    || manifestIDs.contains(entry.id)
                    || transaction.directAcknowledgedIDs.contains(entry.id)
            }
        }) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
    }

    private func validatedFIFOHeadSnapshot(
        _ snapshot: FileOutboxFIFOHeadSnapshot
    ) throws -> (manifest: SequenceManifest, index: Int, item: FileOutboxItem) {
        try requireUploadAdmission()
        guard !fileManager.fileExists(atPath: mailboxEnvelopeIntentURL.path),
              let manifest = try loadManifest(),
              let index = manifest.entries.firstIndex(where: {
                  $0.id == snapshot.item.id && $0.sequence == snapshot.sequence
              }) else {
            throw CancellationError()
        }
        let transactions = try loadEnqueueTransactions()
        try validateNoEarlierUnappliedTransactions(
            before: snapshot.sequence,
            manifest: manifest,
            transactions: transactions
        )
        let eligible = try pendingFIFOHeadIndices(in: manifest, transactions: transactions)
        let entry = manifest.entries[index]
        if entry.deliveryState?.phase == .committedFinalized {
            guard !eligible.contains(index) else {
                throw CancellationError()
            }
        } else {
            guard eligible.first == index else { throw CancellationError() }
        }
        guard entry.receiverIdentity == snapshot.item.receiverIdentity,
              entry.mailboxBinding == snapshot.item.mailboxBinding,
              entry.deliveryState?.ownership == snapshot.item.deliveryState?.ownership else {
            throw CancellationError()
        }
        return (
            manifest: manifest,
            index: index,
            item: try validateFIFOHeadArtifacts(entry)
        )
    }

    private func validateFIFOHeadArtifacts(
        _ entry: SequenceEntry
    ) throws -> FileOutboxItem {
        let payloadURL = finalPayloadURL(for: entry.id)
        let item = FileOutboxItem(
            id: entry.id,
            fileURL: payloadURL,
            receiverIdentity: entry.receiverIdentity,
            mailboxBinding: entry.mailboxBinding,
            deliveryState: entry.deliveryState
        )
        guard entry.deliveryState?.phase != .committedFinalized else { return item }
        do {
            if let binding = entry.mailboxBinding {
                try verifyMailboxArtifacts(id: entry.id, binding: binding)
            } else {
                _ = try MailboxRegularFileReader.read(payloadURL, maximumBytes: Int64(DeliveryProtocolV1.maxPayloadBytes))
            }
            return item
        } catch is FileOutboxMailboxError {
            throw FileOutboxMailboxError.finalizationConflict
        } catch {
            throw FileOutboxMailboxError.finalizationConflict
        }
    }
}
