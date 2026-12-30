import Foundation

public final class OutboxDeliveryCoordinator: MailboxAckDurableFinalizationVerifying {
    public enum Boundary: Equatable, Sendable {
        case beforeStateWrite(OutboxDeliveryPhase)
        case afterStateWrite(OutboxDeliveryPhase)
        case afterEnvelopeFinalization
        case beforeProgressFinalization
        case afterProgressFinalization
        case payloadRetired
        case envelopeRetired
        case beforeAckDeletion
        case afterAckDeletion
    }

    public typealias Fault = (Boundary) throws -> Void

    let outbox: FileOutbox
    let transport: MailboxTransport
    let scanner: MailboxAckScanner
    let ownership: OutboxDeliveryOwnershipV1
    let finalizer: any OutboxDeliveryCommitFinalizing
    let fault: Fault
    let fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?

    public convenience init(
        outbox: FileOutbox,
        transport: MailboxTransport,
        scanner: MailboxAckScanner,
        ownership: OutboxDeliveryOwnershipV1,
        finalizer: any OutboxDeliveryCommitFinalizing,
        fault: @escaping Fault = { _ in }
    ) {
        self.init(
            outbox: outbox,
            transport: transport,
            scanner: scanner,
            ownership: ownership,
            finalizer: finalizer,
            fifoHeadSnapshot: nil,
            fault: fault
        )
    }

    init(
        outbox: FileOutbox,
        transport: MailboxTransport,
        scanner: MailboxAckScanner,
        ownership: OutboxDeliveryOwnershipV1,
        finalizer: any OutboxDeliveryCommitFinalizing,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?,
        fault: @escaping Fault = { _ in }
    ) {
        self.outbox = outbox
        self.transport = transport
        self.scanner = scanner
        self.ownership = ownership
        self.finalizer = finalizer
        self.fifoHeadSnapshot = fifoHeadSnapshot
        self.fault = fault
    }

    public func state(itemID: String) throws -> FileOutboxDeliveryStateV1? {
        if let fifoHeadSnapshot {
            return try outbox.deliveryState(
                for: itemID,
                fifoHeadSnapshot: fifoHeadSnapshot
            )
        }
        return try outbox.deliveryState(for: itemID)
    }

    func pendingItem(itemID: String) throws -> FileOutboxItem? {
        if let fifoHeadSnapshot {
            guard itemID == fifoHeadSnapshot.item.id else { return nil }
            return try outbox.item(for: fifoHeadSnapshot)
        }
        return try outbox.pendingItem(id: itemID)
    }

    @discardableResult
    public func advance(itemID: String) throws -> FileOutboxDeliveryStateV1 {
        try validateCurrentOwnership()
        if try state(itemID: itemID) == nil {
            return try ownedState(itemID: itemID)
        }
        let current = try ownedState(itemID: itemID)
        switch current.phase {
        case .collected:
            _ = try transport.finalizeEnvelope(itemID: itemID)
            try fault(.afterEnvelopeFinalization)
            guard let encrypted = try state(itemID: itemID),
                  encrypted.phase == .encrypted,
                  encrypted.ownership == ownership else {
                throw OutboxDeliveryCoordinatorError.invalidState
            }
            try fault(.afterStateWrite(.encrypted))
            return encrypted
        case .encrypted:
            return try publish(itemID: itemID, current: current)
        case .published:
            return try observe(itemID: itemID, current: current)
        case .providerObserved, .ackVerified, .committedFinalized, .terminalFailure:
            return current
        case .retryableFailure:
            return try resume(itemID: itemID, current: current)
        }
    }

    public func handleDirectHTTPSuccess(
        _ descriptor: DirectUploadCompletionDescriptor
    ) throws -> OutboxDeliveryHTTPCallbackDisposition {
        guard try state(itemID: descriptor.itemID) != nil else {
            return .notMailboxOwned
        }
        return .ignoredMailboxOwned
    }

    func ownedState(itemID: String) throws -> FileOutboxDeliveryStateV1 {
        let pending = try pendingItem(itemID: itemID)
        let retained: FileOutboxItem?
        if pending == nil, fifoHeadSnapshot == nil {
            retained = try outbox.mailboxBoundItemsForAckScanning().first {
                $0.id == itemID
            }
        } else {
            retained = nil
        }
        guard let item = pending ?? retained else {
            throw OutboxDeliveryCoordinatorError.itemUnavailable
        }
        guard item.receiverIdentity == ownership.receiverBindingID else {
            throw OutboxDeliveryCoordinatorError.ownershipMismatch
        }
        guard let current = item.deliveryState else {
            return try persist(
                itemID: itemID,
                expected: nil,
                updated: .stable(.collected, ownership: ownership)
            )
        }
        if current.ownership == nil {
            if current.phase == .encrypted {
                _ = try transport.finalizedEnvelopeID(item: item)
            }
            return try persist(
                itemID: itemID,
                expected: current,
                updated: current.assigning(ownership)
            )
        }
        guard current.ownership == ownership else {
            throw OutboxDeliveryCoordinatorError.ownershipMismatch
        }
        return current
    }

