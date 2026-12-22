import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

// Apply protection before writing any sensitive bytes or making the file visible.
private enum ProtectedSidecar {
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

public final class FileOutbox {
    private struct SequenceEntry: Codable, Equatable {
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

    private struct RawCheckpointBinding: Codable, Equatable {
        let cursorKind: String
        let cursorValueSHA256: String
        let payloadSHA256: String

        func matches(_ checkpoint: FileOutboxCursorCheckpoint) -> Bool {
            cursorKind == checkpoint.cursorKind && cursorValueSHA256 == FileOutbox.sha256(Data(checkpoint.cursorValue.utf8))
        }
    }

    private struct DailyProjectionGrant: Codable, Equatable {
        let typeCode: String
        let observerGeneration: Int
        let sourceKey: String
        let cursorKind: String
        let receipt: OutboxDeliveryCommittedReceiptV1
        var consumption: DailyProjectionConsumption? = nil
    }

    private struct DailyProjectionIntent: Codable, Equatable {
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

    private struct DailyProjectionConsumption: Codable, Equatable {
        let intent: DailyProjectionIntent
        let projectionItemID: String
        let projectionReceipt: OutboxDeliveryCommittedReceiptV1
        let rawReceipt: OutboxDeliveryCommittedReceiptV1
    }

    private struct DirectRetry: Codable, Equatable {
        let connection: String
        let attempts: Int
        let eligibleAfter: Date?
        let auth: Bool
        let uncertain: Bool
    }

    private struct RawProjectionTurn: Codable, Equatable {
        let binding: String
        let connection: String
        let generation: Int
    }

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

    private struct SequenceManifest: Codable, Equatable {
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

    private struct NutritionSplit: Codable, Equatable {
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

    private struct ProjectionInterval: Codable, Equatable {
        let start: Date
        let end: Date
    }

    private struct ProjectionRepair: Codable, Equatable {
        let start: Date
        let end: Date
        let sequence: UInt64
    }

    private struct MailboxEnvelopeFinalizationIntent: Codable, Equatable {
        static let currentVersion = 1

        let version: Int
        let itemID: String
        let payloadSHA256: String
        let envelopeSHA256: String
        let stagedFilename: String
        let envelopeFilename: String
    }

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

    private struct EnqueueTransaction: Codable, Equatable {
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

    private struct EnqueueTransactionJournal: Codable, Equatable {
        static let currentVersion = 2

        let version: Int
        var transactions: [EnqueueTransaction]
    }

    private struct OrphanPayload {
        let id: String
        let modificationDate: Date
    }

    private enum SequenceError: Error {
        case exhausted
        case invalidManifest
    }

    struct MissingObservationOrder: LocalizedError {
        var errorDescription: String? {
            "This connection has no verifiable observation order. Disconnect in Settings and use a fresh invitation or setup code."
        }
    }

    private static let sequenceFilename = ".fifo-sequence"
    private static let clearIntentFilename = ".clear-intent"
    private static let terminalResetRequestFilename = ".terminal-reset-request"
    private static let enqueueTransactionFilename = ".enqueue-transaction"
    private static let mailboxEnvelopeIntentFilename = ".mailbox-envelope-intent"
    private let directory: URL
    private let fileManager: FileManager
    public private(set) var requiresLegacyDirectDrain = false
    // Rebuilt from the journal before each reconciliation. Preserve the
    // accepted prefix while holding every member of an interrupted publication.
    private var oversizedEnqueue: [String: UInt64] = [:]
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
    private var decodedJournal: (bytes: Data, transactions: [EnqueueTransaction])?
    // A write hook can replace the file. The first read must compare the
    // bytes before pinning a revision, then release the encoded copy.
    private var decodedManifest: (bytes: Data, value: SequenceManifest)? {
        didSet { if decodedManifest != nil { verifiedManifest = nil } }
    }
    private var verifiedManifest: (revision: NutritionPayloadRevision, value: SequenceManifest)?
    private var cleanQueue: (revision: UploadRevision, items: [FileOutboxItem])?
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

    #if !HEALTH_BRIDGE_MAILBOX_QA
    static func projectsDailyActivity(_ type: String) -> Bool {
        guard let entry = HealthKitTypeCatalog.entry(for: type) else { return false }
        return entry.aggregation == .sum && HealthKitTypeCatalog.healthType(from: entry).category == .activity
    }

