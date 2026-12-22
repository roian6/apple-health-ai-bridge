import CryptoKit
import Foundation

public actor AsyncExclusiveAccessGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var isHeld = false
    private var waiters: [Waiter] = []

    public init() {}

    public func acquire() async throws {
        try Task.checkCancellation()
        if !isHeld {
            isHeld = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    public func release() {
        precondition(isHeld, "Cannot release an exclusive access gate that is not held.")
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        let next = waiters.removeFirst()
        next.continuation.resume()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

@MainActor
public final class PairingRequestEpoch {
    private var value: UInt64 = 0

    public init() {}

    public func capture() -> UInt64 {
        value
    }

    public func invalidate() {
        value &+= 1
    }

    public func isCurrent(_ capturedValue: UInt64) -> Bool {
        capturedValue == value
    }
}

@MainActor
public final class TerminalRequestCoordinator {
    private let gate: AsyncExclusiveAccessGate
    public private(set) var isActive = false

    public init(gate: AsyncExclusiveAccessGate = AsyncExclusiveAccessGate()) {
        self.gate = gate
    }

    public func perform<Result>(
        canStartAfterAcquire: @MainActor () -> Bool = { true },
        operation: @MainActor () async throws -> Result
    ) async throws -> Result {
        guard !isActive else {
            throw CancellationError()
        }
        isActive = true
        do {
            try await gate.acquire()
        } catch {
            isActive = false
            throw error
        }
        guard canStartAfterAcquire() else {
            await gate.release()
            isActive = false
            throw CancellationError()
        }
        let result: Result
        do {
            result = try await operation()
        } catch {
            await gate.release()
            isActive = false
            throw error
        }
        await gate.release()
        isActive = false
        return result
    }
}

public actor AsyncCompletionBarrier<ID: Hashable & Sendable> {
    private struct Waiter {
        var remainingIDs: Set<ID>
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var completedIDs: Set<ID> = []
    private var waiters: [UUID: Waiter] = [:]

    public init() {}

    public func wait(for ids: Set<ID>) async {
        _ = await waitUntilCompleted(for: ids, timeout: nil)
    }

    public func wait(for ids: Set<ID>, timeout: TimeInterval) async -> Bool {
        await waitUntilCompleted(for: ids, timeout: timeout)
    }

    private func waitUntilCompleted(
        for ids: Set<ID>,
        timeout: TimeInterval?
    ) async -> Bool {
        guard !ids.isEmpty else { return true }
        let remainingIDs = ids.subtracting(completedIDs)
        if remainingIDs.isEmpty {
            return true
        }
        if let timeout, timeout <= 0 {
            return false
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[waiterID] = Waiter(
                    remainingIDs: remainingIDs,
                    continuation: continuation
                )
                if let timeout {
                    let nanoseconds = UInt64(min(timeout, 86_400) * 1_000_000_000)
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: nanoseconds)
                        await self?.expireWaiter(waiterID)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    private func expireWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: false)
    }

    func retainedWaiterBookkeepingCountForTesting() -> Int {
        waiters.count
    }

    public func complete(_ id: ID) {
        complete(Set([id]))
    }

    public func complete(_ ids: Set<ID>) {
        guard !ids.isEmpty else { return }
        completedIDs.formUnion(ids)
        var completedContinuations: [CheckedContinuation<Bool, Never>] = []
        for waiterID in Array(waiters.keys) {
            guard var waiter = waiters[waiterID] else { continue }
            waiter.remainingIDs.subtract(ids)
            if waiter.remainingIDs.isEmpty {
                waiters.removeValue(forKey: waiterID)
                completedContinuations.append(waiter.continuation)
            } else {
                waiters[waiterID] = waiter
            }
        }
        completedContinuations.forEach { $0.resume(returning: true) }
    }

    public func retainCompletions(for ids: Set<ID>) {
        completedIDs.formIntersection(ids)
    }

    func retainedCompletionCountForTesting() -> Int {
        completedIDs.count
    }
}

enum PairingOperationCategory: Sendable {
    case bootstrapRecovery
    case userInitiated
}

enum PairingOperationSequencingPolicy {
    static func shouldRunAfterWaiting(
        existing: PairingOperationCategory?,
        requested: PairingOperationCategory,
        matchesPendingBootstrapInvitation: Bool
    ) -> Bool {
        existing == .bootstrapRecovery
            && requested == .userInitiated
            && !matchesPendingBootstrapInvitation
    }
}

public enum ReceiverOutboxIdentityError: LocalizedError, Equatable {
    case missingReceiverIdentity
    case unknownReceiverIdentity
    case oldestItemBelongsToDifferentReceiver
    case receiverTransitionRequiresEmptyOutbox

    public var errorDescription: String? {
        switch self {
        case .missingReceiverIdentity:
            return "A current receiver binding is required before queued uploads can be sent."
        case .unknownReceiverIdentity:
            return "The oldest queued upload has no verifiable receiver origin. It is quarantined on this device and can only be deleted."
        case .oldestItemBelongsToDifferentReceiver:
            return "The oldest queued upload belongs to a different receiver binding. It is quarantined on this device and can only be deleted."
        case .receiverTransitionRequiresEmptyOutbox:
            return "Delete all queued uploads before changing or disconnecting the receiver."
        }
    }
}

public enum FileOutboxClearIntentError: LocalizedError, Equatable {
    case clearInProgress
    case clearIntentRequired

    public var errorDescription: String? {
        switch self {
        case .clearInProgress:
            return "Queued-upload deletion is in progress. New uploads remain blocked."
        case .clearIntentRequired:
            return "A durable queued-upload deletion intent is required before clearing payloads."
        }
    }
}

public struct FileOutboxItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let fileURL: URL
    public let receiverIdentity: String?
    public let mailboxBinding: FileOutboxMailboxBindingV1?
    public let deliveryState: FileOutboxDeliveryStateV1?

    public init(
        id: String,
        fileURL: URL,
        receiverIdentity: String? = nil,
        mailboxBinding: FileOutboxMailboxBindingV1? = nil,
        deliveryState: FileOutboxDeliveryStateV1? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.receiverIdentity = receiverIdentity
        self.mailboxBinding = mailboxBinding
        self.deliveryState = deliveryState
    }
}

struct FileOutboxFIFOHeadSnapshot: Equatable, Sendable {
    let sequence: UInt64
    let item: FileOutboxItem
}

enum FileOutboxFinalizationRecovery: Equatable, Sendable {
    case immediate
    case deferred
}

public struct FileOutboxMailboxBindingV1: Codable, Equatable, Sendable {
    public let payloadSHA256: String
    public let envelopeSHA256: String
    public let envelopeFilename: String

    public init(
        payloadSHA256: String,
        envelopeSHA256: String,
        envelopeFilename: String
    ) {
        self.payloadSHA256 = payloadSHA256
        self.envelopeSHA256 = envelopeSHA256
        self.envelopeFilename = envelopeFilename
    }
}

public enum FileOutboxMailboxError: Error, Equatable, Sendable {
    case itemNotFound
    case invalidDigest
    case payloadDigestMismatch
    case finalizationConflict
    case invalidFinalizationIntent
    case mailboxArtifactsRequireHold
    case legacyReaderCannotOpen
    case invalidDeliveryState
    case deliveryOwnershipMismatch
    case deliveryTransitionConflict
}

public enum FileOutboxDowngradeHoldReason: String, Codable, Equatable, Sendable {
    case v4Manifest
    case finalizationIntent
    case envelopeArtifact
    case incompatibleEnqueueJournal
    case projectionIndex
}

public enum FileOutboxDowngradeReadiness: Equatable, Sendable {
    case ready
    case hold(FileOutboxDowngradeHoldReason)
}

public enum AcceptedFinalizationHoldReason: Equatable, Sendable {
    case cleanupPending
    case proofMissing
}

public struct AcceptedFinalizationHold: Error, Equatable, Sendable {
    public let reason: AcceptedFinalizationHoldReason
    public let affectedTypeCodes: Set<String>
}

enum FileOutboxEnvelopeFinalizationBoundary: CaseIterable, Equatable {
    case intentPersisted
    case stagedEnvelopePersisted
    case envelopeFinalized
    case manifestBound
}

enum FileOutboxCommittedFinalizationBoundary: CaseIterable, Equatable {
    case statePersisted
    case payloadRetired
    case envelopeRetired
}

public enum FileOutboxCoreLaneUploadProof: String, Codable, Equatable, Sendable {
    case steps
    case workouts
}

public struct FileOutboxCursorCheckpoint: Codable, Equatable, Sendable {
    public let receiverIdentity: String
    public let sourceKey: String
    public let cursorKind: String
    public let cursorValue: String
    public let coreLaneUploadProof: FileOutboxCoreLaneUploadProof?
    // Nil on legacy, cursor-only and deletion-only transactions.
    let hasRawRecords: Bool?
    /// Coverage associated with this workout anchor, earned by the same transaction.
    public let workoutHistoryStart: Date?

    public init(
        receiverIdentity: String,
        sourceKey: String,
        cursorKind: String,
        cursorValue: String,
        coreLaneUploadProof: FileOutboxCoreLaneUploadProof? = nil,
        workoutHistoryStart: Date? = nil,
        hasRawRecords: Bool = false
    ) {
        self.receiverIdentity = receiverIdentity
        self.sourceKey = sourceKey
        self.cursorKind = cursorKind
        self.cursorValue = cursorValue
        self.coreLaneUploadProof = coreLaneUploadProof
        self.workoutHistoryStart = workoutHistoryStart
        self.hasRawRecords = hasRawRecords ? true : nil
    }
}

public struct FileOutboxPendingProgressHolds: Equatable, Sendable {
    public let generationRetirementTypeCodes: Set<String>
    public let cursorCheckpoints: [FileOutboxCursorCheckpoint]
    public let pendingProjectionTypeCodes: Set<String>
}

public struct MailboxDailyProjectionTurn: Codable, Equatable, Sendable {
    public let typeCode: String
    public let observerGeneration: Int
    public let receiverIdentity: String
    public let connectionGeneration: String
    public let rawItemID: String
}

public enum MailboxDailyProjectionWork: Codable, Equatable, Sendable {
    case raw(typeCode: String, observerGeneration: Int, connectionGeneration: String)
    case projection(MailboxDailyProjectionTurn)
}

/// Version 3 Direct transactions bind every member to the same required item
/// sequence. Missing metadata (v1) is a FIFO barrier, never inferred from bytes.
public struct DirectUploadLedger: Codable, Equatable, Sendable {
    struct Member: Codable, Equatable, Sendable {
        let type: String
        let generation: Int?
        let window: HealthBridgeTimeWindow
        let coverage: HealthBridgeTimeWindow?
    }

    let connection: String
    let members: [Member]
    let keys: Set<String>
    let checkpoints: [FileOutboxCursorCheckpoint]
    let probe: Bool
    var types: Set<String> { Set(members.map(\.type)) }

    static func recordKey(_ id: String) -> String {
        "record:" + Data(SHA256.hash(data: Data(id.utf8))).base64EncodedString()
    }

    // The Sleep transition and its baseline proof belong to the original
    // generation. A binding match alone cannot authorize rewriting either.
    func holdsSleep(for generation: String) -> Bool {
        connection != generation && types.contains(HealthBridgeHealthType.sleepAnalysis.typeCode)
    }

    func isIndependent(of other: Self) -> Bool {
        connection == other.connection && keys.isDisjoint(with: other.keys)
    }

    func merging(_ other: Self) -> Self {
        Self(connection: connection, members: members + other.members, keys: keys.union(other.keys),
             checkpoints: checkpoints + other.checkpoints, probe: probe)
    }
}

public struct FileOutboxFinalizationRecord: Equatable, Sendable {
    public let itemIDs: [String]
    public let cursorCheckpoint: FileOutboxCursorCheckpoint?
    public let cursorCheckpoints: [FileOutboxCursorCheckpoint]
    public let pendingGenerationRetirements: [String: Int]
    public let stepsRawAndDailyCoverage: Bool?

    public var eligiblePendingGenerationRetirements: [String: Int] {
        pendingGenerationRetirements.filter {
            $0.key != "steps" || stepsRawAndDailyCoverage == true
        }
    }

    static let foregroundSleepCursorKind = "foreground_sleep_sync"
    static let anchoredSleepCursorKind = "anchored_sleep_sync"
    static let baselineResetSleepCursorKind = "anchored_sleep_baseline_reset"

    var isDirectSleepRecord: Bool {
        let sleepCursorKinds = [
            Self.foregroundSleepCursorKind, Self.anchoredSleepCursorKind, Self.baselineResetSleepCursorKind,
        ]
        return pendingGenerationRetirements[HealthBridgeHealthType.sleepAnalysis.typeCode] != nil
            || cursorCheckpoint.map({ sleepCursorKinds.contains($0.cursorKind) }) == true
    }

    public init(
        itemIDs: [String] = [],
        cursorCheckpoints: [FileOutboxCursorCheckpoint]? = nil,
        cursorCheckpoint: FileOutboxCursorCheckpoint?,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil
    ) {
        self.itemIDs = itemIDs
        self.cursorCheckpoints = cursorCheckpoints ?? [cursorCheckpoint].compactMap { $0 }
        self.cursorCheckpoint = cursorCheckpoint
        self.pendingGenerationRetirements = pendingGenerationRetirements
        self.stepsRawAndDailyCoverage = stepsRawAndDailyCoverage
    }
}

public struct DailyProjectionObservationOrder: Codable, Equatable, Sendable {
    public let namespace: String
    public let sequence: UInt64
}

public enum FileOutboxCompatibilityError: Error, LocalizedError {
    case unverifiedDirectLedger

    public var errorDescription: String? {
        "This queue uses an earlier preview format. Finish sending and saving progress in the original preview before upgrading."
    }
}

public enum FileOutboxCursorCheckpointError: Error, Equatable {
    case pendingCommit
    case checkpointMismatch
}

public struct FileOutboxEnqueueResult: Equatable, Sendable {
    public let item: FileOutboxItem
    public let wasInserted: Bool

    public init(item: FileOutboxItem, wasInserted: Bool) {
        self.item = item
        self.wasInserted = wasInserted
    }
}

public enum DurablePayloadEnqueueAccounting {
    public static func durableItemCount(
        initialItemIDs: Set<String>,
        finalItemIDs: Set<String>?,
        successfulEnqueueCount: Int,
        enqueueWasAttempted: Bool
    ) -> Int {
        if let finalItemIDs {
            return finalItemIDs.subtracting(initialItemIDs).count
        }
        return max(successfulEnqueueCount, enqueueWasAttempted ? 1 : 0)
    }
}

// Wire ceilings apply to immutable payloads, including legacy retries.
// The lower Direct packing target only controls how new files are grouped.
enum BatchPayloadLimit {
    static let direct = 5_000_000

    static func bytes(mailbox: Bool) -> Int {
        mailbox ? DeliveryProtocolV1.maxPayloadBytes : direct
    }

    static func check(_ payloads: [Data], mailbox: Bool) throws {
        let limit = bytes(mailbox: mailbox)
        guard payloads.allSatisfy({ $0.count <= limit }) else {
            throw BatchSizeError.indivisiblePayloadTooLarge
        }
    }
}

enum BatchSizeError: LocalizedError {
    case indivisiblePayloadTooLarge
    case sleepTransitionTooLarge
    case savedSleepTransitionTooLarge
    case oversizedPendingUpload

    var errorDescription: String? {
        switch self {
        case .indivisiblePayloadTooLarge:
            "An indivisible batch exceeds the upload size limit. Reduce the sync history and try again."
        case .oversizedPendingUpload:
            "An older queued upload exceeds the receiver size limit. Pending data is held. Review the queue before resetting sync."
        case .sleepTransitionTooLarge:
            "The Sleep update exceeds the upload size limit. Choose a shorter history and sync again."
        case .savedSleepTransitionTooLarge:
            "A saved Sleep upload exceeds the size limit. Changing history cannot resize it. To discard it and all other unsent uploads, use Reset Private Sync State in Settings, then sync a shorter history."
        }
    }
}

public struct DurablePayloadEnqueueFailure: Error, LocalizedError {
    public let durableItemCount: Int
    public let underlyingError: Error

    public init(durableItemCount: Int, underlyingError: Error) {
        self.durableItemCount = durableItemCount
        self.underlyingError = underlyingError
    }

    public var errorDescription: String? {
        underlyingError.localizedDescription
    }
}

public struct FileOutboxFlushSummary: Equatable, Sendable {
    public let attemptedCount: Int
    public let uploadedCount: Int
    public let failedItemIDs: [String]
    public let failedDescriptions: [String]
    public let mailboxDeliveryDiagnosticLine: String

    public var failedCount: Int { failedItemIDs.count }

    public init(
        attemptedCount: Int,
        uploadedCount: Int,
        failedItemIDs: [String],
        failedDescriptions: [String] = [],
        mailboxDeliveryDiagnosticLine: String = ""
    ) {
        self.attemptedCount = attemptedCount
        self.uploadedCount = uploadedCount
        self.failedItemIDs = failedItemIDs
        self.failedDescriptions = failedDescriptions
        self.mailboxDeliveryDiagnosticLine = mailboxDeliveryDiagnosticLine
    }
}

public struct FileOutboxFlushError: Error, Equatable, LocalizedError, Sendable {
    public let summary: FileOutboxFlushSummary

    public init(summary: FileOutboxFlushSummary) {
        self.summary = summary
    }

    public var errorDescription: String? {
        var description = "Outbox upload incomplete: attempted \(summary.attemptedCount), uploaded \(summary.uploadedCount), failed \(summary.failedCount)."
        if let firstFailure = summary.failedDescriptions.first, !firstFailure.isEmpty {
            description += " First failure: \(firstFailure)"
        }
        return description
    }
}

public struct FileOutboxDestructiveRecoveryResult {
    public let outbox: FileOutbox
    public let removedPayloadCount: Int

    public init(outbox: FileOutbox, removedPayloadCount: Int) {
        self.outbox = outbox
        self.removedPayloadCount = removedPayloadCount
    }
}

struct DirectSleepCleanupIntent: Codable, Equatable {
    let itemID: String
    let journalID: String
    let receiverBindingID: String
    let receiverGeneration: String
}

public enum SleepSyncValueWork {
    public static func run<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let work = Task.detached(priority: Task.currentPriority) {
            try Task.checkCancellation()
            let value = try operation()
            try Task.checkCancellation()
            return value
        }
        return try await withTaskCancellationHandler {
            let value = try await work.value
            try Task.checkCancellation()
            return value
        } onCancel: { work.cancel() }
    }
}

extension FileOutbox {
    struct SequenceEntry: Codable, Equatable {
        let sequence: UInt64
        let id: String
        var receiverIdentity: String?
        var mailboxBinding: FileOutboxMailboxBindingV1?
        var deliveryState: FileOutboxDeliveryStateV1?
        var nutritionProjectionPrepared: Bool? = nil
        var nutritionOrderingVersion: Int? = nil
        var directPayloadSHA256: String? = nil
        var dailyProjectionGrant: DailyProjectionGrant? = nil
        var dailyProjectionIntent: DailyProjectionIntent? = nil
        let rawCheckpointBinding: RawCheckpointBinding?
    }

    struct RawCheckpointBinding: Codable, Equatable {
        let cursorKind: String
        let cursorValueSHA256: String
        let payloadSHA256: String

        func matches(_ checkpoint: FileOutboxCursorCheckpoint) -> Bool {
            cursorKind == checkpoint.cursorKind && cursorValueSHA256 == FileOutbox.sha256(Data(checkpoint.cursorValue.utf8))
        }
    }

    struct DailyProjectionGrant: Codable, Equatable {
        let typeCode: String
        let observerGeneration: Int
        let sourceKey: String
        let cursorKind: String
        let receipt: OutboxDeliveryCommittedReceiptV1
        var consumption: DailyProjectionConsumption? = nil
    }

    struct DailyProjectionIntent: Codable, Equatable {
        let turn: MailboxDailyProjectionTurn
        let cursorCheckpoint: FileOutboxCursorCheckpoint?
        let retirements: [String: Int]

        var hasValidProgress: Bool {
            guard retirements.isEmpty || retirements == [turn.typeCode: turn.observerGeneration] else { return false }
            guard let cursorCheckpoint else { return true }
            #if HEALTH_BRIDGE_MAILBOX_QA
            return false
            #else
            return cursorCheckpoint.receiverIdentity == turn.receiverIdentity
                && cursorCheckpoint.sourceKey == HealthBridgeAppleHealthSource.phone.sourceKey
                && cursorCheckpoint.cursorKind == DailyActivityAggregateSyncPolicy.cursorKind
                && !cursorCheckpoint.cursorValue.isEmpty && cursorCheckpoint.coreLaneUploadProof == nil
                && cursorCheckpoint.workoutHistoryStart == nil
            #endif
        }

        func validatePayload(_ payload: Data) throws {
            #if HEALTH_BRIDGE_MAILBOX_QA
            throw SequenceError.invalidManifest
            #else
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
            let source = HealthBridgeAppleHealthSource.phone.sourceKey
            let dailyKind = DailyActivityAggregateSyncPolicy.cursorKind
            guard batch.healthTypes.map(\.typeCode) == [turn.typeCode], batch.sources.map(\.sourceKey) == [source],
                  batch.workouts.isEmpty, batch.sleepSessions.isEmpty, batch.deletedRecords.isEmpty,
                  batch.samples.allSatisfy({
                      $0.typeCode == turn.typeCode && $0.sourceKey == source && $0.metadata["sample_kind"] == "daily_aggregate"
                          && $0.metadata["aggregation_completeness"] == "complete"
                  })
            else { throw SequenceError.invalidManifest }
            let cursors = batch.sync.cursors
            guard !cursors.isEmpty, cursors.allSatisfy({ $0.sourceKey == source }) else { throw SequenceError.invalidManifest }
            var hasLaneObservation = false
            for cursor in cursors where cursor.cursorKind != dailyKind {
                guard cursor.cursorKind == DailyProjectionObservation.cursorPrefix + turn.typeCode else { throw SequenceError.invalidManifest }
                let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
                guard observation.typeCode == turn.typeCode, observation.rawIntervals.isEmpty,
                      observation.statisticsWindow != nil else { throw SequenceError.invalidManifest }
                hasLaneObservation = true
            }
            guard !batch.samples.isEmpty || (hasLaneObservation && cursorCheckpoint == nil && retirements.isEmpty)
            else { throw SequenceError.invalidManifest }
            if let checkpoint = cursorCheckpoint {
                let daily = cursors.filter { $0.cursorKind == dailyKind }
                guard daily == [HealthBridgeSyncCursor(sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind,
                                                       cursorValue: checkpoint.cursorValue)] else {
                    throw FileOutboxCursorCheckpointError.checkpointMismatch
                }
            }
            #endif
        }
    }

    struct DailyProjectionConsumption: Codable, Equatable {
        let intent: DailyProjectionIntent
        let projectionItemID: String
        let projectionReceipt: OutboxDeliveryCommittedReceiptV1
        let rawReceipt: OutboxDeliveryCommittedReceiptV1
    }

    struct DirectRetry: Codable, Equatable {
        let connection: String
        let attempts: Int
        let eligibleAfter: Date?
        let auth: Bool
        let uncertain: Bool
    }

    struct RawProjectionTurn: Codable, Equatable {
        let binding: String
        let connection: String
        let generation: Int
    }

    struct SequenceManifest: Codable, Equatable {
        static let directOnlyVersion = 3
        static let mailboxVersion = 4
        static let nutritionDirectVersion = 5
        static let nutritionMailboxVersion = 6

        var version: Int
        var nextSequence: UInt64
        var entries: [SequenceEntry]
        var observationNamespace: String? = nil
        var observationOwner: ObservationOwner?
        // Inline intervals are read only during upgrade. The digest commits the
        // immutable sidecar and the corresponding repair set in one FIFO rename.
        var projectionIndex: String?
        // An independent witness distinguishes a lost JSON key from a FIFO
        // that never published an index or explicitly retired it.
        var projectionIndexSeal: String?
        static let noIndex = "unindexed-v1"

        var validIndexReference: Bool {
            if let projectionIndex {
                return projectionIntervals == nil && FileOutbox.isSHA256(projectionIndex)
                    && projectionIndexSeal == FileOutbox.sha256(Data(projectionIndex.utf8))
            }
            return projectionIndexSeal == nil || (projectionIndexSeal == Self.noIndex && projectionIntervals == nil)
        }

        var projectionIntervals: [String: ProjectionInterval]? = nil
        var projectionRepairs: [String: [ProjectionRepair]]? = nil
        var projectionHistory: [String: Date]? = nil
        var projectionCompleted: [String: [ProjectionRepair]]? = nil
        #if !HEALTH_BRIDGE_MAILBOX_QA
        var projectionProbes: [String: ProjectionProbeState]? = nil
        #endif
        var mailboxDailyProjectionTurns: [MailboxDailyProjectionTurn]? = nil
        var nutritionSplits: [NutritionSplit]? = nil
        var directRetries: [String: DirectRetry]?
        var rawStepsTurn: RawProjectionTurn?
        var offeredDailyTurn: RawProjectionTurn?
        var dailyQuantityTurns: [String: RawProjectionTurn]?
        var probeDeferrals: [String: Int]?

        var isMailbox: Bool {
            version == Self.mailboxVersion || version == Self.nutritionMailboxVersion
        }

        mutating func useMailboxVersion() {
            version = version >= Self.nutritionDirectVersion ? Self.nutritionMailboxVersion : Self.mailboxVersion
        }

        static var empty: SequenceManifest {
            SequenceManifest(version: directOnlyVersion, nextSequence: 1, entries: [])
        }
    }

    struct NutritionSplit: Codable, Equatable {
        let parentID: String
        let receiverIdentity: String
        let parentSHA256: String
        let supportedID: String
        let supportedSHA256: String
        let remainderID: String
        let remainderSHA256: String
        let cursors: Set<NutritionCursorKey>
        var supportedAccepted: Bool = false
        var remainderAccepted: Bool = false
        var supportedPayload: Data?
        var remainderPayload: Data?
        var retiringParent: Bool = false

        var completed: Bool { supportedAccepted && remainderAccepted }
    }

    struct ProjectionInterval: Codable, Equatable {
        let start: Date
        let end: Date
    }

    struct ProjectionRepair: Codable, Equatable {
        let start: Date
        let end: Date
        let sequence: UInt64
    }

    struct EnqueueTransaction: Codable, Equatable {
        static let currentVersion = 1

        static let legacyDirectVersion = 2
        static let directVersion = 3
        var integritySHA256: String?
        let version: Int
        let direct: DirectUploadLedger?
        var checkpoints: [FileOutboxCursorCheckpoint] {
            direct?.checkpoints ?? [cursorCheckpoint].compactMap { $0 }
        }
        var supportedVersion: Bool {
            version == (direct == nil ? Self.currentVersion : Self.directVersion)
        }
        let entries: [SequenceEntry]
        let cursorCheckpoint: FileOutboxCursorCheckpoint?
        let pendingGenerationRetirements: [String: Int]?
        let stepsRawAndDailyCoverage: Bool?
        let mailboxDailyProjectionWork: MailboxDailyProjectionWork?
        let directAcknowledgedItemIDs: [String]?
        // Older Direct writers could acknowledge an item without checking Sleep.
        let directSleepCheckedItemIDs: [String]?
        // Keep the ACK unchecked until the exact Sleep journal is gone.
        var directSleepCleanupIntent: DirectSleepCleanupIntent? = nil
        var invalidatedSleepDigest: String?

        init(
            version: Int,
            direct: DirectUploadLedger? = nil,
            entries: [SequenceEntry],
            cursorCheckpoint: FileOutboxCursorCheckpoint?,
            pendingGenerationRetirements: [String: Int]? = nil,
            stepsRawAndDailyCoverage: Bool? = nil,
            mailboxDailyProjectionWork: MailboxDailyProjectionWork? = nil,
            directAcknowledgedItemIDs: [String]? = nil,
            directSleepCheckedItemIDs: [String]? = nil
        ) {
            self.version = version
            self.direct = direct
            self.entries = entries
            self.cursorCheckpoint = cursorCheckpoint
            self.pendingGenerationRetirements = pendingGenerationRetirements
            self.stepsRawAndDailyCoverage = stepsRawAndDailyCoverage
            self.mailboxDailyProjectionWork = mailboxDailyProjectionWork
            self.directAcknowledgedItemIDs = directAcknowledgedItemIDs
            self.directSleepCheckedItemIDs = directSleepCheckedItemIDs
        }

        // The immutable proof remains verifiable after acknowledged files
        // disappear. Set iteration order is not stable across process launches.
        private struct DirectProof: Encodable {
            let version: Int
            let entries: [SequenceEntry]
            let connection: String
            let members: [DirectUploadLedger.Member]
            let keys: [String]
            let checkpoints: [FileOutboxCursorCheckpoint]
            let probe: Bool
            let retirements: [String: Int]?
            let stepsRawAndDailyCoverage: Bool?
        }

        func integrityDigest() throws -> String? {
            guard let direct else { return nil }
            let proof = DirectProof(
                version: version, entries: entries, connection: direct.connection, members: direct.members,
                keys: direct.keys.sorted(), checkpoints: direct.checkpoints, probe: direct.probe,
                retirements: pendingGenerationRetirements, stepsRawAndDailyCoverage: stepsRawAndDailyCoverage
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return FileOutbox.sha256(try encoder.encode(proof))
        }

        var projectionIntent: DailyProjectionIntent? {
            guard case .projection(let turn) = mailboxDailyProjectionWork else { return nil }
            return DailyProjectionIntent(turn: turn, cursorCheckpoint: cursorCheckpoint, retirements: pendingGenerationRetirements ?? [:])
        }

        func canReplace(_ turn: MailboxDailyProjectionTurn, in manifest: SequenceManifest) -> Bool {
            guard case let .raw(typeCode, _, connection) = mailboxDailyProjectionWork,
                  typeCode == turn.typeCode, let raw = entries.last, raw.receiverIdentity == turn.receiverIdentity,
                  raw.id != turn.rawItemID, raw.rawCheckpointBinding != nil, directAcknowledgedIDs.isEmpty else { return false }
            let ids = Set(entries.map(\.id))
            return !manifest.entries.contains { entry in
                guard ids.contains(entry.id), let owner = entry.deliveryState?.ownership else { return false }
                return owner.receiverGeneration != connection
            }
        }

        var permitsSleepInvalidation: Bool {
            let kinds = [FileOutboxFinalizationRecord.foregroundSleepCursorKind,
                         FileOutboxFinalizationRecord.anchoredSleepCursorKind,
                         FileOutboxFinalizationRecord.baselineResetSleepCursorKind]
            return entries.count == 1 && directAcknowledgedIDs.isEmpty && mailboxDailyProjectionWork == nil
                && direct?.types.isSubset(of: ["sleep_analysis"]) != false
                && pendingGenerationRetirements?.keys.allSatisfy { $0 == "sleep_analysis" } != false
                && checkpoints.allSatisfy { kinds.contains($0.cursorKind) }
        }

        var finalizationRecord: FileOutboxFinalizationRecord? {
            let retirements = pendingGenerationRetirements ?? [:]
            guard direct != nil || cursorCheckpoint != nil || !retirements.isEmpty || mailboxDailyProjectionWork != nil
                || directSleepCleanupIntent != nil || directSleepCheckedItemIDs?.isEmpty == false else { return nil }
            return FileOutboxFinalizationRecord(
                itemIDs: entries.map(\.id),
                cursorCheckpoints: checkpoints,
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: retirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage
            )
        }

        var directAcknowledgedIDs: Set<String> {
            Set(directAcknowledgedItemIDs ?? [])
        }

        var uncheckedDirectAcknowledgmentIDs: Set<String> {
            directAcknowledgedIDs.subtracting(directSleepCheckedItemIDs ?? [])
        }

        var hasUncheckedDirectSleepAcknowledgment: Bool {
            !uncheckedDirectAcknowledgmentIDs.isEmpty
                && (directSleepCleanupIntent != nil || finalizationRecord?.isDirectSleepRecord == true)
        }

        func recordingDirectAcknowledgment(for itemID: String, sleepChecked: Bool) -> EnqueueTransaction {
            var acknowledged = directAcknowledgedIDs
            acknowledged.insert(itemID)
            var checked = Set(directSleepCheckedItemIDs ?? [])
            if sleepChecked, directSleepCleanupIntent?.itemID != itemID { checked.insert(itemID) }
            var updated = EnqueueTransaction(
                version: version,
                direct: direct,
                entries: entries,
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: pendingGenerationRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                mailboxDailyProjectionWork: mailboxDailyProjectionWork,
                directAcknowledgedItemIDs: acknowledged.sorted(),
                directSleepCheckedItemIDs: checked.isEmpty ? nil : checked.sorted()
            )
            updated.integritySHA256 = integritySHA256
            updated.directSleepCleanupIntent = directSleepCleanupIntent
            return updated
        }
    }
}