    func validateCurrentOwnership() throws {
        try transport.validateOwnership(ownership)
        let context = scanner.context
        guard ownership.receiverID == context.receiverID,
              ownership.deviceID == context.deviceID,
              ownership.receiverBindingID == context.receiverBindingID,
              ownership.connectionGeneration == context.connectionGeneration,
              ownership.deviceAgreementKeyID == context.deviceAgreementKeyID,
              ownership.deviceSigningKeyID == context.deviceSigningKeyID,
              ownership.receiverAgreementKeyID == context.receiverAgreementKeyID,
              ownership.receiverSigningKeyID == context.receiverSigningKeyID else {
            throw OutboxDeliveryCoordinatorError.ownershipMismatch
        }
    }

    enum PublicationAdvance {
        case advanced(FileOutboxDeliveryStateV1)
        case publication(state: FileOutboxDeliveryStateV1, work: MailboxPublicationWork?)
    }

    func preparePublicationAdvance(
        itemID: String
    ) throws -> PublicationAdvance {
        try validateCurrentOwnership()
        let route = try outbox.readMailboxPublicationRoute(itemID: itemID)
        if let current = route.state,
           current.phase == .published,
           current.ownership == ownership,
           route.pendingItem?.receiverIdentity == ownership.receiverBindingID {
            // Observation reads live artifacts and persists through the existing CAS.
            return .advanced(try observe(itemID: itemID, current: current))
        }
        guard let current = route.state,
              current.phase == .encrypted
                || (current.phase == .retryableFailure && current.retryFrom == .encrypted) else {
            return .advanced(try advance(itemID: itemID))
        }
        let owned = try ownedState(itemID: itemID)
        return .publication(state: owned, work: try transport.preparePublication(itemID: itemID))
    }

    private func publish(
        itemID: String,
        current: FileOutboxDeliveryStateV1
    ) throws -> FileOutboxDeliveryStateV1 {
        try completePublication(
            itemID: itemID,
            current: current,
            result: transport.publishEnvelope(itemID: itemID)
        )
    }

    func completePublication(
        itemID: String,
        current: FileOutboxDeliveryStateV1,
        result: DeliveryTransportResult
    ) throws -> FileOutboxDeliveryStateV1 {
        switch result {
        case .published:
            return try persist(
                itemID: itemID,
                expected: current,
                updated: .stable(.published, ownership: ownership)
            )
        case .retryable:
            return try persist(
                itemID: itemID,
                expected: current,
                updated: .retryable(
                    from: .encrypted,
                    ownership: ownership,
                    code: .publicationRetry
                )
            )
        case .collected, .observed, .committed, .terminal:
            throw OutboxDeliveryCoordinatorError.invalidTransition
        }
    }

    private func observe(
        itemID: String,
        current: FileOutboxDeliveryStateV1
    ) throws -> FileOutboxDeliveryStateV1 {
        guard let item = try pendingItem(itemID: itemID) else {
            throw OutboxDeliveryCoordinatorError.itemUnavailable
        }
        switch try transport.observeEnvelope(item: item) {
        case .observed:
            return try persist(
                itemID: itemID,
                expected: current,
                updated: .stable(.providerObserved, ownership: ownership)
            )
        case .published:
            return current
        case .retryable:
            return try persist(
                itemID: itemID,
                expected: current,
                updated: .retryable(
                    from: .published,
                    ownership: ownership,
                    code: .observationRetry
                )
            )
        case .collected, .committed, .terminal:
            throw OutboxDeliveryCoordinatorError.invalidTransition
        }
    }

    private func resume(
        itemID: String,
        current: FileOutboxDeliveryStateV1
    ) throws -> FileOutboxDeliveryStateV1 {
        switch current.retryFrom {
        case .encrypted:
            return try publish(itemID: itemID, current: current)
        case .published:
            return try observe(itemID: itemID, current: current)
        case .providerObserved:
            return try persist(
                itemID: itemID,
                expected: current,
                updated: .stable(.providerObserved, ownership: ownership)
            )
        case .collected, .ackVerified, .committedFinalized,
             .retryableFailure, .terminalFailure, nil:
            throw OutboxDeliveryCoordinatorError.invalidState
        }
    }

    func persist(
        itemID: String,
        expected: FileOutboxDeliveryStateV1?,
        updated: FileOutboxDeliveryStateV1
    ) throws -> FileOutboxDeliveryStateV1 {
        try fault(.beforeStateWrite(updated.phase))
        let persisted = try outbox.compareAndSetDeliveryState(
            itemID: itemID,
            expected: expected,
            updated: updated,
            fifoHeadSnapshot: fifoHeadSnapshot
        )
        try fault(.afterStateWrite(updated.phase))
        return persisted
    }
}