    public func prepareProjectionRawBatches(
        _ batches: [HealthBridgeBatchV1], order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCode: String, fallbackStart: Date, end: Date,
        calendar: Calendar
    ) throws -> [HealthBridgeBatchV1] {
        var manifest = try reconciledManifest()
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        let source = batches.first?.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        let key = receiverBindingID + "\n" + source + "\n" + typeCode
        let tracksDaily = typeCode == "steps" || Self.projectsDailyActivity(typeCode)
        let needsIndex = tracksDaily && batches.contains {
            !$0.samples.isEmpty || !$0.supersededSampleIntervals.isEmpty || $0.deletedRecords.contains { $0.recordFamily == "sample" }
        }
        var index = try needsIndex ? projectionIntervals(in: manifest) : [:]
        var indexChanged = false
        var repairs = manifest.projectionRepairs ?? [:]
        var evidence: [String: DailyProjectionObservation.RawInterval] = [:]
        let today = calendar.startOfDay(for: end)
        func note(_ interval: ProjectionInterval) {
            guard tracksDaily else { return }
            let start = calendar.startOfDay(for: interval.start)
            let lastDay = calendar.startOfDay(for: interval.end)
            let exclusiveEnd = interval.end == lastDay && interval.end > interval.start
                ? lastDay : (calendar.date(byAdding: .day, value: 1, to: lastDay) ?? today)
            let last = min(today, exclusiveEnd)
            if start < last {
                let repair = ProjectionRepair(start: start, end: last, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == start && $0.end == last }) {
                    repairs[key]?[index] = repair
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
        }
        let formatter = HealthBridgeUTCFormatter.makeFormatter()
        func noteRaw(_ id: String, startTime: String, endTime: String) throws -> ProjectionInterval {
            guard let start = formatter.date(from: startTime),
                  let end = formatter.date(from: endTime) else {
                throw SequenceError.invalidManifest
            }
            let identity = key + "\n" + id
            if let previous = index[identity] { note(previous) }
            let interval = ProjectionInterval(start: start, end: end)
            note(interval)
            if tracksDaily, index[identity] != interval {
                index[identity] = interval
                indexChanged = true
            }
            evidence[id] = .init(clientRecordID: id, startTime: startTime, endTime: endTime)
            return interval
        }
        for batch in batches {
            var legacyStepRecordIDs: Set<String> = []
            for sample in batch.samples {
                _ = try noteRaw(sample.clientRecordID, startTime: sample.startTime, endTime: sample.endTime)
                if typeCode == "steps", sample.typeCode == typeCode, sample.sourceKey == source,
                   sample.metadata["sample_kind"] == "raw_quantity" {
                    legacyStepRecordIDs.insert(StepCountSyncBatchFactory.legacyDailyStepRecordID(utcStart: sample.startTime))
                }
            }
            var deletedStepDays: [String: ProjectionInterval] = [:]
            for (id, window) in batch.supersededSampleIntervals {
                let interval = try noteRaw(id, startTime: window.startTime, endTime: window.endTime)
                if typeCode == "steps" {
                    // Without a surviving raw step the receiver cannot infer
                    // the bounds of the paired legacy day tombstone.
                    let day = StepCountSyncBatchFactory.legacyDailyStepRecordID(utcStart: window.startTime)
                    let previous = deletedStepDays[day] ?? interval
                    deletedStepDays[day] = ProjectionInterval(
                        start: min(previous.start, interval.start), end: max(previous.end, interval.end)
                    )
                }
            }
            for deletion in batch.deletedRecords where deletion.recordFamily == "sample" {
                if batch.supersededSampleIntervals[deletion.clientRecordID] != nil { continue }
                // Keep the paired legacy aggregate tombstone on the wire. Its raw
                // sample already provides repair evidence; it is not a raw deletion.
                if deletion.sourceKey == source, deletion.deletedAt == batch.generatedAt {
                    let id = deletion.clientRecordID
                    if legacyStepRecordIDs.contains(id) { continue }
                    if let day = deletedStepDays[id] {
                        evidence[id] = .init(clientRecordID: id, start: day.start, end: day.end)
                        continue
                    }
                }
                let identity = key + "\n" + deletion.clientRecordID
                if let previous = index[identity] {
                    note(previous)
                    evidence[deletion.clientRecordID] = .init(clientRecordID: deletion.clientRecordID, start: previous.start, end: previous.end)
                } else {
                    let start = manifest.projectionHistory?[key] ?? fallbackStart
                    note(ProjectionInterval(start: start, end: today))
                }
            }
        }
        // Before the first detached generation, record that there was no
        // previous one. A crash while staging can then replay the old FIFO.
        if indexChanged, manifest.projectionIndexSeal == nil {
            manifest.projectionIndexSeal = SequenceManifest.noIndex
            try persistManifest(manifest)
        }
        manifest.projectionRepairs = repairs
        if indexChanged {
            try publishProjectionIndex(index, in: &manifest)
        } else {
            try persistManifest(manifest)
        }
        return try batches.map { batch in
            let ids = Set(batch.samples.map(\.clientRecordID) + batch.deletedRecords.map(\.clientRecordID))
            return try DailyProjectionObservation(
                order: order, typeCode: typeCode,
                rawIntervals: evidence.values.filter { ids.contains($0.clientRecordID) }.sorted { $0.clientRecordID < $1.clientRecordID }
            ).appending(to: batch)
        }
    }

    public func projectionRepairStart(receiverBindingID: String, sourceKey: String, typeCodes: [String]) throws -> Date? {
        let manifest = try reconciledManifest()
        let repairs: [ProjectionRepair] = typeCodes.flatMap { (type: String) -> [ProjectionRepair] in
            let key: String = receiverBindingID + "\n" + sourceKey + "\n" + type
            return manifest.projectionRepairs?[key] ?? []
        }
        let starts: [Date] = repairs.map { $0.start }
        return starts.min()
    }

    private func subtractProjectionCoverage(
        _ repairs: [ProjectionRepair], samples: [HealthBridgeSample], sequence: UInt64
    ) -> [ProjectionRepair] {
        var remaining = repairs
        for sample in samples where sample.metadata["aggregation_completeness"] == "complete" {
            guard let start = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
            remaining = remaining.flatMap { repair -> [ProjectionRepair] in
                guard sequence > repair.sequence, start < repair.end, end > repair.start else { return [repair] }
                return projectionRemainder(repair, excluding: ProjectionInterval(start: start, end: end))
            }
        }
        return remaining
    }

    private func projectionRemainder(_ repair: ProjectionRepair, excluding interval: ProjectionInterval) -> [ProjectionRepair] {
        guard interval.start < repair.end, interval.end > repair.start else { return [repair] }
        var pieces: [ProjectionRepair] = []
        if repair.start < interval.start {
            pieces.append(.init(start: repair.start, end: interval.start, sequence: repair.sequence))
        }
        if interval.end < repair.end {
            pieces.append(.init(start: interval.end, end: repair.end, sequence: repair.sequence))
        }
        return pieces
    }

    private func completedProjectionSamples(
        _ batch: HealthBridgeBatchV1, sourceKey: String, typeCode: String,
        start: Date, end: Date, calendar: Calendar
    ) -> [HealthBridgeSample] {
        batch.samples.filter { sample in
            guard sample.sourceKey == sourceKey, sample.typeCode == typeCode,
                  sample.metadata["sample_kind"] == "daily_aggregate",
                  sample.metadata["aggregation_completeness"] == "complete",
                  sample.value.isFinite, sample.value >= 0,
                  let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                  let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { return false }
            var sampleCalendar = calendar
            if let identifier = sample.metadata["time_zone_identifier"] {
                guard let timeZone = TimeZone(identifier: identifier) else { return false }
                sampleCalendar.timeZone = timeZone
            }
            return dayStart >= start && dayStart == sampleCalendar.startOfDay(for: dayStart)
                && sampleCalendar.date(byAdding: .day, value: 1, to: dayStart) == dayEnd
                && dayEnd <= sampleCalendar.startOfDay(for: end)
        }
    }

    // Local scheduling metadata only. The existing observation order binds an
    // attempt to the exact FIFO payload without changing its transaction or wire.
    struct ProjectionProbe: Codable, Equatable {
        let sequence: UInt64
        let generation: Int
        let history: HealthHistoryDepth
        let zone: String
        let day: Date
        let start: Date
        let end: Date
        let retry: Int
        let nextProbe: Date?
    }

    private struct ProjectionProbeState: Codable, Equatable {
        var outstanding: ProjectionProbe?
        var acknowledged: ProjectionProbe?
    }

    enum DailyCoverage { case changed, due, waitingForCoverage }

    func dailyCoverage(
        receiverBindingID: String, sourceKey: String, pending: [String: Int],
        history: HealthHistoryDepth, now: Date, calendar: Calendar, unlockedAt: Date?
    ) throws -> [String: DailyCoverage] {
        let manifest = try loadManifest()
        var result: [String: DailyCoverage] = [:]
        for (type, generation) in pending {
            let key = receiverBindingID + "\n" + sourceKey + "\n" + type
            guard let scope = manifest?.projectionProbes?[key]?.acknowledged,
                  scope.generation == generation, let due = scope.nextProbe else { continue }
            // A changed scope or a later raw invalidation must be read immediately.
            guard scope.day == calendar.startOfDay(for: now),
                  scope.zone == calendar.timeZone.identifier, scope.history == history,
                  scope.end <= now, (unlockedAt ?? .distantPast) <= scope.end,
                  manifest?.projectionRepairs?[key]?.contains(where: { $0.sequence > scope.sequence }) != true
            else {
                result[type] = .changed
                continue
            }
            result[type] = due <= now ? .due : .waitingForCoverage
        }
        return result
    }

    public func projectionRetirementsCovered(
        _ retirements: [String: Int], batch: HealthBridgeBatchV1,
        order: DailyProjectionObservationOrder, receiverBindingID: String
    ) throws -> [String: Int] {
        let manifest = try reconciledManifest()
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        return retirements.filter { type, _ in
            guard let start = HealthBridgeUTCFormatter.date(from: batch.exportWindow.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: batch.exportWindow.endTime) else { return false }
            let samples = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: .current
            )
            let key = receiverBindingID + "\n" + source + "\n" + type
            return !samples.isEmpty && subtractProjectionCoverage(
                manifest.projectionRepairs?[key] ?? [], samples: samples, sequence: order.sequence
            ).isEmpty
        }
    }

