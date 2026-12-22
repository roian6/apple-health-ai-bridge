import Foundation

extension FileOutbox {
    func retirePlainDirectReceiptsForConnectionTransition(receiverBindingID: String?) throws -> Bool {
        let transactions = try loadEnqueueTransactions()
        guard transactions.contains(where: { !$0.directAcknowledgedIDs.isEmpty }) else { return true }
        guard let receiverBindingID, !receiverBindingID.isEmpty, let manifest = try loadManifest(),
              transactions.allSatisfy({
                  isRetiredPlainDirectTransaction($0, in: manifest, receiverBindingID: receiverBindingID)
              }) else { return false }
        try requireUploadAdmission()
        try persistEnqueueTransactions([])
        return true
    }

    private func isRetiredPlainDirectTransaction(
        _ transaction: EnqueueTransaction, in manifest: SequenceManifest, receiverBindingID: String
    ) -> Bool {
        // A checked standalone ACK can outlive its payload if journal unlink failed.
        // Only remove receipts for the current binding and never skip another transaction.
        guard transaction.cursorCheckpoint == nil,
              transaction.mailboxDailyProjectionWork == nil,
              transaction.pendingGenerationRetirements?.isEmpty != false,
              transaction.directSleepCleanupIntent == nil,
              transaction.entries.count == 1, let entry = transaction.entries.first,
              entry.receiverIdentity == receiverBindingID,
              entry.mailboxBinding == nil, entry.deliveryState == nil,
              transaction.directAcknowledgedIDs == Set([entry.id]),
              Set(transaction.directSleepCheckedItemIDs ?? []) == Set([entry.id]),
              manifest.nextSequence > entry.sequence,
              !manifest.entries.contains(where: { $0.id == entry.id }),
              manifest.nutritionSplits?.contains(where: { $0.parentID == entry.id }) != true else {
            return false
        }
        return !fileManager.fileExists(atPath: stagedPayloadURL(for: entry.id).path)
            && !fileManager.fileExists(atPath: finalPayloadURL(for: entry.id).path)
    }

    @discardableResult
    public func recordDirectUploadAccepted(
        itemID: String,
        receiverIdentity: String
    ) throws -> FileOutboxFinalizationRecord? {
        try recordDirectUploadAcceptance(
            itemID: itemID, receiverIdentity: receiverIdentity, onNewAcceptance: {}
        )
    }

    func hasDirectAcknowledgmentWithSleepChecked(itemID: String, receiverIdentity: String) throws -> Bool {
        try loadEnqueueTransactions().contains { transaction in
            transaction.directSleepCheckedItemIDs?.contains(itemID) == true
                && transaction.entries.contains { $0.id == itemID && $0.receiverIdentity == receiverIdentity }
        }
    }

    func uncheckedDirectAcknowledgmentIDs(for record: FileOutboxFinalizationRecord) throws -> Set<String> {
        guard let transaction = try loadEnqueueTransactions().first(where: {
            $0.finalizationRecord == record
        }) else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        return transaction.uncheckedDirectAcknowledgmentIDs
    }

    func hasUncheckedDirectAcknowledgment(itemID: String, receiverBindingID: String) throws -> Bool {
        try loadEnqueueTransactions().contains {
            $0.uncheckedDirectAcknowledgmentIDs.contains(itemID)
                && $0.entries.contains { $0.id == itemID && $0.receiverIdentity == receiverBindingID }
        }
    }

    func directSleepCleanupIntent(for record: FileOutboxFinalizationRecord) throws -> DirectSleepCleanupIntent? {
        try loadEnqueueTransactions().first { $0.finalizationRecord == record }?.directSleepCleanupIntent
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    func retainsSleepJournalItem(_ itemID: String) throws -> Bool {
        if try pendingItem(id: itemID) != nil { return true }
        // The payload can be gone while its checkpoint or observer work is still owned.
        return try loadEnqueueTransactions().contains { $0.entries.contains { $0.id == itemID } }
    }

    func hasPendingDirectSleepCleanup() throws -> Bool {
        try acceptedFinalizationHold()?.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) == true
    }

    public func acceptedFinalizationHold() throws -> AcceptedFinalizationHold? {
        try acceptedFinalizationHold(matching: nil)
    }

    func acceptedFinalizationHold(
        matching item: (id: String, receiverBindingID: String)?
    ) throws -> AcceptedFinalizationHold? {
        let sleepTypes: Set<String> = [HealthBridgeHealthType.sleepAnalysis.typeCode]
        var cleanupPending = false
        for transaction in try loadEnqueueTransactions() {
            let intent = transaction.directSleepCleanupIntent
            guard transaction.hasUncheckedDirectSleepAcknowledgment else { continue }
            if let item {
                guard transaction.entries.allSatisfy({ $0.receiverIdentity == item.receiverBindingID }),
                      transaction.cursorCheckpoint.map({ $0.receiverIdentity == item.receiverBindingID }) != false
                else { continue }
            }
            for id in transaction.uncheckedDirectAcknowledgmentIDs where item == nil || id == item?.id {
                // An intent proves only its own item. A missing sibling payload may
                // still need independent proof from the domain finalizer.
                if id != intent?.itemID,
                   !fileManager.fileExists(atPath: finalPayloadURL(for: id).path),
                   !fileManager.fileExists(atPath: stagedPayloadURL(for: id).path) {
                    return AcceptedFinalizationHold(reason: .proofMissing, affectedTypeCodes: sleepTypes)
                }
                cleanupPending = true
            }
        }
        return cleanupPending ? AcceptedFinalizationHold(reason: .cleanupPending, affectedTypeCodes: sleepTypes) : nil
    }

