import CryptoKit
import Foundation

public enum ProductionMailboxDeliveryError: Error, Equatable, Sendable {
    case inactive
    case invalidIdentity
    case itemUnavailable
}

public enum ProductionMailboxDeliveryPhaseError: Error, Equatable, Sendable {
    case makeComponents
    case loadPending
    case initialAdvance
    case locateAckLane
    case hydrateAck
    case scanAck
    case mapAckItem
    case consumeAck
    case remainingCount

    public var diagnosticCode: String {
        switch self {
        case .makeComponents: "make_components"
        case .loadPending: "load_pending"
        case .initialAdvance: "initial_advance"
        case .locateAckLane: "locate_ack_lane"
        case .hydrateAck: "hydrate_ack"
        case .scanAck: "scan_ack"
        case .mapAckItem: "map_ack_item"
        case .consumeAck: "consume_ack"
        case .remainingCount: "remaining_count"
        }
    }

    fileprivate func forItem(
        _ itemID: String, ownership: OutboxDeliveryOwnershipV1?
    ) -> ProductionMailboxItemDeliveryError {
        ProductionMailboxItemDeliveryError(phase: self, itemID: itemID, ownership: ownership)
    }
}

struct ProductionMailboxItemDeliveryError: Error, Sendable {
    let phase: ProductionMailboxDeliveryPhaseError
    let itemID: String
    let ownership: OutboxDeliveryOwnershipV1?
}

public struct ProductionMailboxDeliverySummary: Equatable, Sendable {
    public let attemptedCount: Int
    let finalizedItemIDs: Set<String>
    public var finalizedCount: Int { finalizedItemIDs.count }
    public let waitingCount: Int
    public let terminalCount: Int
    public let ackCleanupFailureCount: Int
    public let hydration: MailboxAckHydrationReport
    public let scannedFinalCount: Int
    public let scannedByteCount: Int64
    public let ignoredTemporaryCount: Int
    public let quarantine: MailboxAckQuarantineSummary

    public var ackDiagnosticLine: String {
        let counts = Dictionary(grouping: quarantine.records, by: { $0 })
            .mapValues(\.count)
        return "Mailbox ACK diagnostics: hydration eligible=\(hydration.eligibleCandidateCount), "
            + "downloadRequests=\(hydration.requestedDownloadCount), "
            + "remainingUnavailable=\(hydration.remainingUnavailableCount), "
            + "skippedUnverifiableIdentity=\(hydration.skippedUnverifiableIdentityCount); "
            + "scan finalCount=\(scannedFinalCount), byteCount=\(scannedByteCount), "
            + "ignoredTemporaryCount=\(ignoredTemporaryCount); "
            + "cleanupFailures=\(ackCleanupFailureCount); quarantine "
            + "invalidName=\(counts[.invalidName, default: 0]), "
            + "unsafeEntry=\(counts[.unsafeEntry, default: 0]), "
            + "oversize=\(counts[.oversize, default: 0]), "
            + "authenticationFailed=\(counts[.authenticationFailed, default: 0]), "
            + "unknownEnvelope=\(counts[.unknownEnvelope, default: 0]), "
            + "stale=\(counts[.stale, default: 0]), "
            + "bindingConflict=\(counts[.bindingConflict, default: 0]), "
            + "suppressed=\(quarantine.suppressedCount)."
    }
}

struct ProductionMailboxDiagnosticCounts: Equatable, Sendable {
    let hydration: MailboxAckHydrationReport
    let scannedFinalCount: Int
    let scannedByteCount: Int64
}

public enum ProductionMailboxBackgroundPhase: String, Equatable, Sendable {
    case none
    case publishFIFOHead = "publish_fifo_head"
    case reconcileFIFOHeadAcknowledgment = "reconcile_fifo_head_ack"

    var lane: String {
        switch self {
        case .none: "none"
        case .publishFIFOHead: "outbox"
        case .reconcileFIFOHeadAcknowledgment: "acknowledgment"
        }
    }
}

public struct ProductionMailboxBackgroundDeliverySummary: Equatable, Sendable {
    public let phase: ProductionMailboxBackgroundPhase
    public let attemptedCount: Int
    let finalizedItemIDs: Set<String>
    public var finalizedCount: Int { finalizedItemIDs.count }
    public let waitingCount: Int
    public let terminalCount: Int
    public let ackCleanupFailureCount: Int
    public let hydration: MailboxAckHydrationReport
    public let inspectedAcknowledgmentEntryCount: Int
    public let scannedFinalCount: Int
    public let scannedByteCount: Int64
    public let ignoredTemporaryCount: Int
    public let quarantine: MailboxAckQuarantineSummary
    public let nextAcknowledgmentCheckpoint: String?

    public var diagnosticLine: String {
        "Mailbox background delivery: phase=\(phase.rawValue), lane=\(phase.lane), "
            + "attempted=\(attemptedCount), finalized=\(finalizedCount), "
            + "waiting=\(waitingCount), terminal=\(terminalCount), "
            + "hydrated=\(hydration.requestedDownloadCount), "
            + "inspected=\(inspectedAcknowledgmentEntryCount), "
            + "scanned=\(scannedFinalCount), cleanupFailures=\(ackCleanupFailureCount)."
    }
}

// Retry hints live only for the current FIFO head and process. A different
// envelope, connection or newly materialized ACK gets an immediate opportunity.
struct AutomaticMailboxPolicy {
    var thermalState = { ProcessInfo.processInfo.thermalState }
    var uptime = { ProcessInfo.processInfo.systemUptime }

    func admits(attempted: Int, since start: TimeInterval) -> Bool {
        switch thermalState() {
        case .nominal: return attempted < 24 && uptime() - start < 8
        case .fair: return attempted < 4 && uptime() - start < 2
        case .serious, .critical: return false
        @unknown default: return false
        }
    }

    struct Retry {
        let generation: String
        let item: FileOutboxItem
        let delay: TimeInterval
        let deadline: TimeInterval
        let candidate: URL?
        let revision: NutritionPayloadRevision?

        func matches(_ head: FileOutboxItem, generation: String) -> Bool {
            self.generation == generation && item == head
        }

        func unchanged() -> Bool {
            guard let candidate else { return true }
            return (try? NutritionPayloadRevision(candidate, requireRegularFile: true)) == revision
        }
    }

    private(set) var retry: Retry?

    func shouldWait(_ head: FileOutboxItem, generation: String) -> Bool {
        guard let retry, retry.matches(head, generation: generation) else { return false }
        return uptime() < retry.deadline && retry.unchanged()
    }