    public func noteProjectionStatisticsWindow(
        batch: HealthBridgeBatchV1, order: DailyProjectionObservationOrder,
        receiverBindingID: String, typeCodes: [String], start: Date, end: Date, calendar: Calendar,
        directGenerations: [String: Int] = [:], history: HealthHistoryDepth = .allAvailable
    ) throws {
        let last = calendar.startOfDay(for: end)
        guard start < last || !directGenerations.isEmpty else { return }
        var manifest = try reconciledManifest()
        guard order.sequence > 0, manifest.observationNamespace == order.namespace,
              order.sequence < manifest.nextSequence else { throw SequenceError.invalidManifest }
        var repairs = manifest.projectionRepairs ?? [:]
        let source = batch.sources.first?.sourceKey ?? HealthBridgeAppleHealthSource.phone.sourceKey
        for type in typeCodes {
            let key = receiverBindingID + "\n" + source + "\n" + type
            let completed = completedProjectionSamples(
                batch, sourceKey: source, typeCode: type, start: start, end: end, calendar: calendar
            )
            var missing: [ProjectionRepair]
            if completed.isEmpty {
                let unknownStart = max(calendar.startOfDay(for: start), manifest.projectionHistory?[key] ?? start)
                missing = unknownStart < last
                    ? [ProjectionRepair(start: unknownStart, end: last, sequence: order.sequence)] : []
                for known in manifest.projectionCompleted?[key] ?? [] where known.sequence >= order.sequence {
                    missing = missing.flatMap {
                        projectionRemainder($0, excluding: ProjectionInterval(start: known.start, end: known.end))
                    }
                }
            } else {
                let known = (manifest.projectionCompleted?[key] ?? []).filter {
                    $0.start >= start && $0.end <= last && $0.sequence < order.sequence
                }
                missing = subtractProjectionCoverage(known, samples: completed, sequence: order.sequence)
            }
            for interval in missing {
                let repair = ProjectionRepair(start: interval.start, end: interval.end, sequence: order.sequence)
                if let index = repairs[key]?.firstIndex(where: { $0.start == repair.start && $0.end == repair.end }) {
                    if let existing = repairs[key]?[index], existing.sequence < repair.sequence {
                        repairs[key]?[index] = repair
                    }
                } else {
                    repairs[key, default: []].append(repair)
                }
            }
            if let generation = directGenerations[type] {
                var state = manifest.projectionProbes?[key] ?? ProjectionProbeState()
                let ambiguous = completed.isEmpty || !subtractProjectionCoverage(
                    repairs[key] ?? [], samples: completed, sequence: order.sequence
                ).isEmpty
                let previous = state.acknowledged
                let repeating = previous?.nextProbe != nil && previous?.generation == generation
                    && previous?.day == last && previous?.zone == calendar.timeZone.identifier
                    && previous?.history == history && previous?.start == start
                let retry = repeating ? min(2, (previous?.retry ?? 0) + 1) : 0
                let delay: TimeInterval = [900, 3600, 21600][retry]
                state.outstanding = ProjectionProbe(
                    sequence: order.sequence, generation: generation, history: history,
                    zone: calendar.timeZone.identifier, day: last, start: start, end: end,
                    retry: retry, nextProbe: ambiguous ? end.addingTimeInterval(delay) : nil
                )
                if manifest.projectionProbes == nil { manifest.projectionProbes = [:] }
                manifest.projectionProbes?[key] = state
            }
        }
        manifest.projectionRepairs = repairs
        try persistManifest(manifest)
    }

    private func acknowledgeProjectionPayload(itemID: String, receiverBindingID: String) throws {
        let url = finalPayloadURL(for: itemID)
        guard fileManager.fileExists(atPath: url.path) else { return }
        let bytes = try Data(contentsOf: url)
        guard let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: bytes),
              batch.sync.cursors.contains(where: { $0.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) }) else { return }
        var manifest = try loadManifest() ?? .empty
        try applyCoverage(batch, receiverBindingID: receiverBindingID, to: &manifest)
        try persistManifest(manifest)
    }

    private func applyCoverage(_ batch: HealthBridgeBatchV1, receiverBindingID: String,
                               to manifest: inout SequenceManifest) throws {
        var repairs = manifest.projectionRepairs ?? [:]
        var history = manifest.projectionHistory ?? [:]
        var completed = manifest.projectionCompleted ?? [:]
        for cursor in batch.sync.cursors where cursor.cursorKind.hasPrefix(DailyProjectionObservation.cursorPrefix) {
            let observation = try JSONDecoder().decode(DailyProjectionObservation.self, from: Data(cursor.cursorValue.utf8))
            guard observation.namespace == manifest.observationNamespace,
                  observation.sequence > 0, observation.sequence < manifest.nextSequence,
                  let window = observation.statisticsWindow,
                  let start = HealthBridgeUTCFormatter.date(from: window.startTime),
                  let end = HealthBridgeUTCFormatter.date(from: window.endTime) else { continue }
            let samples = completedProjectionSamples(
                batch, sourceKey: cursor.sourceKey, typeCode: observation.typeCode,
                start: start, end: end, calendar: .current
            )
            let key = receiverBindingID + "\n" + cursor.sourceKey + "\n" + observation.typeCode
            // Only a proven ACK can activate backoff. A failed seal leaves no
            // read suppression, and replay cannot move the deadline forward.
            if var state = manifest.projectionProbes?[key],
               observation.sequence > (state.acknowledged?.sequence ?? 0) {
                if let attempt = state.outstanding, attempt.sequence == observation.sequence {
                    state.acknowledged = attempt
                    state.outstanding = nil
                    if let proof = manifest.dailyQuantityTurns?[observation.typeCode],
                       proof.binding == receiverBindingID, proof.generation == attempt.generation {
                        manifest.dailyQuantityTurns?[observation.typeCode] = nil
                    }
                } else {
                    // A newer foreground observation supersedes the old scope.
                    state.acknowledged = nil
                }
                manifest.projectionProbes?[key] = state
            }
            repairs[key] = subtractProjectionCoverage(repairs[key] ?? [], samples: samples, sequence: observation.sequence)
            for sample in samples {
                guard let dayStart = HealthBridgeUTCFormatter.date(from: sample.startTime),
                      let dayEnd = HealthBridgeUTCFormatter.date(from: sample.endTime) else { continue }
                let interval = ProjectionRepair(start: dayStart, end: dayEnd, sequence: observation.sequence)
                if let index = completed[key]?.firstIndex(where: { $0.start == dayStart && $0.end == dayEnd }) {
                    if let previous = completed[key]?[index], previous.sequence < interval.sequence {
                        completed[key]?[index] = interval
                    }
                } else {
                    completed[key, default: []].append(interval)
                }
            }
            if let first = samples.compactMap({ HealthBridgeUTCFormatter.date(from: $0.startTime) }).min() {
                history[key] = min(history[key] ?? first, first)
            }
        }
        manifest.projectionRepairs = repairs
        manifest.projectionHistory = history
        manifest.projectionCompleted = completed
    }
    #endif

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