    func hasUncheckedDirectSleepAcknowledgment(for transition: SleepSyncPendingTransition) throws -> Bool {
        guard let itemID = transition.outboxItemID else { return false }
        return try hasUncheckedDirectAcknowledgment(itemID: itemID, receiverBindingID: transition.receiverBindingID)
    }
    #endif

    func directSleepCleanupRecord(
        receiverBindingID: String, itemID: String? = nil
    ) throws -> FileOutboxFinalizationRecord? {
        try requireUploadAdmission()
        let transactions = try loadEnqueueTransactions()
        for (index, transaction) in transactions.enumerated() {
            guard let intent = transaction.directSleepCleanupIntent,
                  intent.receiverBindingID == receiverBindingID,
                  itemID == nil || intent.itemID == itemID,
                  transaction.cursorCheckpoint.map({ $0.receiverIdentity == receiverBindingID }) != false,
                  try canFinalizeNutritionIndependentTransaction(index, in: transactions) else { continue }
            // The validated intent proves this item, not its unaccepted siblings.
            return transaction.finalizationRecord
        }
        return nil
    }

    func hasDirectSleepCleanupIntent(itemID: String, receiverBindingID: String, receiverGeneration: String) throws -> Bool {
        try loadEnqueueTransactions().contains {
            guard let intent = $0.directSleepCleanupIntent else { return false }
            return intent.itemID == itemID && intent.receiverBindingID == receiverBindingID
                && intent.receiverGeneration == receiverGeneration
        }
    }

    func beginDirectSleepCleanup(_ intent: DirectSleepCleanupIntent, for record: FileOutboxFinalizationRecord) throws {
        try requireUploadAdmission()
        var transactions = try loadEnqueueTransactions()
        guard let index = transactions.firstIndex(where: { $0.finalizationRecord == record }),
              transactions[index].directSleepCleanupIntent == nil,
              transactions[index].uncheckedDirectAcknowledgmentIDs.contains(intent.itemID),
              try canFinalizeNutritionIndependentTransaction(index, in: transactions) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        transactions[index].directSleepCleanupIntent = intent
        try persistEnqueueTransactions(transactions)
    }

    func recordDirectSleepAcceptance(
        _ intent: DirectSleepCleanupIntent,
        onNewAcceptance: () -> Void
    ) throws -> FileOutboxFinalizationRecord {
        try requireUploadAdmission()
        try requireDirectRetirementAllowed(itemID: intent.itemID)
        guard try nutritionCollectionOwner(intent.itemID) == intent.itemID,
              let entry = try loadManifest()?.entries.first(where: { $0.id == intent.itemID }),
              entry.receiverIdentity == intent.receiverBindingID else {
            throw OutboxDeliveryCoordinatorError.ownershipMismatch
        }
        var transactions = try loadEnqueueTransactions()
        let index: Int
        if let existing = transactions.firstIndex(where: { $0.entries.contains(where: { $0.id == entry.id }) }) {
            index = existing
        } else {
            // A manual Sleep upload may have no cursor or observer tokens. Give only
            // this exact accepted item a transaction, with no cursor or retirements.
            index = transactions.firstIndex(where: { $0.entries[0].sequence > entry.sequence })
                ?? transactions.endIndex
            transactions.insert(EnqueueTransaction(
                version: EnqueueTransaction.currentVersion, entries: [entry], cursorCheckpoint: nil
            ), at: index)
        }
        let transaction = transactions[index]
        guard transaction.directSleepCleanupIntent == nil,
              !transaction.directAcknowledgedIDs.contains(intent.itemID),
              transaction.entries.allSatisfy({ $0.receiverIdentity == intent.receiverBindingID }),
              transaction.cursorCheckpoint.map({ $0.receiverIdentity == intent.receiverBindingID }) != false else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        try verifyBeforeACK(transaction, itemID: intent.itemID)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        try acknowledgeProjectionPayload(itemID: intent.itemID, receiverBindingID: intent.receiverBindingID)
        #endif
        transactions[index] = transaction.recordingDirectAcknowledgment(for: intent.itemID, sleepChecked: false)
        transactions[index].directSleepCleanupIntent = intent
        guard let record = transactions[index].finalizationRecord else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        try persistEnqueueTransactions(transactions, onPublished: onNewAcceptance)
        return record
    }

    func finishDirectSleepCleanup(_ intent: DirectSleepCleanupIntent, for record: FileOutboxFinalizationRecord) throws {
        try requireUploadAdmission()
        var transactions = try loadEnqueueTransactions()
        guard let index = transactions.firstIndex(where: { $0.finalizationRecord == record }),
              transactions[index].directSleepCleanupIntent == intent else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        transactions[index].directSleepCleanupIntent = nil
        transactions[index] = transactions[index].recordingDirectAcknowledgment(for: intent.itemID, sleepChecked: true)
        try persistEnqueueTransactions(transactions)
    }