    mutating func postpone(_ head: FileOutboxItem, generation: String, candidate: URL?) {
        let previous = retry.flatMap { $0.matches(head, generation: generation) ? $0.delay : nil }
        let delay = min(300, (previous ?? 2.5) * 2)
        retry = Retry(
            generation: generation, item: head, delay: delay, deadline: uptime() + delay,
            candidate: candidate,
            revision: candidate.flatMap { try? NutritionPayloadRevision($0, requireRegularFile: true) }
        )
    }

    mutating func reset() { retry = nil }
}

public final class ProductionMailboxDelivery {
    public static let backgroundAcknowledgmentFileLimit = 8

    enum FIFOHeadAcknowledgmentPolicy: Equatable, Sendable {
        case background
        case foregroundCommittedOnly
    }

    private let settingsStore: ReceiverSettingsStore
    private let outbox: FileOutbox
    private let cursorStore: any SyncCursorStoring
    private let proofStore: CoreLaneUploadProofStore?
    private let pendingGenerationStore: BackgroundSyncSettingsStore?
    private let sleepStore: (any SleepSyncManifestStoring)?
    private let keyStore: MailboxKeyStore
    private let componentsFactory: (() throws -> ProductionMailboxComponents)?
    private let receiverClient: ReceiverClient
    private var nutritionSupport = NutritionSupport.unknown
    final class Attempt {
        var candidate: URL?
    }
    var automaticAttempt: Attempt?

    // Receiver 1.4 expires retained deliveries using the ACK modification date.
    // Removing a cloud ACK forces republication and restarts that retention clock.
    var retainsAcknowledgments: (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }
    private let capabilityReadIO: MailboxReceiverCapabilities.IO

    public convenience init(
        settingsStore: ReceiverSettingsStore,
        outbox: FileOutbox,
        cursorStore: any SyncCursorStoring,
        proofStore: CoreLaneUploadProofStore? = nil,
        pendingGenerationStore: BackgroundSyncSettingsStore? = nil,
        sleepStore: (any SleepSyncManifestStoring)? = nil,
        keyStore: MailboxKeyStore = MailboxKeyStore(
            service: HealthBridgeAppIdentity.mailboxKeychainServiceName
        ),
        receiverClient: ReceiverClient = ReceiverClient()
    ) {
        self.init(
            settingsStore: settingsStore,
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: proofStore,
            pendingGenerationStore: pendingGenerationStore,
            sleepStore: sleepStore,
            keyStore: keyStore,
            componentsFactory: nil,
            receiverClient: receiverClient
        )
    }

    init(
        settingsStore: ReceiverSettingsStore,
        outbox: FileOutbox,
        cursorStore: any SyncCursorStoring,
        proofStore: CoreLaneUploadProofStore? = nil,
        pendingGenerationStore: BackgroundSyncSettingsStore? = nil,
        sleepStore: (any SleepSyncManifestStoring)? = nil,
        keyStore: MailboxKeyStore,
        componentsFactory: (() throws -> ProductionMailboxComponents)?,
        receiverClient: ReceiverClient = ReceiverClient(),
        capabilityReadIO: MailboxReceiverCapabilities.IO = .init()
    ) {
        self.settingsStore = settingsStore
        self.outbox = outbox
        self.cursorStore = cursorStore
        self.proofStore = proofStore
        self.pendingGenerationStore = pendingGenerationStore
        self.sleepStore = sleepStore
        self.keyStore = keyStore
        self.componentsFactory = componentsFactory
        self.capabilityReadIO = capabilityReadIO
        self.receiverClient = receiverClient
    }

    public func validateAvailability() throws {
        let components = try makeComponents()
        _ = try components.locate()
    }

    @MainActor
    public func pendingFIFOHeadBackgroundPhase() async throws -> ProductionMailboxBackgroundPhase {
        try await refreshNutritionSupport()
        let components = try backgroundComponents()
        guard let item = try backgroundPendingItems(components: components).first else {
            return .none
        }
        return Self.backgroundPhase(for: item.deliveryState?.phase)
    }

    static func backgroundPhase(
        for phase: OutboxDeliveryPhase?
    ) -> ProductionMailboxBackgroundPhase {
        guard let phase else { return .publishFIFOHead }
        switch phase {
        case .collected, .encrypted, .retryableFailure:
            return .publishFIFOHead
        case .published, .providerObserved, .ackVerified:
            return .reconcileFIFOHeadAcknowledgment
        case .committedFinalized, .terminalFailure:
            return .none
        }
    }

    @MainActor
    public func publishPendingFIFOHead() async throws -> ProductionMailboxBackgroundDeliverySummary {
        do {
            return try await publishPendingFIFOHeadWithOwnership()
        } catch let error as ProductionMailboxItemDeliveryError {
            throw error.phase
        }
    }

    @MainActor
    func publishPendingFIFOHeadWithOwnership() async throws -> ProductionMailboxBackgroundDeliverySummary {
        try Task.checkCancellation()
        try await refreshNutritionSupport()
        let receiverGeneration = settingsStore.receiverSettingsGenerationToken
        let components = try backgroundComponents()
        let items = try backgroundPendingItems(components: components)
        guard let item = items.first else {
            return backgroundSummary(
                phase: .publishFIFOHead,
                attemptedCount: 0,
                waitingCount: 0
            )
        }
        let deliveryCoordinator: OutboxDeliveryCoordinator
        var ownership = item.deliveryState?.ownership
        do {
            deliveryCoordinator = try await coordinator(components: components, itemID: item.id)
            ownership = deliveryCoordinator.ownership
            var terminalCount = 0
            for _ in 0 ..< 4 {
                try Task.checkCancellation()
                let state = try await advanceForPublication(
                    deliveryCoordinator,
                    itemID: item.id,
                    components: components,
                    receiverGeneration: receiverGeneration
                )
                switch state.phase {
                case .collected, .encrypted, .published:
                    continue
                case .terminalFailure:
                    terminalCount = 1
                case .providerObserved, .ackVerified, .committedFinalized,
                     .retryableFailure:
                    break
                }
                break
            }
            return backgroundSummary(
                phase: .publishFIFOHead,
                attemptedCount: 1,
                waitingCount: items.count,
                terminalCount: terminalCount
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.initialAdvance.forItem(item.id, ownership: ownership)
        }
    }

    @MainActor
    public func reconcilePendingFIFOHeadAcknowledgment(
        afterAcknowledgmentCheckpoint: String?,
        maximumAcknowledgmentFiles: Int = ProductionMailboxDelivery
            .backgroundAcknowledgmentFileLimit
    ) async throws -> ProductionMailboxBackgroundDeliverySummary {
        do {
            return try await reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: afterAcknowledgmentCheckpoint,
                maximumAcknowledgmentFiles: maximumAcknowledgmentFiles,
                policy: .background,
                onNewFinalization: { _ in }
            )
        } catch let error as ProductionMailboxItemDeliveryError {
            throw error.phase
        }
    }