    public func pendingItems() throws -> [FileOutboxItem] {
        if let cleanQueue, !destructiveRecoveryIsRequested,
           try uploadRevision() == cleanQueue.revision { return cleanQueue.items }
        cleanQueue = nil
        let start = try? uploadRevision()
        let manifest = try reconciledManifest()
        let items = try pendingItems(in: manifest)
        // Only settled, immutable Direct entries can reuse a directory listing.
        // ACKs, splits, Mailbox and incomplete publication always replay recovery.
        if let start, fileManager === FileManager.default, !manifest.isMailbox, !destructiveRecoveryIsRequested,
           try uploadRevision() == start,
           items.count <= 64, items.count == manifest.entries.count, oversizedEnqueue.isEmpty,
           manifest.nutritionSplits?.isEmpty != false,
           manifest.entries.allSatisfy({ $0.directPayloadSHA256 != nil }),
           try loadEnqueueTransactions().allSatisfy({ $0.direct != nil && $0.directAcknowledgedIDs.isEmpty
               && $0.invalidatedSleepDigest == nil && $0.directSleepCleanupIntent == nil }) {
            cleanQueue = (start, items)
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

    private func pendingItems(in manifest: SequenceManifest) throws -> [FileOutboxItem] {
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

    private func canFinalizeNutritionIndependentTransaction(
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

    // The unpublished group owns every sequence number, including a prefix
    // already renamed by an older writer. Never install it just to skip it.
    private func skipStagedSequences(in manifest: inout SequenceManifest) throws {
        guard let last = oversizedEnqueue.values.max() else { return }
        guard last < UInt64.max else { throw SequenceError.exhausted }
        manifest.nextSequence = max(manifest.nextSequence, last + 1)
    }

    // Recovery already verifies a sealed ledger. For legacy groups require
    // an inventory for every member, and invalidate it if any file changes.
    private func stagedKeys(for transaction: EnqueueTransaction) throws -> Set<String>? {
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

    private func stagedBlockers(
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

    private func entriesBeyondStagedHold(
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

    private func nutritionCollectionOwner(_ itemID: String) throws -> String {
        try loadManifest()?.nutritionSplits?.first(where: {
            $0.supportedID == itemID || $0.remainderID == itemID
        })?.parentID ?? itemID
    }

    private func nutritionCollectionAccepted(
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

    private func recordNutritionChildAcceptance(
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

    private func recoverNutritionSplits() throws {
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

    public func pendingItem(id: String) throws -> FileOutboxItem? {
        guard id == URL(fileURLWithPath: id).lastPathComponent, !id.isEmpty else {
            return nil
        }
        return try pendingItems().first { $0.id == id }
    }

    private func verifyDigest(_ url: URL, _ digest: String) throws {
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

    private func verifiedDirectBytes(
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

    private static func mailboxArtifactReadiness(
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

    private func recoverMailboxEnvelopeFinalizationIfNeeded() throws {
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

    private func loadMailboxEnvelopeFinalizationIntent()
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

    private func validateEnvelopeArtifacts(for manifest: SequenceManifest) throws {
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
            let payloadURL = finalPayloadURL(for: entry.id)
            let envelopeURL = directory.appendingPathComponent(binding.envelopeFilename)
            guard fileManager.fileExists(atPath: payloadURL.path),
                  fileManager.fileExists(atPath: envelopeURL.path),
                  Self.sha256(try Data(contentsOf: payloadURL)) == binding.payloadSHA256,
                  Self.sha256(try Data(contentsOf: envelopeURL)) == binding.envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            try hardenFinalEnvelope(envelopeURL)
        }
    }

    private func hasEnvelopeArtifact(for itemID: String) throws -> Bool {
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

    private static func isEnvelopeArtifact(_ fileURL: URL) -> Bool {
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

    private func retireCommittedArtifacts(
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
        try removeIfExists(finalPayloadURL(for: entry.id))
        try fault(.payloadRetired)
        try removeIfExists(directory.appendingPathComponent(binding.envelopeFilename))
        try fault(.envelopeRetired)
    }

    private func hardenFinalEnvelope(_ fileURL: URL) throws {
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try fileManager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fileURL.path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func hardenExistingPayloads() throws {
        for fileURL in try payloadFileURLs() {
            try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        }
    }

    private var sequenceURL: URL {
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

    private var mailboxEnvelopeIntentURL: URL {
        directory.appendingPathComponent(Self.mailboxEnvelopeIntentFilename)
    }

    private func stagedPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("staged")
    }

    private func finalPayloadURL(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("json")
    }

    public func requireUploadAdmission() throws {
        if destructiveRecoveryIsRequested {
            throw FileOutboxClearIntentError.clearInProgress
        }
        if requiresLegacyDirectDrain { throw FileOutboxCompatibilityError.unverifiedDirectLedger }
    }

    private func payloadFileURLs() throws -> [URL] {
        try fileManager
            .contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    private func payloadID(for fileURL: URL) -> String {
        fileURL.deletingPathExtension().lastPathComponent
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

    private func persistEnqueueTransactions(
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

    private func loadEnqueueTransactions() throws -> [EnqueueTransaction] {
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

    private static func decodeEnqueueTransactions(at url: URL) throws -> [EnqueueTransaction] {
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

    private func validateEnqueueTransactions(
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

    private func removeIfExists(_ fileURL: URL) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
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
            let payload = try MailboxRegularFileReader.read(
                payloadURL,
                maximumBytes: Int64(DeliveryProtocolV1.maxPayloadBytes)
            )
            guard let binding = entry.mailboxBinding else { return item }
            let envelopeURL = directory.appendingPathComponent(binding.envelopeFilename)
            let envelope = try MailboxRegularFileReader.read(
                envelopeURL,
                maximumBytes: MailboxLayoutV1.maximumDeliveryBytes
            )
            guard Self.sha256(payload) == binding.payloadSHA256,
                  Self.sha256(envelope) == binding.envelopeSHA256 else {
                throw FileOutboxMailboxError.finalizationConflict
            }
            try hardenFinalEnvelope(envelopeURL)
            return item
        } catch is FileOutboxMailboxError {
            throw FileOutboxMailboxError.finalizationConflict
        } catch {
            throw FileOutboxMailboxError.finalizationConflict
        }
    }

    private func reconciledManifest() throws -> SequenceManifest {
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

    private static let indexPrefix = ".projection-intervals-"

    private func projectionIntervals(in manifest: SequenceManifest) throws -> [String: ProjectionInterval] {
        guard let digest = manifest.projectionIndex else { return manifest.projectionIntervals ?? [:] }
        let url = directory.appendingPathComponent(Self.indexPrefix + digest)
        let bytes = try Data(contentsOf: url)
        guard Self.sha256(bytes) == digest else { throw SequenceError.invalidManifest }
        let intervals = try JSONDecoder().decode([String: ProjectionInterval].self, from: bytes)
        // Only a verified generation can supersede other indexed files.
        try retireProjectionIndexes(except: digest)
        return intervals
    }

    private func publishProjectionIndex(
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

    private func loadManifest() throws -> SequenceManifest? {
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

    private func persistManifest(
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

    private static func validate(_ manifest: SequenceManifest) throws {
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

    private static func rawCheckpointBinding(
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

    private static func rawProjectionLane(_ typeCode: String, checkpoint: FileOutboxCursorCheckpoint?) -> String? {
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

    private static func validateDailyProjectionTurns(in manifest: SequenceManifest) throws {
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

    private static func hasAcceptedMailboxReceipt(_ entry: SequenceEntry) -> Bool {
        guard let state = entry.deliveryState, state.phase == .ackVerified || state.phase == .committedFinalized,
              let receipt = state.committedReceipt, receipt.envelopeID.count == 16 else { return false }
        return receipt.payloadSHA256 == entry.mailboxBinding?.payloadSHA256
    }

    private static func isSafeTurnIdentifier(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func deliveryStateIsValid(for entry: SequenceEntry) -> Bool {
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

    private static func hasSameCollectionIdentity(
        _ lhs: SequenceEntry,
        _ rhs: SequenceEntry
    ) -> Bool {
        lhs.id == rhs.id
            && lhs.sequence == rhs.sequence
            && lhs.receiverIdentity == rhs.receiverIdentity
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func isSafeItemID(_ id: String) -> Bool {
        !id.isEmpty && id == URL(fileURLWithPath: id).lastPathComponent
    }

    private static func isLegacyHashedReceiverIdentity(_ identity: String) -> Bool {
        identity.utf8.count == 64 && identity.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    fileprivate static func legacyReceiverIdentity(
        receiverURLString: String,
        bearerToken: String
    ) -> String {
        let material = Data("\(receiverURLString)\u{0}\(bearerToken)".utf8)
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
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

#if !HEALTH_BRIDGE_MAILBOX_QA
public protocol SyncCursorStoring {
    func cursorValue(receiverBindingID: String, sourceKey: String, cursorKind: String) throws -> String?
    func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws
}

public enum FileSyncCursorStoreError: Error, Equatable {
    case invalidData
}

public final class CoreLaneUploadProofStore {
    public enum Lane: String, CaseIterable, Sendable {
        case steps
        case workouts
    }

    private let userDefaults: UserDefaults
    private let keyPrefix = "coreLaneUploadedRecords"
    private let versionedKeyPrefix = "coreLaneUploadedRecords.receiver_binding_v1"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        for key in userDefaults.dictionaryRepresentation().keys
            where key.hasPrefix("\(keyPrefix).") && !key.hasPrefix("\(versionedKeyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    public func hasUploadedRecords(lane: Lane, receiverBindingID: String) -> Bool {
        userDefaults.bool(forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func markUploadedRecords(lane: Lane, receiverBindingID: String) {
        userDefaults.set(true, forKey: key(for: lane, receiverBindingID: receiverBindingID))
    }

    public func resetAll() {
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix("\(keyPrefix).") {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func key(for lane: Lane, receiverBindingID: String) -> String {
        "\(versionedKeyPrefix).\(receiverBindingID).\(lane.rawValue)"
    }
}

public final class FileSyncCursorStore: SyncCursorStoring {
    private static let versionedKeyPrefix = "receiver_binding_v1#"

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        if !fileManager.fileExists(atPath: fileURL.path) {
            try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        }
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        try discardLegacyUnscopedValues()
    }

    public static func replaceWithEmptyStore(
        fileURL: URL,
        fileManager: FileManager = .default
    ) throws -> FileSyncCursorStore {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try applySensitiveFileAttributes(to: directory, fileManager: fileManager)
        try Data("{}".utf8).write(to: fileURL, options: [.atomic])
        try applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
        return try FileSyncCursorStore(fileURL: fileURL, fileManager: fileManager)
    }

    public func cursorValue(
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws -> String? {
        try loadAll()[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )]
    }

    public func saveCursorValue(
        _ cursorValue: String,
        receiverBindingID: String,
        sourceKey: String,
        cursorKind: String
    ) throws {
        var cursors = try loadAll()
        cursors[Self.key(
            receiverBindingID: receiverBindingID,
            sourceKey: sourceKey,
            cursorKind: cursorKind
        )] = cursorValue
        try persist(cursors)
    }

    func provenActivity(_ types: [String], binding: String, source: String) throws -> Set<String> {
        let cursors = try loadAll()
        func hasProof(_ kind: String) -> Bool {
            func value(_ kind: String) -> String? {
                cursors[Self.key(receiverBindingID: binding, sourceKey: source, cursorKind: kind)]
            }
            return value("acknowledged_raw." + kind) == "1" && HealthKitAnchoredCursorPolicy.hasUsableCursorValue(value(kind))
        }
        return Set(types.filter {
            hasProof(GenericQuantitySyncBatchFactory.anchoredCursorKind(for: $0))
                || hasProof(GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: $0))
        })
    }

    func savePackedAnchors(_ checkpoints: [FileOutboxCursorCheckpoint]) throws {
        var cursors = try loadAll()
        for checkpoint in checkpoints {
            cursors[Self.key(receiverBindingID: checkpoint.receiverIdentity,
                             sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind)] = checkpoint.cursorValue
            if checkpoint.hasRawRecords == true {
                cursors[Self.key(receiverBindingID: checkpoint.receiverIdentity, sourceKey: checkpoint.sourceKey,
                                 cursorKind: "acknowledged_raw." + checkpoint.cursorKind)] = "1"
            }
        }
        try persist(cursors)
    }

    public func validateReadableAndWritable() throws {
        _ = try loadAll()
        let probeURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".cursor-probe-\(UUID().uuidString.lowercased())")
        defer { try? fileManager.removeItem(at: probeURL) }
        try Data("{}".utf8).write(to: probeURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: probeURL, fileManager: fileManager)
    }

    public func resetAll() throws {
        try persist([:])
    }

    private func loadAll() throws -> [String: String] {
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { throw FileSyncCursorStoreError.invalidData }
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw FileSyncCursorStoreError.invalidData
        }
    }

    private func discardLegacyUnscopedValues() throws {
        let cursors = try loadAll()
        let scoped = cursors.filter { $0.key.hasPrefix(Self.versionedKeyPrefix) }
        if scoped.count != cursors.count {
            try persist(scoped)
        }
    }

    private func persist(_ cursors: [String: String]) throws {
        let data = try JSONEncoder().encode(cursors)
        try data.write(to: fileURL, options: [.atomic])
        try Self.applySensitiveFileAttributes(to: fileURL, fileManager: fileManager)
    }

    private static func key(receiverBindingID: String, sourceKey: String, cursorKind: String) -> String {
        "\(versionedKeyPrefix)\(receiverBindingID)#\(sourceKey)#\(cursorKind)"
    }

    private static func applySensitiveFileAttributes(to url: URL, fileManager: FileManager) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)

        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

public struct SleepSyncPendingTransition: Codable, Equatable, Sendable {
    public let id: String
    public let payload: Data
    public let manifest: SleepSyncManifest
    public let receiverBindingID: String
    public let connectionGeneration: String
    public let outboxItemID: String?
    public let rejectedMinimumResetEpoch: UInt64?
    // Optional for journals from before incremental Sleep paging.
    public let mayHaveMoreChanges: Bool?

    public init(
        id: String = UUID().uuidString.lowercased(),
        payload: Data,
        manifest: SleepSyncManifest,
        receiverBindingID: String,
        connectionGeneration: String,
        outboxItemID: String? = nil,
        rejectedMinimumResetEpoch: UInt64? = nil,
        mayHaveMoreChanges: Bool? = nil
    ) {
        self.id = id
        self.payload = payload
        self.manifest = manifest
        self.receiverBindingID = receiverBindingID
        self.connectionGeneration = connectionGeneration
        self.outboxItemID = outboxItemID
        self.rejectedMinimumResetEpoch = rejectedMinimumResetEpoch
        self.mayHaveMoreChanges = mayHaveMoreChanges
    }

    public func hasFinalizedMailboxProof(_ state: FileOutboxDeliveryStateV1?) -> Bool {
        guard let state else { return false }
        return state.phase == .committedFinalized
            && state.ownership?.receiverGeneration == connectionGeneration
            && state.ownership?.receiverBindingID == receiverBindingID
            && state.ownership?.resetEpoch == manifest.baselineResetEpoch
    }

    public func assigningOutboxItemID(_ outboxItemID: String) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: rejectedMinimumResetEpoch,
            mayHaveMoreChanges: mayHaveMoreChanges
        )
    }

    public func markingRejected(
        minimumResetEpoch: UInt64
    ) -> SleepSyncPendingTransition {
        SleepSyncPendingTransition(
            id: id,
            payload: payload,
            manifest: manifest,
            receiverBindingID: receiverBindingID,
            connectionGeneration: connectionGeneration,
            outboxItemID: outboxItemID,
            rejectedMinimumResetEpoch: minimumResetEpoch,
            mayHaveMoreChanges: mayHaveMoreChanges
        )
    }
}

fileprivate struct SleepSyncFileRevision: Codable, Equatable, Sendable {
    let number: UInt64?
    let size: UInt64?
    let modified: Date?
    static let missing = SleepSyncFileRevision(number: nil, size: nil, modified: nil)
}

public struct SleepSyncStorageRevision: Codable, Equatable, Sendable {
    fileprivate let files: [SleepSyncFileRevision]

    // Metadata only. The asynchronous read validates scope and decodes the
    // journal before the engine can enqueue anything from it.
    var hasPendingJournal: Bool { files.last.map { $0 != .missing } ?? false }
    var hasManifest: Bool { files.first.map { $0 != .missing } ?? false }
}

// Each operation owns its box so validation closures see the latest successful write.
@MainActor
final class MainActorBox<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

// This is a rebuildable view, never the authority for an ACK. Both file
// revisions travel with it so an interrupted journal update cannot hide work.
public struct SleepSyncHeader: Codable, Sendable {
    public let schemaVersion: Int
    public let receiverSettingsGeneration: String
    public let historyDepth: HealthHistoryDepth
    public let historyStartDate: Date?
    public let sourceKey: String?
    public let baselineResetEpoch: UInt64?
    public let identityNamespace: UUID
    public let nextRevisionSequence: UInt64
    public let anchorCursorValue: String?
    public let baselineResetPending: Bool?
    public let hasCommittedSleepActivity: Bool
    let consistentSource: Bool
    fileprivate(set) var revision: SleepSyncStorageRevision

    fileprivate init(_ manifest: SleepSyncManifest, revision: SleepSyncStorageRevision) {
        schemaVersion = manifest.schemaVersion
        receiverSettingsGeneration = manifest.receiverSettingsGeneration
        historyDepth = manifest.historyDepth
        historyStartDate = manifest.historyStartDate
        sourceKey = manifest.sourceKey
        baselineResetEpoch = manifest.baselineResetEpoch
        identityNamespace = manifest.identityNamespace
        nextRevisionSequence = manifest.nextRevisionSequence
        anchorCursorValue = manifest.anchorCursorValue
        baselineResetPending = manifest.baselineResetPending
        hasCommittedSleepActivity = !manifest.activeChildSamples.isEmpty || !manifest.publishedSessions.isEmpty
        consistentSource = manifest.publishedSessions.allSatisfy { $0.sourceKey == manifest.sourceKey }
        self.revision = revision
    }
}

public protocol SleepSyncManifestStoring: AnyObject {
    @MainActor func loadHeaderForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncHeader?
    func loadManifest() throws -> SleepSyncManifest?
    func saveManifest(_ manifest: SleepSyncManifest) throws
    func loadPendingTransition() throws -> SleepSyncPendingTransition?
    func savePendingTransition(_ transition: SleepSyncPendingTransition) throws
    func clearPendingTransition(id: String) throws
    func resetSynchronizationState() throws
    func retireHeaderForDisconnect() throws
    var recoveryMayBeNeeded: Bool { get }
    func revisionForSync() throws -> SleepSyncStorageRevision
    @MainActor func loadManifestForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncManifest?
    @MainActor func loadPendingForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncPendingTransition?
    @MainActor func saveManifestForSync(_ manifest: SleepSyncManifest, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
    @MainActor func savePendingForSync(_ transition: SleepSyncPendingTransition, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
    @MainActor func clearPendingForSync(id: String, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision
}
#endif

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

#if !HEALTH_BRIDGE_MAILBOX_QA
public final class FileSleepSyncManifestStore: SleepSyncManifestStoring {
    enum CodecOperation: Hashable, Sendable {
        case decodeManifest
        case decodePending
        case encodeManifest
        case encodePending(tracked: Bool)
    }

    private let fileURL: URL
    private var headerURL: URL { fileURL.appendingPathExtension("header") }
    private let pendingTransitionFileURL: URL
    private let fileManager: FileManager
    private var observeCodec: @Sendable (CodecOperation) -> Void = { _ in }
    private typealias FileRevision = SleepSyncFileRevision
    private var validatedManifest: FileRevision?
    private var validatedPending: FileRevision?

    private func revision(_ url: URL) throws -> FileRevision {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch CocoaError.fileNoSuchFile {
            return .missing
        }
        guard let number = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return FileRevision(number: number.uint64Value, size: size.uint64Value, modified: modified)
    }

    private func revisions() throws -> [FileRevision] {
        try [revision(fileURL), revision(pendingTransitionFileURL)]
    }

    public func revisionForSync() throws -> SleepSyncStorageRevision {
        // A stat-only fence, also used to validate the cached header. Never
        // depend on the header alone to discover a newly committed journal.
        try SleepSyncStorageRevision(files: revisions())
    }

    public var recoveryMayBeNeeded: Bool {
        guard let current = try? revisions(),
              current[0] == validatedManifest, current[1] == validatedPending else { return true }
        return current[1] != .missing
    }

    @MainActor
    private func validateSnapshot(_ snapshot: [FileRevision], validate: @MainActor () throws -> Void) throws {
        try Task.checkCancellation()
        try validate()
        guard try revisions() == snapshot else { throw CancellationError() }
    }

    private func readHeader(for current: SleepSyncStorageRevision) throws -> SleepSyncHeader? {
        guard let size = try revision(headerURL).size, size < 2048 else { return nil }
        let bytes = try Data(contentsOf: headerURL)
        let json = bytes.dropFirst(SHA256.Digest.byteCount)
        guard bytes.prefix(SHA256.Digest.byteCount).elementsEqual(SHA256.hash(data: json)),
              var header = try? JSONDecoder().decode(SleepSyncHeader.self, from: json),
              header.revision.files.first == current.files.first else { return nil }
        // Journal existence is authoritative even after a crash between writes.
        if header.revision != current {
            header.revision = current
            try writeHeader(header)
        }
        return header
    }

    private func writeHeader(_ header: SleepSyncHeader) throws {
        let json = try JSONEncoder().encode(header)
        try ProtectedSidecar.replace(headerURL, with: Data(SHA256.hash(data: json)) + json, fileManager: fileManager)
    }

    private func refreshJournalRevision() throws {
        let current = try revisionForSync()
        if current.hasManifest { _ = try readHeader(for: current) }
    }

    private static func encodeArchive(_ manifest: SleepSyncManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(SleepSyncManifest.Archive(manifest))
    }

    private func publishManifest(_ bytes: Data, header: SleepSyncHeader) throws -> SleepSyncHeader {
        try ProtectedSidecar.replace(fileURL, with: bytes, fileManager: fileManager)
        var committed = header
        committed.revision = try revisionForSync()
        try writeHeader(committed)
        return committed
    }

    @MainActor
    public func loadHeaderForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncHeader? {
        let current = try revisionForSync()
        try validateSnapshot(current.files, validate: validate)
        guard current.hasManifest else {
            guard try revision(headerURL) == .missing else { throw CocoaError(.fileReadCorruptFile) }
            validatedManifest = .missing
            return nil
        }
        if let header = try readHeader(for: current) {
            try validateSnapshot(current.files, validate: validate)
            validatedManifest = current.files[0]
            return header
        }

        // Never synthesize progress from a broken header. Read and transform the
        // authoritative snapshot off actor, then recheck the writer and both
        // file identities before publishing anything.
        let observer = observeCodec
        let url = fileURL
        let (rebuilt, replacement) = try await SleepSyncValueWork.run {
            observer(.decodeManifest)
            let archive = try JSONDecoder().decode(SleepSyncManifest.Archive.self, from: Data(contentsOf: url))
            let replacement = archive.isLegacy ? try Self.encodeArchive(archive.manifest) : nil
            return (SleepSyncHeader(archive.manifest, revision: current), replacement)
        }
        try validateSnapshot(current.files, validate: validate)
        let header: SleepSyncHeader
        if let replacement {
            header = try publishManifest(replacement, header: rebuilt)
        } else {
            header = rebuilt
            try writeHeader(header)
        }
        validatedManifest = header.revision.files[0]
        return header
    }

    @MainActor
    public func loadManifestForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncManifest? {
        let snapshot = try revisions()
        guard snapshot[0] != .missing else {
            try validateSnapshot(snapshot, validate: validate)
            validatedManifest = .missing
            return nil
        }
        let url = fileURL
        let observer = observeCodec
        let value = try await SleepSyncValueWork.run {
            observer(.decodeManifest)
            return Result { try JSONDecoder().decode(SleepSyncManifest.self, from: Data(contentsOf: url)) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let decoded = try value.get()
        validatedManifest = snapshot[0]
        return decoded
    }

    @MainActor
    public func loadPendingForSync(validate: @MainActor () throws -> Void) async throws -> SleepSyncPendingTransition? {
        let snapshot = try revisions()
        guard snapshot[1] != .missing else {
            try validateSnapshot(snapshot, validate: validate)
            validatedPending = .missing
            return nil
        }
        let url = pendingTransitionFileURL
        let observer = observeCodec
        let value = try await SleepSyncValueWork.run {
            observer(.decodePending)
            return Result { try JSONDecoder().decode(SleepSyncPendingTransition.self, from: Data(contentsOf: url)) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let decoded = try value.get()
        validatedPending = snapshot[1]
        return decoded
    }

    @MainActor
    public func saveManifestForSync(_ manifest: SleepSyncManifest, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        let snapshot = try revisions()
        let observer = observeCodec
        let encoded = try await SleepSyncValueWork.run {
            observer(.encodeManifest)
            return Result {
                try (Self.encodeArchive(manifest), SleepSyncHeader(manifest, revision: SleepSyncStorageRevision(files: snapshot)))
            }
        }
        try validateSnapshot(snapshot, validate: validate)
        let (bytes, metadata) = try encoded.get()
        let header = try publishManifest(bytes, header: metadata)
        validatedManifest = header.revision.files[0]
        return header.revision
    }

    @MainActor
    public func savePendingForSync(_ transition: SleepSyncPendingTransition, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        let snapshot = try revisions()
        let observer = observeCodec
        let encoded = try await SleepSyncValueWork.run {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            observer(.encodePending(tracked: transition.outboxItemID != nil))
            return Result { try encoder.encode(transition) }
        }
        try validateSnapshot(snapshot, validate: validate)
        let bytes = try encoded.get()
        try ProtectedSidecar.replace(pendingTransitionFileURL, with: bytes, fileManager: fileManager)
        try refreshJournalRevision()
        validatedPending = try revision(pendingTransitionFileURL)
        return try revisionForSync()
    }

    @MainActor
    public func clearPendingForSync(id: String, validate: @MainActor () throws -> Void) async throws -> SleepSyncStorageRevision {
        guard let pending = try await loadPendingForSync(validate: validate) else { return try revisionForSync() }
        guard pending.id == id else { throw CocoaError(.fileWriteFileExists) }
        try validate()
        try fileManager.removeItem(at: pendingTransitionFileURL)
        try refreshJournalRevision()
        validatedPending = .missing
        return try revisionForSync()
    }

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.pendingTransitionFileURL = fileURL.appendingPathExtension("pending")
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(
            to: directory,
            permissions: 0o700,
            fileManager: fileManager
        )
        if try revision(fileURL) != .missing {
            try Self.applySensitiveFileAttributes(
                to: fileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
        if try revision(pendingTransitionFileURL) != .missing {
            try Self.applySensitiveFileAttributes(
                to: pendingTransitionFileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
    }

    convenience init(
        fileURL: URL,
        fileManager: FileManager = .default,
        observeCodec: @escaping @Sendable (CodecOperation) -> Void
    ) throws {
        try self.init(fileURL: fileURL, fileManager: fileManager)
        self.observeCodec = observeCodec
    }

    public func loadManifest() throws -> SleepSyncManifest? {
        // Synchronous receipt inspection is read-only. Upgrade only under
        // the revision and ownership checks in loadHeaderForSync.
        guard try revision(fileURL) != .missing else { return nil }
        let data = try Data(contentsOf: fileURL)
        observeCodec(.decodeManifest)
        return try JSONDecoder().decode(SleepSyncManifest.self, from: data)
    }

    public func saveManifest(_ manifest: SleepSyncManifest) throws {
        observeCodec(.encodeManifest)
        _ = try publishManifest(Self.encodeArchive(manifest), header: SleepSyncHeader(manifest, revision: revisionForSync()))
    }

    public func loadPendingTransition() throws -> SleepSyncPendingTransition? {
        guard try revision(pendingTransitionFileURL) != .missing else { return nil }
        let data = try Data(contentsOf: pendingTransitionFileURL)
        observeCodec(.decodePending)
        return try JSONDecoder().decode(SleepSyncPendingTransition.self, from: data)
    }

    public func savePendingTransition(_ transition: SleepSyncPendingTransition) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        observeCodec(.encodePending(tracked: transition.outboxItemID != nil))
        let data = try encoder.encode(transition)
        try ProtectedSidecar.replace(pendingTransitionFileURL, with: data, fileManager: fileManager)
        try refreshJournalRevision()
    }

    public func clearPendingTransition(id: String) throws {
        guard let pending = try loadPendingTransition() else { return }
        guard pending.id == id else {
            throw CocoaError(.fileWriteFileExists)
        }
        try fileManager.removeItem(at: pendingTransitionFileURL)
        try refreshJournalRevision()
    }

    private func removeFiles(_ urls: [URL]) throws {
        var removed = false
        for url in urls where try revision(url) != .missing {
            try fileManager.removeItem(at: url)
            removed = true
        }
        if removed { try ProtectedSidecar.syncDirectory(fileURL.deletingLastPathComponent()) }
    }

    public func retireHeaderForDisconnect() throws {
        // Disconnect revokes the derived view. The committed baseline and any
        // pending transition still belong to the existing ACK/reset protocol.
        try removeFiles([headerURL.appendingPathExtension("pending-write"), headerURL])
        let snapshot = try revisions()
        validatedManifest = snapshot[0]
        validatedPending = snapshot[1] == .missing ? .missing : nil
    }

    public func resetSynchronizationState() throws {
        defer { validatedManifest = nil; validatedPending = nil }
        try removeFiles([headerURL, fileURL, pendingTransitionFileURL].flatMap {
            [$0.appendingPathExtension("pending-write"), $0]
        })
    }

    private static func applySensitiveFileAttributes(
        to url: URL,
        permissions: Int,
        fileManager: FileManager
    ) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(resourceValues)
        try fileManager.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )

        #if os(iOS)
        let protection: FileProtectionType = permissions == 0o700 ? .completeUntilFirstUserAuthentication : .complete
        try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        #endif
    }
}

public protocol ReceiverTokenStoring {
    func loadToken() throws -> String
    func saveToken(_ token: String) throws
}

public enum SleepResetEpochStoreError: Error, Equatable {
    case invalidStoredEpoch
    case exhausted
}

public final class SleepResetEpochStore {
    private let tokenStore: ReceiverTokenStoring
    private let epochFloorProvider: @Sendable () -> UInt64

    public init(
        tokenStore: ReceiverTokenStoring = KeychainReceiverTokenStore(
            service: "dev.healthbridge.companion",
            account: "sleep-reset-epoch"
        ),
        epochFloorProvider: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.tokenStore = tokenStore
        self.epochFloorProvider = epochFloorProvider
    }

    private func storedEpoch() throws -> UInt64 {
        let stored = try tokenStore.loadToken()
        if stored.isEmpty { return 0 }
        guard let epoch = UInt64(stored) else { throw SleepResetEpochStoreError.invalidStoredEpoch }
        return epoch
    }

    // Recovery needs a durable counter above the rejection floor and one
    // further epoch for the replacement. A prior write may already suffice.
    fileprivate func pendingRecoveryReservation(after floor: UInt64) throws -> UInt64? {
        let current = try storedEpoch()
        guard floor < UInt64.max - 1, current < UInt64.max else {
            throw SleepResetEpochStoreError.exhausted
        }
        guard current <= floor else { return nil }
        let target = max(floor + 1, epochFloorProvider())
        guard target < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
        return target
    }

    fileprivate func reserveEpochForRecovery(after floor: UInt64) throws {
        guard let target = try pendingRecoveryReservation(after: floor) else { return }
        try tokenStore.saveToken(String(target))
        let durable = try storedEpoch()
        guard durable >= target else { throw SleepResetEpochStoreError.invalidStoredEpoch }
        guard durable < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
    }

    public func reserveEpoch(after minimumEpoch: UInt64 = 0) throws -> UInt64 {
        let next = try plannedEpoch(after: minimumEpoch)
        try tokenStore.saveToken(String(next))
        return next
    }

    // Size the exact replacement before changing either durable store.
    func plannedEpoch(after minimumEpoch: UInt64) throws -> UInt64 {
        let durableFloor = max(try storedEpoch(), minimumEpoch)
        guard durableFloor < UInt64.max else { throw SleepResetEpochStoreError.exhausted }
        return max(durableFloor + 1, epochFloorProvider())
    }

    func reservePlannedEpoch(_ epoch: UInt64) throws {
        guard try storedEpoch() < epoch else { throw CancellationError() }
        try tokenStore.saveToken(String(epoch))
    }
}

public enum SleepBaselineRejectionRecoveryError: Error, Equatable {
    case invalidResetConflict
    case missingPendingTransition
    case mismatchedOutboxItem
}

public enum SleepBaselineRejectionRecovery {
    @MainActor
    public static func recover(
        itemID: String,
        minimumResetEpoch: UInt64,
        outbox: FileOutbox,
        manifestStore: SleepSyncManifestStoring,
        epochStore: SleepResetEpochStore,
        validate: @escaping @MainActor () throws -> Void = {}
    ) async throws {
        let revision = MainActorBox(try manifestStore.revisionForSync())
        let items = try outbox.pendingItems()
        let check = { @MainActor in
            try Task.checkCancellation()
            try validate()
            try outbox.requireUploadAdmission()
            guard try manifestStore.revisionForSync() == revision.value,
                  try outbox.pendingItems() == items else { throw CancellationError() }
        }
        guard var pending = try await manifestStore.loadPendingForSync(validate: check) else {
            throw SleepBaselineRejectionRecoveryError.missingPendingTransition
        }
        var matching = try await matchingOutboxItems(pending, in: outbox, validate: check)
        guard itemID.isEmpty || pending.outboxItemID == itemID
                || matching.contains(where: { $0.id == itemID }) else {
            throw SleepBaselineRejectionRecoveryError.mismatchedOutboxItem
        }
        if pending.outboxItemID == nil, let rejected = matching.first(where: { $0.id == itemID }) {
            pending = pending.assigningOutboxItemID(rejected.id)
        }
        let floor = max(minimumResetEpoch, pending.rejectedMinimumResetEpoch ?? 0)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        // Recheck the durable payload even when replaying a pre-upgrade rejection.
        let payload = pending.payload
        let submitted = try await SleepSyncValueWork.run {
            try ReceiverBatchExpectation(payload: payload).sleepResetEpoch
        }
        try check()
        guard submitted == pending.manifest.baselineResetEpoch,
              ReceiverBatchExpectation.permitsSleepRecovery(floor: floor, submitted: submitted) else {
            throw SleepBaselineRejectionRecoveryError.invalidResetConflict
        }
        #endif
        // Avoid journaling a rejection that cannot be recovered.
        _ = try epochStore.pendingRecoveryReservation(after: floor)
        let rejected = pending.markingRejected(minimumResetEpoch: floor)
        revision.value = try await manifestStore.savePendingForSync(rejected, validate: check)
        try check()
        matching = try await matchingOutboxItems(rejected, in: outbox, validate: check)
        // Recheck durable capacity after the last suspension, before deleting anything.
        try epochStore.reserveEpochForRecovery(after: floor)
        for item in matching {
            try outbox.invalidateSleep(item, matching: rejected)
            #if !HEALTH_BRIDGE_MAILBOX_QA
            outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .rejected)
            #endif
        }
        try manifestStore.resetSynchronizationState()
    }

    @MainActor
    private static func matchingOutboxItems(
        _ pending: SleepSyncPendingTransition,
        in outbox: FileOutbox,
        validate: @MainActor () throws -> Void
    ) async throws -> [FileOutboxItem] {
        let items = try outbox.pendingItems()
        let bytes = try items.map { item -> Data? in
            guard item.id != pending.outboxItemID,
                  item.receiverIdentity == pending.receiverBindingID else { return nil }
            return try Data(contentsOf: item.fileURL)
        }
        let matching = try await SleepSyncValueWork.run {
            items.enumerated().compactMap { index, item in
                item.id == pending.outboxItemID || bytes[index] == pending.payload ? item : nil
            }
        }
        try validate()
        return matching
    }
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

struct SleepStorageOperationFailure: Error {
    let underlyingError: Error
}

@MainActor
func withSleepStorageOrigin<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch let cancellation as CancellationError {
        throw cancellation
    } catch {
        throw SleepStorageOperationFailure(underlyingError: error)
    }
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