    // A new durable ACK is observable even if this call later throws during cleanup.
    func recordDirectUploadAcceptance(
        itemID: String,
        receiverIdentity: String,
        sleepChecked: Bool = false,
        onNewAcceptance: () -> Void
    ) throws -> FileOutboxFinalizationRecord? {
        try requireUploadAdmission()
        guard Self.isSafeItemID(itemID), !receiverIdentity.isEmpty else {
            throw ReceiverOutboxIdentityError.missingReceiverIdentity
        }
        if try nutritionCollectionOwner(itemID) != itemID {
            try requireDirectRetirementAllowed(itemID: itemID)
            try recordNutritionChildAcceptance(
                itemID: itemID, receiverIdentity: receiverIdentity, onNewAcceptance: onNewAcceptance
            )
            return try directFinalizationRecordReady(receiverIdentity: receiverIdentity)
        }
        var transactions = try loadEnqueueTransactions()
        // A checked plain upload needs the same durable ACK boundary as an
        // upload with a cursor. Its record carries no cursor or retirements.
        if sleepChecked, !transactions.contains(where: { $0.entries.contains(where: { $0.id == itemID }) }),
           let entry = try loadManifest()?.entries.first(where: { $0.id == itemID }) {
            let index = transactions.firstIndex(where: { $0.entries[0].sequence > entry.sequence })
                ?? transactions.endIndex
            transactions.insert(EnqueueTransaction(
                version: EnqueueTransaction.currentVersion, entries: [entry], cursorCheckpoint: nil
            ), at: index)
        }
        if let transactionIndex = transactions.firstIndex(where: {
            (sleepChecked || $0.finalizationRecord != nil) && $0.entries.contains(where: { $0.id == itemID })
        }) {
            let transaction = transactions[transactionIndex]
            guard transaction.entries.allSatisfy({
                $0.receiverIdentity == receiverIdentity
            }), transaction.cursorCheckpoint?.receiverIdentity
                == receiverIdentity || transaction.cursorCheckpoint == nil else {
                throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
            }
            let isNewAcceptance = !transaction.directAcknowledgedIDs.contains(itemID)
            if isNewAcceptance {
                try requireDirectRetirementAllowed(itemID: itemID)
                try verifyBeforeACK(transaction, itemID: itemID)
            }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            if transaction.direct == nil {
                try acknowledgeProjectionPayload(itemID: itemID, receiverBindingID: receiverIdentity)
            }
            #endif
            let updated = transaction.recordingDirectAcknowledgment(for: itemID, sleepChecked: sleepChecked)
            if updated != transaction {
                transactions[transactionIndex] = updated
                try persistEnqueueTransactions(transactions) {
                    if isNewAcceptance { onNewAcceptance() }
                }
            }
            let manifest = try reconciledManifest()
            guard try canFinalizeNutritionIndependentTransaction(transactionIndex, in: transactions),
                  updated.entries.allSatisfy({
                      updated.directAcknowledgedIDs.contains($0.id)
                          || nutritionCollectionAccepted($0.id, in: manifest, includingVerifiedACK: false)
                  }) else {
                return nil
            }
            return updated.finalizationRecord
        }
        guard let item = try pendingItem(id: itemID) else {
            // A replayed successful callback may follow durable local retirement.
            return nil
        }
        guard item.receiverIdentity == receiverIdentity else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        try markUploaded(item, onPayloadRemoved: onNewAcceptance)
        return nil
    }

    public func directFinalizationRecordReady(
        receiverIdentity: String
    ) throws -> FileOutboxFinalizationRecord? {
        try directFinalizationRecordReady(receiverIdentity: receiverIdentity) { _, _, _ in true }
    }

    func directFinalizationRecordReady(
        receiverIdentity: String,
        where accepts: (FileOutboxFinalizationRecord, Set<String>, DirectSleepCleanupIntent?) -> Bool
    ) throws -> FileOutboxFinalizationRecord? {
        try requireUploadAdmission()
        let manifest = try reconciledManifest()
        let transactions = try loadEnqueueTransactions()
        for (index, transaction) in transactions.enumerated() {
            guard let finalizationRecord = transaction.finalizationRecord,
                  accepts(finalizationRecord, transaction.uncheckedDirectAcknowledgmentIDs, transaction.directSleepCleanupIntent),
                  transaction.entries.allSatisfy({ $0.receiverIdentity == receiverIdentity }),
                  finalizationRecord.cursorCheckpoint?.receiverIdentity
                    == receiverIdentity || finalizationRecord.cursorCheckpoint == nil,
                  transaction.entries.allSatisfy({
                      transaction.directAcknowledgedIDs.contains($0.id)
                          || nutritionCollectionAccepted($0.id, in: manifest, includingVerifiedACK: false)
                  }),
                  try canFinalizeNutritionIndependentTransaction(index, in: transactions) else {
                continue
            }
            return finalizationRecord
        }
        return nil
    }