    @MainActor
    func reconcilePendingFIFOHeadAcknowledgment(
        afterAcknowledgmentCheckpoint: String?,
        maximumAcknowledgmentFiles: Int = ProductionMailboxDelivery.backgroundAcknowledgmentFileLimit,
        policy: FIFOHeadAcknowledgmentPolicy = .background,
        onNewFinalization: @MainActor (OutboxDeliveryOwnershipV1) -> Void
    ) async throws -> ProductionMailboxBackgroundDeliverySummary {
        try Task.checkCancellation()
        if policy == .background {
            try await refreshNutritionSupport()
        }
        let components = try backgroundComponents()
        let fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?
        let items: [FileOutboxItem]
        switch policy {
        case .background:
            fifoHeadSnapshot = nil
            items = try backgroundPendingItems(components: components)
        case .foregroundCommittedOnly:
            do {
                fifoHeadSnapshot = try outbox.pendingFIFOHeadSnapshot(
                    receiverIdentity: components.identity.opaqueBinding
                )
                items = fifoHeadSnapshot.map { [$0.item] } ?? []
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.loadPending
            }
        }
        guard let item = items.first else {
            return backgroundSummary(
                phase: .reconcileFIFOHeadAcknowledgment,
                attemptedCount: 0,
                waitingCount: 0
            )
        }
        let coordinator: OutboxDeliveryCoordinator
        var phase: OutboxDeliveryPhase?
        do {
            coordinator = try await self.acknowledgmentCoordinator(
                components: components,
                itemID: item.id,
                fifoHeadSnapshot: fifoHeadSnapshot
            )
            phase = try coordinator.state(itemID: item.id)?.phase
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.loadPending.forItem(item.id, ownership: item.deliveryState?.ownership)
        }
        if phase == .published, policy == .background {
            do {
                try Task.checkCancellation()
                phase = try coordinator.advance(itemID: item.id).phase
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let automaticAttempt, let lane = try? components.locate().lanes[.acks],
                   let record = try? components.ackLookup.record(for: item) {
                    automaticAttempt.candidate = lane.appendingPathComponent(record.envelopeID.hexV1 + ".hba")
                }
                throw ProductionMailboxDeliveryPhaseError.initialAdvance.forItem(item.id, ownership: coordinator.ownership)
            }
        }
        if phase == .ackVerified {
            do {
                try Task.checkCancellation()
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }
                return backgroundSummary(
                    phase: .reconcileFIFOHeadAcknowledgment,
                    attemptedCount: 1,
                    finalizedItemIDs: [item.id],
                    waitingCount: max(0, items.count - 1)
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.consumeAck.forItem(item.id, ownership: coordinator.ownership)
            }
        }
        guard phase == .providerObserved
                || (phase == .published && policy == .foregroundCommittedOnly) else {
            return backgroundSummary(
                phase: .reconcileFIFOHeadAcknowledgment,
                attemptedCount: 1,
                waitingCount: items.count
            )
        }
        let ackLane: URL
        do {
            let locator = try components.locate()
            guard let locatedAckLane = locator.lanes[.acks] else {
                throw MailboxAckScannerError.unsafeMailbox
            }
            ackLane = locatedAckLane
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.locateAckLane.forItem(item.id, ownership: coordinator.ownership)
        }
        let pendingFIFOHeadRecord: MailboxAckOutboxRecord?
        do {
            pendingFIFOHeadRecord = try components.ackLookup.record(for: item)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.mapAckItem.forItem(item.id, ownership: coordinator.ownership)
        }
        if pendingFIFOHeadRecord == nil, policy == .foregroundCommittedOnly {
            return backgroundSummary(
                phase: .reconcileFIFOHeadAcknowledgment,
                attemptedCount: 1,
                waitingCount: items.count
            )
        }
        let acknowledgment: (
            hydration: MailboxAckHydrationReport,
            report: MailboxAckScanReport,
            inspectedEntryCount: Int,
            nextCheckpoint: String?,
            usedExactCandidate: Bool
        ) = try await Self.preferDirectAcknowledgment(
            direct: {
                guard let pendingFIFOHeadRecord else { return nil }
                let pendingFIFOHeadEnvelopeID = pendingFIFOHeadRecord.envelopeID
                automaticAttempt?.candidate = ackLane.appendingPathComponent(pendingFIFOHeadEnvelopeID.hexV1 + ".hba")
                let hydration: MailboxAckHydrationReport
                do {
                    hydration = try await ProductionMailboxAckHydration.make(
                        lane: ackLane,
                        candidateFileNames: [pendingFIFOHeadEnvelopeID.hexV1 + ".hba"],
                        maximumWaits: 1
                    ).hydrate()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ProductionMailboxDeliveryPhaseError.hydrateAck.forItem(item.id, ownership: coordinator.ownership)
                }
                try Task.checkCancellation()
                if hydration.remainingUnavailableCount > 0 {
                    // The exact file is downloading. Do not open a dataless file or
                    // request the same download again via the fallback scan.
                    return (
                        hydration: hydration,
                        report: MailboxAckScanReport(events: [], quarantine: .init(), scannedFinalCount: 0,
                                                     scannedByteCount: 0, ignoredTemporaryCount: 0),
                        inspectedEntryCount: 0, nextCheckpoint: nil as String?, usedExactCandidate: true
                    )
                }
                let report: MailboxAckScanReport
                do {
                    report = try components.scanner.scanExact(record: pendingFIFOHeadRecord)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ProductionMailboxDeliveryPhaseError.scanAck.forItem(item.id, ownership: coordinator.ownership)
                }
                let exactIndex = Self.acknowledgmentIndexForPendingFIFOHead(
                    eventEnvelopeIDs: report.events.map(\.envelopeID),
                    pendingFIFOHeadEnvelopeID: pendingFIFOHeadEnvelopeID
                )
                guard exactIndex != nil || policy == .foregroundCommittedOnly else {
                    return nil
                }
                return (
                    hydration: hydration,
                    report: report,
                    inspectedEntryCount: 0,
                    nextCheckpoint: nil as String?,
                    usedExactCandidate: true
                )
            },
            boundedFallback: {
                let window: MailboxAckCandidateWindow
                do {
                    window = try components.scanner.candidateWindow(
                        maximumEntries: maximumAcknowledgmentFiles,
                        afterCheckpoint: afterAcknowledgmentCheckpoint
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ProductionMailboxDeliveryPhaseError.scanAck.forItem(item.id, ownership: coordinator.ownership)
                }
                let hydration: MailboxAckHydrationReport
                do {
                    hydration = try await ProductionMailboxAckHydration.make(
                        lane: ackLane,
                        candidateFileNames: window.fileNames,
                        maximumWaits: 1
                    ).hydrate()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ProductionMailboxDeliveryPhaseError.hydrateAck.forItem(item.id, ownership: coordinator.ownership)
                }
                try Task.checkCancellation()
                let report: MailboxAckScanReport
                do {
                    report = try components.scanner.scan(window: window)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ProductionMailboxDeliveryPhaseError.scanAck.forItem(item.id, ownership: coordinator.ownership)
                }
                return (
                    hydration: hydration,
                    report: report,
                    inspectedEntryCount: window.inspectedEntryCount,
                    nextCheckpoint: window.nextCheckpoint,
                    usedExactCandidate: false
                )
            }
        )
        let hydration = acknowledgment.hydration
        let report = acknowledgment.report
        if phase == .published {
            let exactEvent = pendingFIFOHeadRecord.flatMap { record in
                report.events.first { event in
                    event.envelopeID == record.envelopeID
                        && (event.classification == .committed
                            || event.classification == .duplicateIdentical)
                }
            }
            guard exactEvent != nil else {
                return backgroundSummary(
                    phase: .reconcileFIFOHeadAcknowledgment,
                    attemptedCount: 1,
                    waitingCount: items.count,
                    hydration: hydration,
                    inspectedAcknowledgmentEntryCount: acknowledgment.inspectedEntryCount,
                    report: report,
                    nextAcknowledgmentCheckpoint: acknowledgment.nextCheckpoint
                )
            }
            do {
                try Task.checkCancellation()
                guard settingsStore.receiverSettingsGenerationToken
                    == coordinator.ownership.receiverGeneration else {
                    throw CancellationError()
                }
                phase = try coordinator.advance(itemID: item.id).phase
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.initialAdvance.forItem(
                    item.id, ownership: coordinator.ownership
                )
            }
            guard phase == .providerObserved else {
                return backgroundSummary(
                    phase: .reconcileFIFOHeadAcknowledgment,
                    attemptedCount: 1,
                    waitingCount: items.count,
                    hydration: hydration,
                    inspectedAcknowledgmentEntryCount: acknowledgment.inspectedEntryCount,
                    report: report,
                    nextAcknowledgmentCheckpoint: acknowledgment.nextCheckpoint
                )
            }
        }
        var finalizedItemIDs: Set<String> = []
        var terminalCount = 0
        var ackCleanupFailureCount = 0
        if let pendingFIFOHeadEnvelopeID = pendingFIFOHeadRecord?.envelopeID,
           let index = Self.acknowledgmentIndexForPendingFIFOHead(
            eventEnvelopeIDs: report.events.map(\.envelopeID),
            pendingFIFOHeadEnvelopeID: pendingFIFOHeadEnvelopeID
        ) {
            let event = report.events[index]
            do {
                try Task.checkCancellation()
                guard settingsStore.receiverSettingsGenerationToken == coordinator.ownership.receiverGeneration else {
                    throw CancellationError()
                }
                switch event.classification {
                case .committed, .duplicateIdentical:
                    let disposition = try coordinator.consume(event, itemID: item.id)
                    if disposition == .ackVerified {
                        try Task.checkCancellation()
                        _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                            onNewFinalization(coordinator.ownership)
                        }
                        finalizedItemIDs.insert(item.id)
                    }
                    if (policy == .foregroundCommittedOnly || !acknowledgment.usedExactCandidate),
                       !retainsAcknowledgments(ackLane),
                       try coordinator.state(itemID: item.id)?.phase == .committedFinalized,
                       !Self.deleteAcknowledgmentAfterDurableCommit({
                           try coordinator.deleteAcknowledgment(for: event, itemID: item.id)
                       }) {
                        ackCleanupFailureCount = 1
                    }
                case .retryableNack:
                    guard policy == .background else { break }
                    _ = try coordinator.consume(event, itemID: item.id)
                case .terminalNack:
                    guard policy == .background else { break }
                    if try coordinator.consume(event, itemID: item.id) == .terminalHold {
                        terminalCount = 1
                    }
                case .conflict:
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.consumeAck.forItem(item.id, ownership: coordinator.ownership)
            }
        }
        return backgroundSummary(
            phase: .reconcileFIFOHeadAcknowledgment,
            attemptedCount: 1,
            finalizedItemIDs: finalizedItemIDs,
            waitingCount: max(0, items.count - finalizedItemIDs.count),
            terminalCount: terminalCount,
            ackCleanupFailureCount: ackCleanupFailureCount,
            hydration: hydration,
            inspectedAcknowledgmentEntryCount: acknowledgment.inspectedEntryCount,
            report: report,
            nextAcknowledgmentCheckpoint: acknowledgment.nextCheckpoint
        )
    }

    @MainActor
    public func deliverPending() async throws -> ProductionMailboxDeliverySummary {
        do {
            return try await deliverPending(onNewFinalization: { _ in })
        } catch let error as ProductionMailboxItemDeliveryError {
            throw error.phase
        }
    }

    @MainActor
    func deliverPending(
        onNewFinalization: @MainActor (OutboxDeliveryOwnershipV1) -> Void
    ) async throws -> ProductionMailboxDeliverySummary {
        let prioritizedHead = try await reconcilePendingFIFOHeadAcknowledgment(
            afterAcknowledgmentCheckpoint: nil,
            policy: .foregroundCommittedOnly,
            onNewFinalization: onNewFinalization
        )
        try await refreshNutritionSupport()
        let receiverGeneration = settingsStore.receiverSettingsGenerationToken
        let components: ProductionMailboxComponents
        do {
            components = try makeComponents()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.makeComponents
        }
        let items: [FileOutboxItem]
        do {
            items = try backgroundPendingItems(components: components)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.loadPending
        }
        var terminalCount = 0
        for item in items {
            var ownership = item.deliveryState?.ownership
            do {
                let coordinator = try await coordinator(
                    components: components,
                    itemID: item.id
                )
                ownership = coordinator.ownership
                for _ in 0 ..< 4 {
                    let state = try await advanceForPublication(
                        coordinator,
                        itemID: item.id,
                        components: components,
                        receiverGeneration: receiverGeneration
                    )
                    switch state.phase {
                    case .collected, .encrypted, .published:
                        continue
                    case .providerObserved, .ackVerified, .committedFinalized,
                         .retryableFailure:
                        break
                    case .terminalFailure:
                        terminalCount += 1
                        break
                    }
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.initialAdvance.forItem(item.id, ownership: ownership)
            }
        }
        var finalizedItemIDs = try await finalizeVerifiedForegroundHeads(
            components: components, onNewFinalization: onNewFinalization
        )
        finalizedItemIDs.formUnion(prioritizedHead.finalizedItemIDs)
        let ackLane: URL
        do {
            let locator = try components.locate()
            guard let locatedAckLane = locator.lanes[.acks] else {
                throw MailboxAckScannerError.unsafeMailbox
            }
            ackLane = locatedAckLane
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.locateAckLane
        }
        var hydration: MailboxAckHydrationReport
        do {
            hydration = try await ProductionMailboxAckHydration.make(lane: ackLane).hydrate()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.hydrateAck
        }
        try Task.checkCancellation()
        guard settingsStore.receiverSettingsGenerationToken == receiverGeneration else {
            throw ProductionMailboxDeliveryPhaseError.scanAck
        }
        var report: MailboxAckScanReport
        do {
            report = try components.scanner.scan()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.scanAck
        }
        let pendingFIFOHead: FileOutboxItem?
        do {
            pendingFIFOHead = try backgroundPendingItems(components: components).first
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.mapAckItem
        }
        let pendingFIFOHeadEnvelopeID: Data?
        if let pendingFIFOHead,
           pendingFIFOHead.receiverIdentity == components.identity.opaqueBinding,
           pendingFIFOHead.deliveryState?.phase == .providerObserved {
            do {
                pendingFIFOHeadEnvelopeID = try envelopeID(
                    for: pendingFIFOHead,
                    signingPublicKey: components.deviceSigningPublicKey
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.mapAckItem.forItem(
                    pendingFIFOHead.id, ownership: pendingFIFOHead.deliveryState?.ownership
                )
            }
        } else {
            pendingFIFOHeadEnvelopeID = nil
        }
        if let pendingFIFOHead, let pendingFIFOHeadEnvelopeID,
           !report.events.contains(where: { $0.envelopeID == pendingFIFOHeadEnvelopeID }) {
            let exactHydration: MailboxAckHydrationReport
            do {
                exactHydration = try await ProductionMailboxAckHydration.make(
                    lane: ackLane,
                    candidateFileNames: [pendingFIFOHeadEnvelopeID.hexV1 + ".hba"],
                    maximumWaits: 1
                ).hydrate()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.hydrateAck.forItem(
                    pendingFIFOHead.id, ownership: pendingFIFOHead.deliveryState?.ownership
                )
            }
            let exactReport: MailboxAckScanReport
            do {
                try Task.checkCancellation()
                guard settingsStore.receiverSettingsGenerationToken == receiverGeneration,
                      try backgroundPendingItems(components: components).first == pendingFIFOHead else {
                    throw ProductionMailboxDeliveryError.itemUnavailable
                }
                exactReport = try components.scanner.scanExact(envelopeID: pendingFIFOHeadEnvelopeID)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.scanAck.forItem(
                    pendingFIFOHead.id, ownership: pendingFIFOHead.deliveryState?.ownership
                )
            }
            hydration = MailboxAckHydrationReport(
                eligibleCandidateCount: hydration.eligibleCandidateCount + exactHydration.eligibleCandidateCount,
                requestedDownloadCount: hydration.requestedDownloadCount + exactHydration.requestedDownloadCount,
                remainingUnavailableCount: hydration.remainingUnavailableCount + exactHydration.remainingUnavailableCount,
                skippedUnverifiableIdentityCount: hydration.skippedUnverifiableIdentityCount
                    + exactHydration.skippedUnverifiableIdentityCount
            )
            var quarantine = report.quarantine
            for reason in exactReport.quarantine.records {
                quarantine.append(reason)
            }
            report = MailboxAckScanReport(
                events: report.events + exactReport.events,
                quarantine: quarantine,
                scannedFinalCount: report.scannedFinalCount + exactReport.scannedFinalCount,
                scannedByteCount: report.scannedByteCount + exactReport.scannedByteCount,
                ignoredTemporaryCount: report.ignoredTemporaryCount + exactReport.ignoredTemporaryCount
            )
        }
        var ackCleanupFailureCount = prioritizedHead.ackCleanupFailureCount
        var mappedEvents: [(event: MailboxAckEvent, itemID: String)] = []
        for event in report.events {
            let mappedItemID: String?
            do {
                mappedItemID = try itemID(
                    for: event.envelopeID,
                    signingPublicKey: components.deviceSigningPublicKey
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.mapAckItem
            }
            guard let itemID = mappedItemID else { continue }
            mappedEvents.append((event, itemID))
        }
        let broadMappedPriorityItemIDs = Set(mappedEvents.map(\.itemID))
            .intersection(prioritizedHead.finalizedItemIDs)
        if prioritizedHead.finalizedCount > 0 {
            let diagnostics = Self.aggregateForegroundDiagnostics(
                broad: ProductionMailboxDiagnosticCounts(
                    hydration: hydration,
                    scannedFinalCount: report.scannedFinalCount,
                    scannedByteCount: report.scannedByteCount
                ),
                prioritized: ProductionMailboxDiagnosticCounts(
                    hydration: prioritizedHead.hydration,
                    scannedFinalCount: prioritizedHead.scannedFinalCount,
                    scannedByteCount: prioritizedHead.scannedByteCount
                ),
                includePrioritized: broadMappedPriorityItemIDs.isEmpty
            )
            hydration = diagnostics.hydration
            var quarantine = report.quarantine
            for reason in prioritizedHead.quarantine.records {
                quarantine.append(reason)
            }
            report = MailboxAckScanReport(
                events: report.events,
                quarantine: quarantine,
                scannedFinalCount: diagnostics.scannedFinalCount,
                scannedByteCount: diagnostics.scannedByteCount,
                ignoredTemporaryCount: report.ignoredTemporaryCount
                    + prioritizedHead.ignoredTemporaryCount
            )
        }
        let pendingItemIDs = items.map(\.id)
        let pendingItemIDSet = Set(pendingItemIDs)
        let orderedIndices = Self.orderedAcknowledgmentIndices(
            itemIDs: mappedEvents.map(\.itemID),
            pendingItemIDs: pendingItemIDs
        )
        for index in orderedIndices {
            let (event, itemID) = mappedEvents[index]
            var ownership: OutboxDeliveryOwnershipV1?
            do {
                let coordinator = try await coordinator(
                    components: components,
                    itemID: itemID
                )
                ownership = coordinator.ownership
                guard pendingItemIDSet.contains(itemID) else {
                    if prioritizedHead.finalizedItemIDs.contains(itemID) {
                        continue
                    }
                    if !retainsAcknowledgments(ackLane), try coordinator.state(itemID: itemID)?.phase == .committedFinalized {
                        let deleted = Self.deleteAcknowledgmentAfterDurableCommit {
                            try coordinator.deleteAcknowledgment(for: event, itemID: itemID)
                        }
                        if !deleted {
                            ackCleanupFailureCount += 1
                        }
                    }
                    continue
                }
                switch event.classification {
                case .committed, .duplicateIdentical:
                    _ = try coordinator.consume(event, itemID: itemID)
                    finalizedItemIDs.formUnion(try await finalizeVerifiedForegroundHeads(
                        components: components, onNewFinalization: onNewFinalization
                    ))
                    if !retainsAcknowledgments(ackLane), try coordinator.state(itemID: itemID)?.phase == .committedFinalized {
                        let deleted = Self.deleteAcknowledgmentAfterDurableCommit {
                            try coordinator.deleteAcknowledgment(for: event, itemID: itemID)
                        }
                        if !deleted {
                            ackCleanupFailureCount += 1
                        }
                    }
                case .retryableNack:
                    _ = try coordinator.consume(event, itemID: itemID)
                case .terminalNack:
                    if try coordinator.consume(event, itemID: itemID) == .terminalHold {
                        terminalCount += 1
                    }
                case .conflict:
                    continue
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as ProductionMailboxItemDeliveryError {
                throw failure
            } catch let failure as ProductionMailboxDeliveryPhaseError {
                throw failure
            } catch {
                let phase = ProductionMailboxDeliveryPhaseError.consumeAck
                if pendingItemIDSet.contains(itemID) {
                    throw phase.forItem(itemID, ownership: ownership)
                }
                throw phase
            }
        }
        let remaining: Int
        do {
            remaining = try outbox.pendingItems().filter {
                $0.receiverIdentity == components.identity.opaqueBinding
            }.count
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.remainingCount
        }
        return ProductionMailboxDeliverySummary(
            attemptedCount: items.count + prioritizedHead.finalizedItemIDs.count,
            finalizedItemIDs: finalizedItemIDs,
            waitingCount: remaining,
            terminalCount: terminalCount,
            ackCleanupFailureCount: ackCleanupFailureCount,
            hydration: hydration,
            scannedFinalCount: report.scannedFinalCount,
            scannedByteCount: report.scannedByteCount,
            ignoredTemporaryCount: report.ignoredTemporaryCount,
            quarantine: report.quarantine
        )
    }

    @MainActor
    private func finalizeVerifiedForegroundHeads(
        components: ProductionMailboxComponents,
        onNewFinalization: @MainActor (OutboxDeliveryOwnershipV1) -> Void
    ) async throws -> Set<String> {
        var finalizedItemIDs: Set<String> = []
        while true {
            try Task.checkCancellation()
            let head: FileOutboxItem?
            do {
                head = try backgroundPendingItems(components: components).first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.consumeAck
            }
            guard let item = head,
                  item.receiverIdentity == components.identity.opaqueBinding,
                  item.deliveryState?.phase == .ackVerified else {
                return finalizedItemIDs
            }
            do {
                let coordinator = try await coordinator(components: components, itemID: item.id)
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }
                finalizedItemIDs.insert(item.id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ProductionMailboxDeliveryPhaseError.consumeAck.forItem(item.id, ownership: item.deliveryState?.ownership)
            }
        }
    }

    static func aggregateForegroundDiagnostics(
        broad: ProductionMailboxDiagnosticCounts,
        prioritized: ProductionMailboxDiagnosticCounts,
        includePrioritized: Bool
    ) -> ProductionMailboxDiagnosticCounts {
        guard includePrioritized else { return broad }
        return ProductionMailboxDiagnosticCounts(
            hydration: MailboxAckHydrationReport(
                eligibleCandidateCount: broad.hydration.eligibleCandidateCount
                    + prioritized.hydration.eligibleCandidateCount,
                requestedDownloadCount: broad.hydration.requestedDownloadCount
                    + prioritized.hydration.requestedDownloadCount,
                remainingUnavailableCount: broad.hydration.remainingUnavailableCount
                    + prioritized.hydration.remainingUnavailableCount,
                skippedUnverifiableIdentityCount: broad.hydration.skippedUnverifiableIdentityCount
                    + prioritized.hydration.skippedUnverifiableIdentityCount
            ),
            scannedFinalCount: broad.scannedFinalCount + prioritized.scannedFinalCount,
            scannedByteCount: broad.scannedByteCount + prioritized.scannedByteCount
        )
    }

    static func orderedAcknowledgmentIndices(
        itemIDs: [String],
        pendingItemIDs: [String]
    ) -> [Int] {
        let pendingRanks = Dictionary(
            uniqueKeysWithValues: pendingItemIDs.enumerated().map { ($0.element, $0.offset) }
        )
        return itemIDs.indices.sorted { left, right in
            let leftRank = pendingRanks[itemIDs[left]] ?? Int.max
            let rightRank = pendingRanks[itemIDs[right]] ?? Int.max
            if leftRank != rightRank { return leftRank < rightRank }
            return left < right
        }
    }

    static func acknowledgmentIndexForPendingFIFOHead(
        eventEnvelopeIDs: [Data],
        pendingFIFOHeadEnvelopeID: Data
    ) -> Int? {
        eventEnvelopeIDs.firstIndex(of: pendingFIFOHeadEnvelopeID)
    }

    @MainActor
    static func preferDirectAcknowledgment<Value>(
        direct: () async throws -> Value?,
        boundedFallback: () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if let direct = try await direct() {
            return direct
        }
        try Task.checkCancellation()
        return try await boundedFallback()
    }

    static func deleteAcknowledgmentAfterDurableCommit(
        _ cleanup: () throws -> Void
    ) -> Bool {
        do {
            try cleanup()
            return true
        } catch {
            return false
        }
    }

    @MainActor
    private func advanceForPublication(
        _ coordinator: OutboxDeliveryCoordinator,
        itemID: String,
        components: ProductionMailboxComponents,
        receiverGeneration: String
    ) async throws -> FileOutboxDeliveryStateV1 {
        try Task.checkCancellation()
        switch try coordinator.preparePublicationAdvance(itemID: itemID) {
        case .advanced(let state):
            return state
        case .publication(let state, let work):
            let result: DeliveryTransportResult
            if let work {
                let pending = try outbox.pendingItems()
                let outcome = await Task.detached { try work.publish() }.result
                try await validatePublicationCompletion(
                    coordinator,
                    itemID: itemID,
                    components: components,
                    receiverGeneration: receiverGeneration,
                    pending: pending
                )
                result = try components.transport.publicationResult(outcome)
            } else {
                result = .retryable
            }
            return try coordinator.completePublication(
                itemID: itemID,
                current: state,
                result: result
            )
        }
    }

    @MainActor
    private func validatePublicationCompletion(
        _ coordinator: OutboxDeliveryCoordinator,
        itemID: String,
        components: ProductionMailboxComponents,
        receiverGeneration: String,
        pending: [FileOutboxItem]
    ) async throws {
        do {
            try outbox.requireUploadAdmission()
            guard settingsStore.receiverSettingsGenerationToken == receiverGeneration,
                  let record = try settingsStore.currentConnectionRecordV2(),
                  record.activation == .paired(activeTransport: .mailbox),
                  case .available(let identity) = record.mailboxIdentity,
                  identity == components.identity,
                  record.localScope.bindingID == components.identity.opaqueBinding,
                  try outbox.pendingItems() == pending else {
                throw CancellationError()
            }
            let transition = try await sleepStore?.loadPendingForSync(validate: {
                try self.validateSleepConnection(components: components, generation: receiverGeneration)
                guard try self.outbox.pendingItems() == pending else { throw CancellationError() }
            })
            try validateSleepConnection(components: components, generation: receiverGeneration)
            guard try outbox.pendingItems() == pending else { throw CancellationError() }
            let resetEpoch = transition?.outboxItemID == itemID
                ? transition?.manifest.baselineResetEpoch : nil
            guard coordinator.ownership.receiverGeneration == receiverGeneration,
                  coordinator.ownership.resetEpoch == resetEpoch else {
                throw CancellationError()
            }
            try coordinator.validateCurrentOwnership()
        } catch {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    @MainActor
    private func coordinator(
        components: ProductionMailboxComponents,
        itemID: String
    ) async throws -> OutboxDeliveryCoordinator {
        try await acknowledgmentCoordinator(
            components: components,
            itemID: itemID,
            fifoHeadSnapshot: nil
        )
    }

    @MainActor
    private func acknowledgmentCoordinator(
        components: ProductionMailboxComponents,
        itemID: String,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?
    ) async throws -> OutboxDeliveryCoordinator {
        let generation = settingsStore.receiverSettingsGenerationToken
        let pending: [FileOutboxItem]?
        if fifoHeadSnapshot == nil {
            pending = try outbox.pendingItems()
        } else {
            pending = nil
        }
        let validate = { @MainActor in
            try self.validateSleepConnection(components: components, generation: generation)
            if let fifoHeadSnapshot {
                _ = try self.outbox.item(for: fifoHeadSnapshot)
            } else {
                guard try self.outbox.pendingItems() == pending else { throw CancellationError() }
            }
        }
        let transition = try await sleepStore?.loadPendingForSync(validate: validate)
        try validate()
        let currentState: FileOutboxDeliveryStateV1?
        if let fifoHeadSnapshot {
            currentState = try outbox.deliveryState(
                for: itemID,
                fifoHeadSnapshot: fifoHeadSnapshot
            )
        } else {
            currentState = try outbox.deliveryState(for: itemID)
        }
        let resetEpoch: UInt64?
        let retainedSleepReplay: Bool
        if let transition, transition.outboxItemID == itemID {
            resetEpoch = transition.manifest.baselineResetEpoch
            retainedSleepReplay = false
        } else if sleepStore != nil, let state = currentState,
                  let epoch = state.ownership?.resetEpoch, state.committedReceipt != nil,
                  state.phase == .committedFinalized || state.phase == .ackVerified {
            // A verified Sleep item keeps its exact epoch in durable ownership after
            // its journal clears. Do not adopt or block on a newer Sleep journal.
            resetEpoch = epoch
            retainedSleepReplay = true
        } else {
            resetEpoch = nil
            retainedSleepReplay = false
        }
        let finalizer: any OutboxDeliveryCommitFinalizing
        if let sleepStore, let transition, transition.outboxItemID == itemID {
            let transactionFinalizer = cursorFinalizer(
                fifoHeadSnapshot: fifoHeadSnapshot
            )
            finalizer = OutboxDeliverySleepFinalizer(
                store: sleepStore,
                pendingTransition: transition,
                transactionFinalizer: transactionFinalizer,
                validateOwner: {
                    try self.validateSleepConnection(components: components, generation: generation)
                    guard let head = try self.validatedAcknowledgmentHead(
                        components: components,
                        fifoHeadSnapshot: fifoHeadSnapshot
                    ),
                          head.id == itemID, let state = head.deliveryState,
                          state.phase == .ackVerified,
                          state.ownership?.receiverGeneration == generation,
                          state.ownership?.resetEpoch == resetEpoch else { throw CancellationError() }
                }
            )
        } else if let sleepStore, retainedSleepReplay {
            let transactionFinalizer = cursorFinalizer(
                fifoHeadSnapshot: fifoHeadSnapshot
            )
            finalizer = OutboxDeliverySleepReplayFinalizer(
                store: sleepStore,
                pendingTransition: transition,
                transactionFinalizer: transactionFinalizer,
                validateOwner: {
                    try self.validateSleepConnection(components: components, generation: generation)
                    guard let head = try self.validatedAcknowledgmentHead(
                        components: components,
                        fifoHeadSnapshot: fifoHeadSnapshot
                    ),
                          head.id == itemID, let state = head.deliveryState,
                          state.phase == .ackVerified,
                          state.ownership?.receiverGeneration == generation,
                          state.ownership?.resetEpoch == resetEpoch else { throw CancellationError() }
                }
            )
        } else {
            finalizer = cursorFinalizer(
                fifoHeadSnapshot: fifoHeadSnapshot
            )
        }
        let ownership = OutboxDeliveryOwnershipV1(
            receiverGeneration: settingsStore.receiverSettingsGenerationToken,
            resetEpoch: resetEpoch,
            ackContext: components.ackContext
        )
        if let fifoHeadSnapshot {
            return OutboxDeliveryCoordinator(
                outbox: outbox,
                transport: components.transport,
                scanner: components.scanner,
                ownership: ownership,
                finalizer: finalizer,
                fifoHeadSnapshot: fifoHeadSnapshot
            )
        }
        return OutboxDeliveryCoordinator(
            outbox: outbox,
            transport: components.transport,
            scanner: components.scanner,
            ownership: ownership,
            finalizer: finalizer
        )
    }

    private func cursorFinalizer(
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?
    ) -> OutboxDeliveryCursorFinalizer {
        if let fifoHeadSnapshot {
            return OutboxDeliveryCursorFinalizer(
                outbox: outbox,
                cursorStore: cursorStore,
                proofStore: proofStore,
                pendingGenerationStore: pendingGenerationStore,
                fifoHeadSnapshot: fifoHeadSnapshot
            )
        }
        return OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: proofStore,
            pendingGenerationStore: pendingGenerationStore
        )
    }

    private func validatedAcknowledgmentHead(
        components: ProductionMailboxComponents,
        fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot?
    ) throws -> FileOutboxItem? {
        if let fifoHeadSnapshot {
            return try outbox.item(for: fifoHeadSnapshot)
        }
        return try backgroundPendingItems(components: components).first
    }

    @MainActor
    private func validateSleepConnection(
        components: ProductionMailboxComponents, generation: String
    ) throws {
        try Task.checkCancellation()
        try outbox.requireUploadAdmission()
        guard settingsStore.receiverSettingsGenerationToken == generation,
              let record = try settingsStore.currentConnectionRecordV2(),
              record.activation == .paired(activeTransport: .mailbox),
              case .available(let identity) = record.mailboxIdentity,
              identity == components.identity,
              record.localScope.bindingID == components.identity.opaqueBinding else { throw CancellationError() }
    }

    private func backgroundComponents() throws -> ProductionMailboxComponents {
        do {
            return try makeComponents()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.makeComponents
        }
    }

    private func backgroundPendingItems(
        components: ProductionMailboxComponents
    ) throws -> [FileOutboxItem] {
        do {
            return try outbox.preparedNutritionItems(
                for: components.identity.opaqueBinding, support: nutritionSupport
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProductionMailboxDeliveryPhaseError.loadPending
        }
    }

    @MainActor
    public func readReceiverCapabilities(identity: MailboxConnectionIdentityV1) async throws -> ReceiverCapabilities? {
        let locate: @Sendable () throws -> MailboxResolvedLocatorV1
        if let componentsFactory {
            let components = try componentsFactory()
            guard components.identity == identity else { throw CancellationError() }
            let locator = try components.locate()
            locate = { locator }
        } else {
            // Discovery uses existing public trust only; it never loads or creates device keys.
            locate = {
                try MailboxLocatorV1.resolve(receiverComponent: identity.receiverID, deviceComponent: identity.deviceID)
            }
        }
        return try await MailboxReceiverCapabilities.read(identity: identity, locate: locate, io: capabilityReadIO)
    }

    @MainActor
    private func refreshNutritionSupport() async throws {
        nutritionSupport = .unknown
        let record = try settingsStore.currentConnectionRecordV2()
        let validate = { @MainActor in
            try Task.checkCancellation()
            try self.outbox.requireUploadAdmission()
            guard try self.settingsStore.currentConnectionRecordV2() == record else { throw CancellationError() }
        }
        try await outbox.prepareNutritionCompatibility(validate: validate)
        let pending = try outbox.pendingItems()
        guard try outbox.containsPreparedNutrition(in: pending) else { return }
        let capabilities = try await ReceiverCapabilityResolver.resolve(
            settingsStore: settingsStore, client: receiverClient,
            readMailbox: { identity in try await self.readReceiverCapabilities(identity: identity) }, validate: validate
        )
        try validate()
        guard try outbox.pendingItems() == pending else { throw CancellationError() }
        nutritionSupport = NutritionSupport(capabilities: capabilities)
        if let binding = settingsStore.receiverBindingID {
            _ = try outbox.nutritionCompatibleItems(for: binding, support: nutritionSupport)
        }
    }

    private func backgroundSummary(
        phase: ProductionMailboxBackgroundPhase,
        attemptedCount: Int,
        finalizedItemIDs: Set<String> = [],
        waitingCount: Int,
        terminalCount: Int = 0,
        ackCleanupFailureCount: Int = 0,
        hydration: MailboxAckHydrationReport = MailboxAckHydrationReport(
            eligibleCandidateCount: 0,
            requestedDownloadCount: 0,
            remainingUnavailableCount: 0,
            skippedUnverifiableIdentityCount: 0
        ),
        inspectedAcknowledgmentEntryCount: Int = 0,
        report: MailboxAckScanReport = MailboxAckScanReport(
            events: [],
            quarantine: MailboxAckQuarantineSummary(),
            scannedFinalCount: 0,
            scannedByteCount: 0,
            ignoredTemporaryCount: 0
        ),
        nextAcknowledgmentCheckpoint: String? = nil
    ) -> ProductionMailboxBackgroundDeliverySummary {
        ProductionMailboxBackgroundDeliverySummary(
            phase: phase,
            attemptedCount: attemptedCount,
            finalizedItemIDs: finalizedItemIDs,
            waitingCount: waitingCount,
            terminalCount: terminalCount,
            ackCleanupFailureCount: ackCleanupFailureCount,
            hydration: hydration,
            inspectedAcknowledgmentEntryCount: inspectedAcknowledgmentEntryCount,
            scannedFinalCount: report.scannedFinalCount,
            scannedByteCount: report.scannedByteCount,
            ignoredTemporaryCount: report.ignoredTemporaryCount,
            quarantine: report.quarantine,
            nextAcknowledgmentCheckpoint: nextAcknowledgmentCheckpoint
        )
    }

    private func itemID(
        for envelopeID: Data,
        signingPublicKey: Curve25519.Signing.PublicKey
    ) throws -> String? {
        for item in try outbox.mailboxBoundItemsForAckScanning() {
            if item.deliveryState?.committedReceipt?.envelopeID == envelopeID {
                return item.id
            }
            guard let binding = item.mailboxBinding else { continue }
            let claims: DeliveryEnvelopeClaimsV1
            do {
                let envelope = try MailboxRegularFileReader.read(
                    outbox.directoryURL.appendingPathComponent(binding.envelopeFilename),
                    maximumBytes: MailboxLayoutV1.maximumDeliveryBytes
                )
                claims = try DeliveryProtocolV1.inspectDelivery(
                    envelope,
                    senderSigningPublicKey: signingPublicKey
                )
            } catch {
                // A conflicting local envelope must not block unrelated authenticated ACKs.
                // It remains pending because no item mapping or finalization occurs for it.
                continue
            }
            if claims.envelopeID == envelopeID { return item.id }
        }
        return nil
    }

    private func envelopeID(
        for item: FileOutboxItem,
        signingPublicKey: Curve25519.Signing.PublicKey
    ) throws -> Data? {
        if let committedEnvelopeID = item.deliveryState?.committedReceipt?.envelopeID {
            return committedEnvelopeID
        }
        guard let binding = item.mailboxBinding else { return nil }
        do {
            let envelope = try MailboxRegularFileReader.read(
                outbox.directoryURL.appendingPathComponent(binding.envelopeFilename),
                maximumBytes: MailboxLayoutV1.maximumDeliveryBytes
            )
            return try DeliveryProtocolV1.inspectDelivery(
                envelope,
                senderSigningPublicKey: signingPublicKey
            ).envelopeID
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func makeComponents() throws -> ProductionMailboxComponents {
        if let componentsFactory {
            return try componentsFactory()
        }
        return try ProductionMailboxComponents.make(
            settingsStore: settingsStore,
            outbox: outbox,
            keyStore: keyStore
        )
    }
}