    func canFinalizeNutritionIndependentTransaction(
        _ index: Int, in transactions: [EnqueueTransaction]
    ) throws -> Bool {
        guard index > 0 else { return true }
        let target = transactions[index]
        for previous in transactions.prefix(index) {
            guard previous.directSleepCleanupIntent == nil else { return false }
            guard previous.entries.allSatisfy({
                $0.receiverIdentity == target.entries.first?.receiverIdentity
            }) else { return false }
            if oversizedEnqueue[previous.entries[0].id] != nil {
                guard let ledger = target.direct, let keys = try stagedKeys(for: previous),
                      keys.isDisjoint(with: ledger.keys) else { return false }
                continue
            }
            if let left = previous.direct, let right = target.direct {
                guard left.isIndependent(of: right) else { return false }
                continue
            }
            if previous.checkpoints.contains(where: { left in
                target.checkpoints.contains { $0.sourceKey == left.sourceKey && $0.cursorKind == left.cursorKind }
            }) { return false }
            if !Set(previous.pendingGenerationRetirements?.keys.map { $0 } ?? [])
                .isDisjoint(with: target.pendingGenerationRetirements?.keys.map { $0 } ?? []) {
                return false
            }
            // A checked oversized predecessor can release an independent
            // sealed transaction. The predecessor itself earns no progress.
            for entry in previous.entries where !previous.directAcknowledgedIDs.contains(entry.id) {
                if let split = try loadManifest()?.nutritionSplits?.first(where: { $0.parentID == entry.id }),
                   !split.supportedAccepted {
                    return false
                }
                guard let item = try pendingItem(id: entry.id) else { return false }
                guard let prepared = try preparedNutritionPayload(for: item) else { return false }
                if !prepared.containsNutrition {
                    guard let ledger = target.direct,
                          let keys = blockedLegacyKeys(prepared, transaction: previous),
                          keys.isDisjoint(with: ledger.keys) else { return false }
                }
            }
        }
        return true
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    // Keep reading v3 keys in place. A failed attempt cannot consume an ACK.
    // An offered Steps turn alone does not prove a successful raw upload.
    struct RepairState {
        var rawAcknowledged: [String: Int] = [:]
        var outstanding = Set<String>()
    }

    // The same v3 map holds ACKed changes and conclusive no-change reads.
    // Persist before the next budget check so a single-query grant can make progress.
    func confirmUnchangedRaw(type: String, binding: String, connection: String, generation: Int) throws {
        var manifest = try reconciledManifest()
        let proof = RawProjectionTurn(binding: binding, connection: connection, generation: generation)
        if manifest.dailyQuantityTurns == nil { manifest.dailyQuantityTurns = [:] }
        manifest.dailyQuantityTurns?[type] = proof
        try persistManifest(manifest)
    }

    func repairState(binding: String, connection: String) throws -> RepairState {
        var result = RepairState()
        guard let manifest = try loadManifest() else { return result }
        let prefix = binding + "\n" + HealthBridgeAppleHealthSource.phone.sourceKey + "\n"
        for (key, intervals) in manifest.projectionRepairs ?? [:] where key.hasPrefix(prefix) && !intervals.isEmpty {
            result.outstanding.insert(String(key.dropFirst(prefix.count)))
        }
        var proofs = manifest.dailyQuantityTurns ?? [:]
        if let legacy = manifest.rawStepsTurn, proofs["steps"] == nil { proofs["steps"] = legacy }
        if let offer = manifest.offeredDailyTurn, offer.binding == binding, offer.connection == connection {
            result.outstanding.insert("steps")
        }
        for (type, proof) in proofs where proof.binding == binding && proof.connection == connection && proof.generation > 0 {
            result.rawAcknowledged[type] = proof.generation
            result.outstanding.insert(type)
        }
        for proof in manifest.mailboxDailyProjectionTurns ?? [] where proof.receiverIdentity == binding
            && proof.connectionGeneration == connection {
            result.rawAcknowledged[proof.typeCode] = proof.observerGeneration
            result.outstanding.insert(proof.typeCode)
        }
        return result
    }

    #endif

    // Keep immutable bytes after rejection. A manual retry can prove a
    // corrected receiver. Auth failures apply to this entire connection.
    func recordDirectFailure(itemID: String, generation: String, status: Int?, now: Date = Date()) throws {
        var manifest = try reconciledManifest()
        let owner = try nutritionCollectionOwner(itemID)
        guard manifest.entries.contains(where: { $0.id == owner }) else { return }
        var retries = manifest.directRetries ?? [:]
        let existing = retries[itemID]
        let attempts = min(6, max(0, existing?.attempts ?? 0)) + 1
        let permanent = status.map { (400..<500).contains($0) && ![408, 409, 425, 429].contains($0) } ?? false
        let delay = TimeInterval(30 << (attempts - 1))
        retries[itemID] = DirectRetry(
            connection: generation, attempts: attempts,
            eligibleAfter: permanent ? nil : now.addingTimeInterval(delay),
            auth: status == 401 || status == 403,
            uncertain: status == nil || (!permanent && existing?.uncertain == true)
        )
        manifest.directRetries = retries
        try persistManifest(manifest)
    }

    // A lost callback cannot prove the original mixed body was rejected.
    // Retry that exact parent without treating the missing owner as an ACK.
    func preserveUnconfirmedParent(itemID: String, binding: String, generation: String) throws {
        var manifest = try reconciledManifest()
        guard manifest.entries.contains(where: {
            $0.id == itemID && $0.receiverIdentity == binding
        }) else { return }
        var retries = manifest.directRetries ?? [:]
        let existing = retries[itemID]
        retries[itemID] = DirectRetry(
            connection: generation, attempts: existing?.attempts ?? 0,
            eligibleAfter: existing == nil ? .distantPast : existing?.eligibleAfter,
            auth: existing?.auth ?? false, uncertain: true
        )
        manifest.directRetries = retries
        try persistManifest(manifest)
    }

    // Rejected files still participate in every dependency scan. Only the
    // collection budget can set them aside, never an auth or uncertain hold.
    func rejectedDirectPredecessors(generation: String) throws -> [String: String] {
        let retries = try loadManifest()?.directRetries ?? [:]
        var rejected: [String: String] = [:]
        for (id, retry) in retries where retry.connection == generation && retry.eligibleAfter == nil
            && !retry.auth && !retry.uncertain {
            rejected[id] = id
        }
        guard !rejected.isEmpty else { return [:] }
        // The Direct window fences every later piece with the same ledger
        // keys. Never extend the allowance to earlier pieces or other groups.
        for transaction in try loadEnqueueTransactions() {
            guard let ledger = transaction.direct, ledger.connection == generation, !ledger.keys.isEmpty,
                  let first = transaction.entries.firstIndex(where: { rejected[$0.id] != nil }) else { continue }
            for entry in transaction.entries.dropFirst(first + 1) where retries[entry.id] == nil {
                rejected[entry.id] = transaction.entries[first].id
            }
        }
        return rejected
    }

    func uncertainDirectParents() throws -> Set<String> {
        Set(try loadManifest()?.directRetries?.compactMap { $0.value.uncertain || $0.value.auth ? $0.key : nil } ?? [])
    }

    enum DirectHold: Equatable, CaseIterable { case credentials, rejected, oversized, legacyLedger, sleepGeneration, legacyReceipt }

    func stagedBlockers(
        in transactions: [EnqueueTransaction], binding: String, before sequence: UInt64 = .max
    ) throws -> Set<String>? {
        var keys = Set<String>()
        for transaction in transactions where transaction.entries[0].sequence < sequence
            && oversizedEnqueue[transaction.entries[0].id] != nil {
            guard transaction.entries.allSatisfy({ $0.receiverIdentity == binding }),
                  transaction.checkpoints.allSatisfy({ $0.receiverIdentity == binding }),
                  let inventory = try stagedKeys(for: transaction) else { return nil }
            keys.formUnion(inventory)
        }
        return keys
    }

    func stagedDirectTypes(for binding: String) throws -> Set<String>? {
        guard hasStagedSizeHold else { return [] }
        guard let keys = try stagedBlockers(in: loadEnqueueTransactions(), binding: binding) else { return nil }
        return Set(keys.compactMap { $0.hasPrefix("type:") ? String($0.dropFirst(5)) : nil })
    }

    func entriesBeyondStagedHold(
        in manifest: SequenceManifest, transactions: [EnqueueTransaction]
    ) throws -> Set<String> {
        guard let first = oversizedEnqueue.values.min() else { return [] }
        var admitted = Set<String>()
        // Split children occupy their parent's logical position.
        for split in manifest.nutritionSplits ?? [] where manifest.entries.contains(where: {
            $0.id == split.parentID && $0.sequence < first
        }) {
            admitted.insert(split.supportedID)
            admitted.insert(split.remainderID)
        }
        guard !manifest.isMailbox else { return admitted }
        var blocked = Set<String>()
        for transaction in transactions where transaction.entries[0].sequence > first {
            let entry = transaction.entries[0]
            guard oversizedEnqueue[entry.id] == nil, let direct = transaction.direct else { continue }
            guard let binding = entry.receiverIdentity,
                  let keys = try stagedBlockers(in: transactions, binding: binding, before: entry.sequence)
            else { break }
            blocked.formUnion(keys)
            if blocked.isDisjoint(with: direct.keys) {
                admitted.formUnion(transaction.entries.map(\.id))
            } else {
                blocked.formUnion(direct.keys)
            }
        }
        return admitted
    }

    // Both scheduling and ACK recovery must use the same dependency set.
    // Multi-file legacy transactions lack a complete per-file inventory.
    private func blockedLegacyKeys(
        _ prepared: PreparedNutritionPayload, transaction: EnqueueTransaction?
    ) -> Set<String>? {
        guard var keys = prepared.oversizedDependencies else { return nil }
        guard let transaction else { return keys }
        guard transaction.direct == nil, transaction.entries.count == 1,
              transaction.directSleepCleanupIntent == nil else { return nil }
        for checkpoint in transaction.checkpoints { keys.insert("cursor:" + checkpoint.cursorKind) }
        for (type, _) in transaction.pendingGenerationRetirements ?? [:] { keys.insert("type:" + type) }
        return keys
    }

    func exceedsDirectLimit(_ item: FileOutboxItem) throws -> Bool {
        try NutritionPayloadRevision(item.fileURL).size > BatchPayloadLimit.direct
    }

    // Inspect eventual eligibility without consuming a probe turn. Temporary
    // cooldowns still need a wake. Permanent holds require corrective action.
    func directHold(_ items: [FileOutboxItem], generation: String, receiptIDs: Set<String> = []) throws -> DirectHold? {
        if items.isEmpty {
            if !oversizedEnqueue.isEmpty { return .oversized }
            return receiptIDs.isEmpty ? nil : .legacyReceipt
        }
        guard let manifest = try loadManifest() else { return nil }
        let transactions = try loadEnqueueTransactions()
        if let head = items.first, transactions.contains(where: { transaction in
            transaction.direct?.holdsSleep(for: generation) == true && transaction.entries.contains { $0.id == head.id }
        }) { return .sleepGeneration }
        let held = (manifest.directRetries ?? [:]).filter { $0.value.connection == generation && $0.value.eligibleAfter == nil }
        if held.values.contains(where: \.auth) { return .credentials }
        let oversized = try !oversizedEnqueue.isEmpty || items.contains(where: exceedsDirectLimit)
        guard oversized || !held.isEmpty || !receiptIDs.isEmpty else { return nil }
        let reason: DirectHold = oversized ? .oversized : (held.isEmpty ? .legacyReceipt : .rejected)
        let owned = receiptIDs.intersection(items.map(\.id))
        func hasWindow(_ candidates: [FileOutboxItem]) throws -> Bool {
            try !directUploadWindow(candidates, generation: generation, owned: owned, limit: 1,
                                    now: .distantFuture, accountForProbe: false, beforeNutritionSelection: items).isEmpty
        }

        // A cold, unsplit legacy prefix may hide an independent workout.
        // Let the next grant prepare its cursor and capability evidence.
        let needsSelection = manifest.nutritionSplits?.isEmpty == false || items.contains {
            preparedNutritionPayloads[$0.id]?.containsNutrition == true
        }
        if !needsSelection {
            // An independent ACK may outlive its file. Allow one cold pass to
            // rebuild the held predecessor's keys before declaring a size hold.
            let needsACKRecovery = oversized && transactions.contains {
                $0.direct != nil && ($0.directSleepCleanupIntent != nil ||
                    $0.directAcknowledgedIDs.count == $0.entries.count)
            }
            if items.count > 1 || needsACKRecovery, manifest.entries.contains(where: {
                $0.directPayloadSHA256 == nil && preparedNutritionPayloads[$0.id] == nil
            }) { return nil }
            return try hasWindow(items) ? nil : reason
        }
        guard let binding = items.first?.receiverIdentity else { return nil }
        let ids = Set(items.map(\.id))
        let evidence = lastNutritionSelection
        let support: NutritionSupport
        if let evidence, evidence.binding == binding, evidence.generation == generation,
           ids.isSubset(of: evidence.itemIDs) {
            support = evidence.support
        } else {
            support = .unknown
        }
        func eligible(_ support: NutritionSupport) throws -> Bool {
            try hasWindow(preparedNutritionItems(for: binding, support: support, admittedItemIDs: ids,
                                                 protectedItemIDs: owned, mailbox: false))
        }
        do {
            if try eligible(support) { return nil }
            // Discovery failed. Only request another bounded wake if a fresh
            // declaration of support could make actual delivery possible.
            if support == .unknown, try eligible(.supported) { return nil }
            return reason
        } catch is CancellationError {
            return nil
        }
    }

    /// Scan in sequence order, including *blocked* predecessors. Otherwise a
    /// later file could overtake a waiting multi-key transaction through a
    /// dependency the live owner doesn't itself carry.
    func directUploadWindow(
        _ items: [FileOutboxItem], generation: String, owned: Set<String>, limit: Int, now: Date = Date(),
        accountForProbe: Bool = true, beforeNutritionSelection: [FileOutboxItem]? = nil
    ) throws -> [FileOutboxItem] {
        guard limit > 0 else { return [] }
        // Nutrition selection already fenced withheld cursors. Drop an owner
        // only when the original queue proves it was a dietary payload.
        let selectedIDs = Set(items.map(\.id))
        if let original = beforeNutritionSelection, !owned.isEmpty {
            guard owned.isSubset(of: original.map(\.id)) else { return [] }
            for item in original where owned.contains(item.id) && !selectedIDs.contains(item.id) {
                guard try preparedNutritionPayload(for: item)?.containsNutrition == true else { return [] }
            }
        } else if !owned.isSubset(of: selectedIDs) {
            return []
        }
        let owned = owned.intersection(selectedIDs)
        var manifest = try reconciledManifest()
        let retries = (manifest.directRetries ?? [:]).filter { $0.value.connection == generation }
        guard !retries.values.contains(where: \.auth) else { return [] }
        func eligible(_ id: String) -> Bool {
            guard let retry = retries[id] else { return true }
            guard let after = retry.eligibleAfter else { return false }
            return after <= now || after.timeIntervalSince(now) > 1_920
        }
        let transactions = try loadEnqueueTransactions()
        var ledgers: [String: DirectUploadLedger] = [:]
        var blocked = Set<String>()
        for transaction in transactions {
            guard let ledger = transaction.direct else { continue }
            if transaction.directAcknowledgedIDs.count == transaction.entries.count {
                blocked.formUnion(ledger.keys)
            }
            for entry in transaction.entries { ledgers[entry.id] = ledger }
        }
        var changes: [FileOutboxItem] = []
        var probe: FileOutboxItem?
        var probeOwned = false
        for (index, item) in items.enumerated() {
            guard let ledger = ledgers[item.id] else {
                if try exceedsDirectLimit(item) {
                    let transaction = transactions.first { $0.entries.contains { $0.id == item.id } }
                    guard !owned.contains(item.id), let prepared = try preparedNutritionPayload(for: item),
                          let keys = blockedLegacyKeys(prepared, transaction: transaction) else { break }
                    blocked.formUnion(keys)
                    continue
                }
                // Unproven and capability-held files remain FIFO barriers.
                if index == 0, owned.isEmpty, eligible(item.id) { return [item] }
                break
            }
            let ready = blocked.isDisjoint(with: ledger.keys)
            // The prefix is already Receiver-bound. After a generation change
            // lease only its head, serially, under the current connection.
            guard ledger.connection == generation else {
                if index == 0, owned.isEmpty, ready, eligible(item.id), !ledger.holdsSleep(for: generation),
                   try !exceedsDirectLimit(item) { return [item] }
                break
            }
            blocked.formUnion(ledger.keys)
            if owned.contains(item.id) {
                probeOwned = probeOwned || ledger.probe
            } else if ready, eligible(item.id), try !exceedsDirectLimit(item) {
                if ledger.probe {
                    if probe == nil { probe = item }
                } else {
                    changes.append(item)
                }
            }
        }
        // Keep two slots free for changes even if many probes are queued.
        if !probeOwned, let probe {
            var waits = manifest.probeDeferrals ?? [:]
            let age = waits[probe.id] ?? 0
            if changes.count >= limit && age < 3 {
                waits[probe.id] = age + 1
            } else {
                changes.insert(probe, at: min(limit - 1, changes.count))
                waits[probe.id] = nil
            }
            if accountForProbe, waits != manifest.probeDeferrals ?? [:] {
                manifest.probeDeferrals = waits
                try persistManifest(manifest)
            }
        }
        return Array(changes.prefix(limit))
    }

    public func uploadablePendingItems(for receiverIdentity: String) throws -> [FileOutboxItem] {
        try requireUploadAdmission()
        #if !HEALTH_BRIDGE_MAILBOX_QA
        try ReceiverSettingsStore.requireEnrolledBinding(receiverIdentity)
        #endif
        guard !receiverIdentity.isEmpty else {
            throw ReceiverOutboxIdentityError.missingReceiverIdentity
        }
        let manifest = try reconciledManifest()
        let items = try pendingItems(in: manifest)
        if items.isEmpty, !oversizedEnqueue.isEmpty { throw BatchSizeError.oversizedPendingUpload }
        guard let first = items.first else { return [] }
        guard let oldestReceiverIdentity = first.receiverIdentity else {
            throw ReceiverOutboxIdentityError.unknownReceiverIdentity
        }
        guard oldestReceiverIdentity == receiverIdentity else {
            throw ReceiverOutboxIdentityError.oldestItemBelongsToDifferentReceiver
        }
        let uploadable = try pendingItemsBeforeDirectSleepCleanup(items)
            .prefix { $0.receiverIdentity == receiverIdentity }.map { $0 }
        // Reconciliation has already matched every envelope artifact to
        // the same manifest. Reuse that snapshot for the full prefix.
        let intent = try loadMailboxEnvelopeFinalizationIntent()?.itemID
        guard uploadable.allSatisfy({ $0.mailboxBinding == nil && $0.deliveryState == nil && $0.id != intent }) else {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
        return uploadable
    }

    func pendingItemsBeforeDirectSleepCleanup(_ items: [FileOutboxItem]) throws -> [FileOutboxItem] {
        // Use the retained transaction's position even if an older writer already
        // removed the accepted payload and only the cleanup intent remains.
        guard let barrier = try loadEnqueueTransactions().lazy.compactMap({ transaction in
            transaction.directSleepCleanupIntent.flatMap { intent in
                transaction.entries.first { $0.id == intent.itemID }?.sequence
            }
        }).first else { return items }
        let earlierIDs = Set(try loadManifest()?.entries.compactMap {
            $0.sequence < barrier ? $0.id : nil
        } ?? [])
        return Array(items.prefix { earlierIDs.contains($0.id) })
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    func noteDirectHandoff(_ ids: Set<String>, generation: String) {
        guard automaticSyncDiagnosticStore.timingEnabled, !ids.isEmpty,
              let transactions = try? loadEnqueueTransactions() else { return }
        for transaction in transactions {
            guard let ledger = transaction.direct, ledger.connection == generation else { continue }
            for entry in transaction.entries where ids.contains(entry.id) {
                automaticSyncDiagnosticStore.measure(.handoff, types: ledger.types, now: Date())
            }
        }
    }
    #endif

    func directScheduleEvidence(_ items: [FileOutboxItem], generation: String, now: Date) throws
        -> (leased: Set<String>, due: Date?) {
        let ids = Set(items.map(\.id))
        var leased = Set<String>()
        for transaction in try loadEnqueueTransactions() where transaction.entries.contains(where: { ids.contains($0.id) }) {
            leased.formUnion(transaction.direct?.types ?? [])
            leased.formUnion(transaction.pendingGenerationRetirements?.keys.map { $0 } ?? [])
        }
        let retries = try loadManifest()?.directRetries ?? [:]
        let dates = ids.compactMap { id -> Date? in
            guard let retry = retries[id], retry.connection == generation,
                  let after = retry.eligibleAfter, after > now, after.timeIntervalSince(now) <= 1_920 else { return nil }
            return after
        }
        let waiting = !dates.isEmpty && ids.allSatisfy {
            guard let retry = retries[$0], retry.connection == generation else { return false }
            return retry.eligibleAfter.map { $0 > now && $0.timeIntervalSince(now) <= 1_920 } ?? true
        }
        return (leased, waiting ? dates.min() : nil)
    }

    func directSealedItemIDs() throws -> Set<String> {
        Set(try loadEnqueueTransactions().filter { $0.direct != nil }.flatMap { $0.entries.map(\.id) })
    }

    public func pendingItem(id: String) throws -> FileOutboxItem? {
        guard id == URL(fileURLWithPath: id).lastPathComponent, !id.isEmpty else {
            return nil
        }
        return try pendingItems().first { $0.id == id }
    }

    func verifyDigest(_ url: URL, _ digest: String) throws {
        guard Self.sha256(try Data(contentsOf: url)) == digest else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
    }

    private func checkedDirectPayload(_ item: FileOutboxItem, read: () throws -> Data) throws -> Data {
        try requireUploadAdmission()
        guard oversizedEnqueue[item.id] == nil,
              try !exceedsDirectLimit(item) else {
            throw BatchSizeError.oversizedPendingUpload
        }
        let bytes = try read()
        guard bytes.count <= BatchPayloadLimit.direct else { throw BatchSizeError.oversizedPendingUpload }
        return bytes
    }

    func payloadForDirectLease(_ item: FileOutboxItem, generation: String) throws -> Data {
        try checkedDirectPayload(item) { try directLeaseBytes(item, generation: generation) }
    }

    private func directLeaseBytes(_ item: FileOutboxItem, generation: String) throws -> Data {
        let transactions = try loadEnqueueTransactions()
        if let transaction = transactions.first(where: { $0.entries.contains { $0.id == item.id } }),
           let entry = transaction.entries.first(where: { $0.id == item.id }), transaction.direct != nil {
            let bytes = try verifiedDirectBytes(item.fileURL, entry: entry, transaction: transaction)
            // Manual retry bypasses the automatic selection window.
            guard transaction.direct?.holdsSleep(for: generation) != true else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            return bytes
        }
        return try Data(contentsOf: item.fileURL)
    }

    func verifiedDirectBytes(
        _ url: URL, entry: SequenceEntry, transaction: EnqueueTransaction
    ) throws -> Data {
        let revision = try NutritionPayloadRevision(url)
        let bytes = try Data(contentsOf: url)
        observeDirectPayloadHash(bytes.count)
        guard let direct = transaction.direct, Self.sha256(bytes) == entry.directPayloadSHA256 else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if transaction.entries.count == 1 {
            try direct.validate(payloads: [bytes])
        } else {
            try direct.validatePiece(bytes, last: entry.id == transaction.entries.last?.id)
        }
        guard try NutritionPayloadRevision(url) == revision else { throw CancellationError() }
        return bytes
        #else
        throw SequenceError.invalidManifest
        #endif
    }

    private func verifyBeforeACK(_ transaction: EnqueueTransaction, itemID: String) throws {
        guard transaction.direct != nil, let entry = transaction.entries.first(where: { $0.id == itemID }) else { return }
        _ = try verifiedDirectBytes(finalPayloadURL(for: itemID), entry: entry, transaction: transaction)
    }

    #if !HEALTH_BRIDGE_MAILBOX_QA
    // Rejection and source migration invalidate exactly the pending Sleep
    // journal bytes. They do not confer ACK, anchor or generation credit.
    func invalidateSleep(_ item: FileOutboxItem, matching pending: SleepSyncPendingTransition) throws {
        try requireUploadAdmission()
        try requireDirectRetirementAllowed(itemID: item.id)
        guard item.receiverIdentity == pending.receiverBindingID,
              try pendingItem(id: item.id) == item,
              try Data(contentsOf: item.fileURL) == pending.payload else {
            throw FileOutboxCursorCheckpointError.checkpointMismatch
        }
        var transactions = try loadEnqueueTransactions()
        if let index = transactions.firstIndex(where: { $0.entries.contains { $0.id == item.id } }) {
            let transaction = transactions[index]
            guard transaction.permitsSleepInvalidation,
                  transaction.direct?.connection == nil || transaction.direct?.connection == pending.connectionGeneration
            else { throw FileOutboxCursorCheckpointError.pendingCommit }
            transactions[index].invalidatedSleepDigest = Self.sha256(pending.payload)
            try persistEnqueueTransactions(transactions)
        } else {
            try removeIfExists(item.fileURL)
        }
        _ = try reconciledManifest()
    }
    #endif

    public func markUploaded(_ item: FileOutboxItem) throws {
        try markUploaded(item, onPayloadRemoved: {})
    }

    private func markUploaded(_ item: FileOutboxItem, onPayloadRemoved: () -> Void) throws {
        try requireDirectRetirementAllowed(itemID: item.id)
        let owner = try nutritionCollectionOwner(item.id)
        guard Self.isSafeItemID(item.id), item.fileURL == finalPayloadURL(for: item.id),
              try !loadEnqueueTransactions().contains(where: {
                  $0.finalizationRecord != nil && $0.entries.contains { $0.id == owner }
              }) else {
            throw FileOutboxCursorCheckpointError.pendingCommit
        }
        if let identity = item.receiverIdentity {
            try recordNutritionChildAcceptance(itemID: item.id, receiverIdentity: identity)
        }
        #if !HEALTH_BRIDGE_MAILBOX_QA
        if let identity = item.receiverIdentity {
            try acknowledgeProjectionPayload(itemID: item.id, receiverBindingID: identity)
        }
        #endif
        if fileManager.fileExists(atPath: item.fileURL.path) {
            try fileManager.removeItem(at: item.fileURL)
            onPayloadRemoved()
        }
        _ = try reconciledManifest()
    }

    func requireDirectRetirementAllowed(itemID: String) throws {
        let current = try reconciledManifest().entries.first { $0.id == itemID }
        let hasMailboxBinding = current?.mailboxBinding != nil
        let hasDeliveryState = current?.deliveryState != nil
        let hasEnvelope = try hasEnvelopeArtifact(for: itemID)
        let hasIntent = try loadMailboxEnvelopeFinalizationIntent()?.itemID == itemID
        if hasMailboxBinding || hasDeliveryState || hasEnvelope || hasIntent {
            throw FileOutboxMailboxError.mailboxArtifactsRequireHold
        }
    }

    public func flushPending(
        receiverIdentity: String,
        upload: (FileOutboxItem, Data) async throws -> Void
    ) async throws -> FileOutboxFlushSummary {
        let items = try uploadablePendingItems(for: receiverIdentity)
        let progressItems = Set(try loadEnqueueTransactions()
            .filter { $0.finalizationRecord != nil }
            .flatMap { $0.entries.map(\.id) })
        var attemptedCount = 0
        var uploadedCount = 0
        var failedItemIDs: [String] = []
        var failedDescriptions: [String] = []

        for item in items {
            try requireUploadAdmission()
            // This convenience path has no checkpoint finalizer. Stop before
            // sending a file whose acceptance needs a durable ledger ACK.
            guard try !progressItems.contains(nutritionCollectionOwner(item.id)) else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            attemptedCount += 1
            do {
                let payload = try checkedDirectPayload(item) { try Data(contentsOf: item.fileURL) }
                try await upload(item, payload)
                try markUploaded(item)
                #if !HEALTH_BRIDGE_MAILBOX_QA
                noteDiagnosticDelivery(itemID: item.id, outcome: .accepted)
                #endif
                uploadedCount += 1
            } catch {
                #if !HEALTH_BRIDGE_MAILBOX_QA
                noteDiagnosticDelivery(itemID: item.id, outcome: error is CancellationError ? .cancelled : .failed)
                #endif
                failedItemIDs.append(item.id)
                failedDescriptions.append(error.localizedDescription)
                break
            }
        }

        return FileOutboxFlushSummary(
            attemptedCount: attemptedCount,
            uploadedCount: uploadedCount,
            failedItemIDs: failedItemIDs,
            failedDescriptions: failedDescriptions
        )
    }
}
